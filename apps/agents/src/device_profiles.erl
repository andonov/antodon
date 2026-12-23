%% device_profiles.erl
%% A profile describes one device or software component; an agent started
%% from it is pre-configured for that target: its documentation domain, its
%% metrics (with units and normal ranges), optionally its HTTP API, and a
%% system prompt that tells the model how to use them.
%%
%% Profile (JSON):
%%   id            required  device id, as used by device_metrics
%%   name          required
%%   kind          what the instance adapts to: "device" (default) | "software" |
%%                 "component" | "person"
%%   description   optional
%%   docs_domain   knowledge-base domain (default: derived from id)
%%   metrics       [{"name", "unit"?, "min"?, "max"?, "description"?}]
%%   api_base_url  optional local HTTP API of the target (adds device_api)
%%   api_access    "read" (default: GET only) | "read_write"
%%   tools         default ["knowledge_base_retrieval", "device_metrics"]
%%   model         optional; otherwise the tier's model (llm_selector)
%%   instructions  optional extra guidance for the agent
%%   fast_path            false: every request goes to the model (default true)
%%   fast_path_threshold  similarity a learned procedure needs, 0..1 (default 0.92)
%%   fast_path_writes     true: procedures that change the target may run
%%                        without the model (default false)
%%                        (fast_path.erl, eagent_pipeline.erl)
%%   mcp_tools            tools from MCP servers (tools_mcp.erl): ["server/*",
%%                        "server/tool", ...]; expanded when the agent starts
%%   mcp_writes           true: MCP tools not marked read-only may run (with an
%%                        owner, each waits for approval); default false
%%   owner                the person responsible: {"name", "contact"?}
%%   approval             what waits for the owner (eagent_approvals.erl):
%%                        {"writes" (default true with an owner), "procedures"
%%                        (default false), "expire_hours" (default 24)}
%%   reasoning            how the model reasons on the deep path: auto (the
%%                        default: by the request, eagent_strategy), react,
%%                        cot, reflexion or debate
%%   depends_on           ids of the instances this one depends on (its
%%                        component's dependencies); with consults, the
%%                        owners it may ask (ask_owner tool, eagent_owners.erl),
%%                        named in its prompt; their health goes into its
%%                        alerts' analyses. Instances depending on it can ask
%%                        it too.
%%   consults             ids of other instances it may ask, not dependencies
%%   monitor              proactive monitoring (eagent_monitor.erl), all optional:
%%                        {"enabled", "every_minutes", "window_minutes",
%%                         "checks": ["routine request", ...], "analyze",
%%                         "cooldown_minutes"}
%%
%% Stored as <id>.json in AGENTS_PROFILES_DIR, else the agents
%% `profiles_dir` setting (default /data/profiles); loaded at startup.
%%
%% Each profile is one eagent instance. With EAGENT_INSTANCES_ROOT (else the
%% agents `instances_root` setting) set, e.g. /srv/eagent/instances,
%% the agent's system prompt starts with "Working directory: <root>/<id>":
%% the FVLLMP stack (pearl, vllm-proxy) keys each instance's model calls as
%% its own project by that line, and eagent's pearl token admits exactly
%% the children of that root. New profiles must then have ids usable as one
%% path name (no ":", no leading "."); profiles saved earlier still load.
-module(device_profiles).
-behaviour(gen_server).

-ifdef(TEST).
-export([index/2, unindex/2, relations/2]).
-endif.
-export([start_link/0,
         put_profile/1, get_profile/1, list_profiles/0, delete_profile/1, delete_instance/1, relations_of/1,
         validate/1, build_prompt/1, build_prompt/2, prompt/1,
         start_agent/1, start_agent/2, agent_of/1, overview/1,
         profiles_dir/0, instance_path/1]).
-ifdef(TEST).
-export([stop_in_background/1]).
-endif.
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(DEFAULT_TOOLS, [<<"knowledge_base_retrieval">>, <<"device_metrics">>]).

%% -- API ----------------------------------------------------------------------

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% Create or replace a profile (a decoded JSON map). Returns the normalised profile.
-spec put_profile(map()) -> {ok, map()} | {error, term()}.
put_profile(Raw) ->
    case validate(Raw) of
        {ok, #{<<"id">> := Id} = P} ->
            case instances_root() =:= undefined orelse path_name(Id) of
                true  ->
                    R = gen_server:call(?MODULE, {put, P}),
                    _ = case R of
                        {ok, _} -> eagent_events:emit(<<"profile.changed">>, Id,
                                                      #{fields => lists:sort(maps:keys(maps:remove(<<"id">>, Raw)))});
                        _ -> ok
                    end,
                    R;
                false -> {error, {invalid, <<"id">>,
                                  <<"instances are path names: use A-Z a-z 0-9 _ . -, not starting with a dot">>}}
            end;
        {error, _} = E ->
            E
    end.

%% The instance's project path in the FVLLMP stack, or undefined when no
%% instances root is set or the id cannot be a path name.
-spec instance_path(binary()) -> binary() | undefined.
instance_path(Id) ->
    case {instances_root(), path_name(Id)} of
        {undefined, _} -> undefined;
        {_, false}     -> undefined;
        {Root, true}   -> <<Root/binary, "/", Id/binary>>
    end.

instances_root() ->
    Root = case os:getenv("EAGENT_INSTANCES_ROOT") of
        V when is_list(V), V =/= "" -> V;
        _ -> application:get_env(agents, instances_root, undefined)
    end,
    case Root of
        undefined -> undefined;
        R -> string:trim(unicode:characters_to_binary(R), trailing, "/")
    end.

%% Same rule as pearl_auth's children_of: one segment that cannot climb out.
path_name(Id) ->
    re:run(Id, <<"^[A-Za-z0-9_-][A-Za-z0-9._-]{0,127}$">>, [{capture, none}]) =:= match.

get_profile(Id) -> gen_server:call(?MODULE, {get, Id}).

%% Delete an instance and what belongs to it: its learned procedures and
%% metrics; its open alerts resolve and its pending approvals are
%% cancelled. {ok, #{procedures, samples}} | {error, not_found}.
-spec delete_instance(binary()) -> {ok, map()} | {error, not_found}.
delete_instance(Id) ->
    case delete_profile(Id) of
        ok ->
            Procs = [P || #{<<"id">> := P} <- try procedure_store:list(Id) catch _:_ -> [] end],
            [catch procedure_store:delete(P) || P <- Procs],
            Samples = case catch device_metrics:delete_device(Id) of {ok, N} -> N; _ -> 0 end,
            _ = catch eagent_monitor:forget(Id),
            _ = catch eagent_approvals:forget(Id),
            _ = catch eagent_golden:forget(Id),
            _ = case eagent_chat:learning() of
                    true -> catch learn_profile_runner:forget_instance(Id);
                    false -> ok
                end,
            eagent_events:emit(<<"instance.deleted">>, Id, #{procedures => length(Procs), samples => Samples}),
            _ = catch eagent_events:forget(Id),
            {ok, #{procedures => length(Procs), samples => Samples}};
        Err ->
            Err
    end.

%% The system prompt its agent gets (related owners named).
-spec prompt(binary()) -> binary() | {error, not_found}.
prompt(Id) -> gen_server:call(?MODULE, {prompt, Id}).
list_profiles() -> gen_server:call(?MODULE, list).

%% The profile Id and the profiles on this node related to it (what it depends
%% on or consults, what depends on it), from the dependents index: #{Id => P}, or
%% #{} for an unknown Id. What eagent_owners needs for one question, without
%% fetching every profile (at 20,000 instances each ask_owner fetched all of
%% them, one call each; satellite-swarm-eagents, 2026-12-06).
-spec relations_of(binary()) -> #{binary() => map()}.
relations_of(Id) -> gen_server:call(?MODULE, {relations_of, Id}).
delete_profile(Id) -> gen_server:call(?MODULE, {delete, Id}).

%% The running agent for a profile, if any.
-spec agent_of(binary()) -> {ok, binary(), pid()} | none.
agent_of(Id) -> gen_server:call(?MODULE, {agent_of, Id}).

%% Start (or return) the profile's agent. Opts: restart => true replaces a
%% running agent, e.g. after the profile changed.
start_agent(Id) -> start_agent(Id, #{}).
start_agent(Id, Opts) -> gen_server:call(?MODULE, {start_agent, Id, Opts}, 30_000).

%% Profile plus what its agent would have to work with right now.
-spec overview(binary()) -> {ok, map()} | {error, not_found}.
overview(Id) ->
    case get_profile(Id) of
        {error, _} = E -> E;
        {ok, P} ->
            Domain = maps:get(<<"docs_domain">>, P),
            Declared = [maps:get(<<"name">>, M) || M <- maps:get(<<"metrics">>, P)],
            Reported = catch device_metrics:list_metrics(Id),
            ReportedNames = case Reported of L when is_list(L) -> [maps:get(metric, M) || M <- L]; _ -> [] end,
            Agent = case agent_of(Id) of
                {ok, AgentId, _} -> #{<<"running">> => true, <<"agent_id">> => AgentId};
                none             -> #{<<"running">> => false}
            end,
            {ok, #{<<"profile">> => P,
                   <<"agent">> => Agent,
                   <<"docs">> => #{<<"domain">> => Domain,
                                   <<"indexed">> => (catch vector_knowledge_store:domain_exists(Domain)) =:= true},
                   <<"metrics">> => #{<<"declared">> => Declared,
                                      <<"reporting">> => ReportedNames,
                                      <<"declared_not_reporting">> => Declared -- ReportedNames,
                                      <<"reporting_not_declared">> => ReportedNames -- Declared}}}
    end.

-spec profiles_dir() -> string().
profiles_dir() ->
    case os:getenv("AGENTS_PROFILES_DIR") of
        D when is_list(D), D =/= "" -> D;
        _ -> application:get_env(agents, profiles_dir, "/data/profiles")
    end.

%% -- Validation ---------------------------------------------------------------

-spec validate(map()) -> {ok, map()} | {error, term()}.
validate(Raw) when is_map(Raw) ->
    try
        Id = req_bin(<<"id">>, Raw),
        device_metrics:valid_name(Id) orelse throw({invalid, <<"id">>, <<"use 1-128 of A-Z a-z 0-9 _ . : -">>}),
        Name = req_bin(<<"name">>, Raw),
        Kind = case maps:get(<<"kind">>, Raw, <<"device">>) of
            K when K =:= <<"device">>; K =:= <<"software">>; K =:= <<"component">>;
                   K =:= <<"person">> -> K;
            _ -> throw({invalid, <<"kind">>, <<"device, software, component or person">>})
        end,
        Domain = case maps:get(<<"docs_domain">>, Raw, undefined) of
            undefined -> default_domain(Id);
            D -> D
        end,
        vector_knowledge_store:valid_domain_name(Domain)
            orelse throw({invalid, <<"docs_domain">>, <<"use a-z, 0-9, _ and -, at most 64 characters">>}),
        Metrics = [metric(M) || M <- list_field(<<"metrics">>, Raw)],
        ApiUrl = case maps:get(<<"api_base_url">>, Raw, undefined) of
            undefined -> undefined;
            U when is_binary(U) ->
                case outbound_policy:check_url(U) of
                    ok -> U;
                    {error, R} -> throw({invalid, <<"api_base_url">>, fmt(R)})
                end;
            _ -> throw({invalid, <<"api_base_url">>, <<"must be a string">>})
        end,
        Tools0 = case maps:get(<<"tools">>, Raw, undefined) of
            undefined -> ?DEFAULT_TOOLS;
            T when is_list(T) -> T;
            _ -> throw({invalid, <<"tools">>, <<"must be a list of tool names">>})
        end,
        Access = case maps:get(<<"api_access">>, Raw, <<"read">>) of
            A when A =:= <<"read">>; A =:= <<"read_write">> -> A;
            _ -> throw({invalid, <<"api_access">>, <<"read or read_write">>})
        end,
        Tools = lists:usort(Tools0 ++ [<<"device_api">> || ApiUrl =/= undefined]),
        [check_tool(T) || T <- Tools],
        P0 = #{<<"id">> => Id, <<"name">> => Name, <<"kind">> => Kind,
               <<"docs_domain">> => Domain, <<"metrics">> => Metrics, <<"tools">> => Tools},
        P1 = lists:foldl(fun(K, Acc) ->
                 case maps:get(K, Raw, undefined) of
                     undefined -> Acc;
                     V when is_binary(V) -> Acc#{K => V};
                     _ -> throw({invalid, K, <<"must be a string">>})
                 end
             end, P0, [<<"description">>, <<"model">>, <<"instructions">>,
                       <<"template">>]),   %% the template it was made from (eagent_templates)
        P2 = lists:foldl(fun({K, Check, Why}, Acc) ->
                 case maps:get(K, Raw, undefined) of
                     undefined -> Acc;
                     V -> Check(V) orelse throw({invalid, K, Why}), Acc#{K => V}
                 end
             end, P1,
             [{<<"fast_path">>, fun is_boolean/1, <<"true or false">>},
              %% false: no calculate tool (an instance given all it needs in
              %% its requests, whose arithmetic a program checks)
              {<<"calculate">>, fun is_boolean/1, <<"true or false">>},
              {<<"mcp_writes">>, fun is_boolean/1, <<"true or false">>},
              {<<"mcp_tools">>, fun mcp_patterns/1, <<"a list like [\"server/*\", \"server/tool\"]">>},
              {<<"fast_path_writes">>, fun is_boolean/1, <<"true or false">>},
              %% facts from its documents kept as triples (eagent_triples)
              {<<"knowledge_graph">>, fun is_boolean/1, <<"true or false">>},
              %% how the model reasons (eagent_strategy): auto picks per request
              {<<"reasoning">>, fun(R) -> lists:member(R, [<<"auto">>, <<"react">>, <<"cot">>, <<"reflexion">>, <<"debate">>]) end,
               <<"auto, react, cot, reflexion or debate">>},
              {<<"depends_on">>, fun(L) -> id_list(L, Id) end, <<"a list of other instances' ids (at most 50)">>},
              {<<"consults">>, fun(L) -> id_list(L, Id) end, <<"a list of other instances' ids (at most 50)">>},
              {<<"fast_path_threshold">>, fun(T) -> is_number(T) andalso T > 0 andalso T =< 1 end,
               <<"a number above 0, at most 1">>},
              %% prepared explanations for the template path (eagent_explain)
              {<<"explanations">>, fun explanations/1,
               <<"an object of key: text, keys like \"abnormal\" or \"abnormal:<metric>\" "
                 "(at most 100, texts at most 4000 characters)">>},
              %% Work, not only answers (a planner, a reviewer): more tool
              %% rounds, and an answer the server holds to a JSON schema.
              {<<"max_tool_rounds">>, fun(N) -> is_integer(N) andalso N >= 1 andalso N =< 30 end,
               <<"a whole number from 1 to 30">>},
              {<<"output_schema">>, fun(S) -> is_map(S) andalso maps:is_key(<<"type">>, S)
                                              andalso byte_size(jsx:encode(S)) =< 16384 end,
               <<"a JSON schema (an object with a type), at most 16 KB">>},
              %% How much the model may vary its answer. Work whose answer must be exact (a
              %% card, a schema, a term) asks for 0; left out, the caller's creativity
              %% decides, and without one the model server's own default.
              {<<"temperature">>, fun(T) -> is_number(T) andalso T >= 0 andalso T =< 2 end,
               <<"a number from 0 to 2">>}]
             %% the sections a domain's extension brings (eagent_ext: commerce's, ...)
             ++ [{Sec, fun(V) -> M:F(V) end, Desc} || {Sec, {M, F}, Desc} <- eagent_ext:profile_sections()]),
        P3a = case maps:get(<<"monitor">>, Raw, undefined) of
            undefined -> P2;
            Mon -> P2#{<<"monitor">> => monitor(Mon)}
        end,
        P3b = case maps:get(<<"owner">>, Raw, undefined) of
            undefined -> P3a;
            Own -> P3a#{<<"owner">> => owner(Own)}
        end,
        P3c = case maps:get(<<"approval">>, Raw, undefined) of
            undefined -> P3b;
            Ap -> P3b#{<<"approval">> => approval(Ap)}
        end,
        %% its public chat (public_handler): off unless enabled
        P3 = case maps:get(<<"public">>, Raw, undefined) of
            undefined -> P3c;
            Pub -> P3c#{<<"public">> => public_settings(Pub)}
        end,
        {ok, case ApiUrl of
                 undefined -> P3;
                 _ -> P3#{<<"api_base_url">> => ApiUrl, <<"api_access">> => Access}
             end}
    catch throw:{invalid, Field, Why} -> {error, {invalid, Field, Why}}
    end;
validate(_) ->
    {error, {invalid, <<"profile">>, <<"must be a JSON object">>}}.

%% Instance ids (may not exist yet), not the profile's own.
id_list(L, Self) when is_list(L), length(L) =< 50 ->
    lists:all(fun(X) -> is_binary(X) andalso X =/= Self andalso path_name(X) end, L);
id_list(_, _) -> false.

mcp_patterns(L) when is_list(L), length(L) =< 50 ->
    lists:all(fun(P) -> is_binary(P) andalso
                        re:run(P, <<"^[A-Za-z0-9_-]{1,32}/([A-Za-z0-9_-]{1,64}|\\*)$">>, [{capture, none}]) =:= match
              end, L);
mcp_patterns(_) -> false.

%% {"enabled": true, "title"?, "greeting"?, "examples"?: [questions],
%% "uploads"?: true}: a chat anyone may use without signing in
%% (/public/chat/<id>), read-only; uploads lets its page add documents.
public_settings(#{} = P) ->
    Str = fun(K, Max) -> case maps:get(K, P, undefined) of
                             undefined -> [];
                             V when is_binary(V), byte_size(V) =< Max -> [{K, V}];
                             _ -> throw({invalid, <<"public.", K/binary>>, iolist_to_binary(["text of at most ", integer_to_list(Max), " bytes"])})
                         end end,
    Enabled = case maps:get(<<"enabled">>, P, false) of
        B when is_boolean(B) -> B;
        _ -> throw({invalid, <<"public.enabled">>, <<"true or false">>})
    end,
    Examples = case maps:get(<<"examples">>, P, []) of
        L when is_list(L), length(L) =< 6 -> [E || E <- L, is_binary(E), byte_size(E) =< 300];
        _ -> throw({invalid, <<"public.examples">>, <<"a list of at most 6 questions">>})
    end,
    Uploads = case maps:get(<<"uploads">>, P, false) of
        U when is_boolean(U) -> U;
        _ -> throw({invalid, <<"public.uploads">>, <<"true or false">>})
    end,
    maps:from_list([{<<"enabled">>, Enabled}, {<<"uploads">>, Uploads}, {<<"examples">>, Examples}]
                   ++ Str(<<"title">>, 200) ++ Str(<<"greeting">>, 1000));
public_settings(_) ->
    throw({invalid, <<"public">>, <<"an object like {\"enabled\": true}">>}).

owner(#{<<"name">> := Name} = O) when is_binary(Name), Name =/= <<>>, byte_size(Name) =< 200 ->
    Contact = case maps:get(<<"contact">>, O, undefined) of
        undefined -> [];
        C when is_binary(C), byte_size(C) =< 200 -> [{<<"contact">>, C}];
        _ -> throw({invalid, <<"owner.contact">>, <<"a string">>})
    end,
    maps:from_list([{<<"name">>, Name} | Contact]);
owner(_) ->
    throw({invalid, <<"owner">>, <<"an object with a name">>}).

approval(A) when is_map(A) ->
    Field = fun(K, Check, Why) ->
                case maps:get(K, A, undefined) of
                    undefined -> [];
                    V -> Check(V) orelse throw({invalid, <<"approval.", K/binary>>, Why}), [{K, V}]
                end
            end,
    maps:from_list(Field(<<"writes">>, fun is_boolean/1, <<"true or false">>) ++
                   Field(<<"procedures">>, fun is_boolean/1, <<"true or false">>) ++
                   Field(<<"expire_hours">>, fun(V) -> is_integer(V) andalso V >= 1 andalso V =< 720 end,
                         <<"a whole number from 1 to 720">>));
approval(_) ->
    throw({invalid, <<"approval">>, <<"must be an object">>}).

%% Prepared explanations for the template path (eagent_explain): key => text.
explanations(E) when is_map(E), map_size(E) =< 100 ->
    lists:all(fun({K, V}) ->
                  is_binary(K) andalso byte_size(K) =< 160 andalso
                  re:run(K, <<"^[a-z_]+(:[A-Za-z0-9_.:-]{1,128})?$">>, [{capture, none}]) =:= match andalso
                  is_binary(V) andalso V =/= <<>> andalso string:length(V) =< 4000
              end, maps:to_list(E));
explanations(_) -> false.

monitor(M) when is_map(M) ->
    Int = fun(K, Lo, Hi) ->
              case maps:get(K, M, undefined) of
                  undefined -> [];
                  V when is_integer(V), V >= Lo, V =< Hi -> [{K, V}];
                  _ -> throw({invalid, <<"monitor.", K/binary>>,
                              iolist_to_binary(io_lib:format("a whole number from ~p to ~p", [Lo, Hi]))})
              end
          end,
    Bool = fun(K) ->
               case maps:get(K, M, undefined) of
                   undefined -> [];
                   V when is_boolean(V) -> [{K, V}];
                   _ -> throw({invalid, <<"monitor.", K/binary>>, <<"true or false">>})
               end
           end,
    Checks = case maps:get(<<"checks">>, M, []) of
        L when is_list(L), length(L) =< 20 ->
            [C || C <- L, is_binary(C), C =/= <<>>, byte_size(C) =< 500] =:= L
                orelse throw({invalid, <<"monitor.checks">>, <<"up to 20 non-empty requests">>}),
            [{<<"checks">>, L} || L =/= []];
        _ -> throw({invalid, <<"monitor.checks">>, <<"a list of requests">>})
    end,
    Judge = case maps:get(<<"judge">>, M, undefined) of
        undefined -> [];
        J when J =:= <<"last">>; J =:= <<"window">> -> [{<<"judge">>, J}];
        _ -> throw({invalid, <<"monitor.judge">>, <<"last or window">>})
    end,
    maps:from_list(Bool(<<"enabled">>) ++ Bool(<<"analyze">>) ++ Checks ++ Judge ++
                   Int(<<"every_minutes">>, 1, 1440) ++ Int(<<"window_minutes">>, 1, 1440) ++
                   Int(<<"cooldown_minutes">>, 0, 10080));
monitor(_) ->
    throw({invalid, <<"monitor">>, <<"must be an object">>}).

metric(M) when is_map(M) ->
    Name = req_bin(<<"name">>, M),
    device_metrics:valid_name(Name) orelse throw({invalid, <<"metrics.name">>, Name}),
    Out = lists:foldl(fun
        ({K, number}, Acc) ->
            case maps:get(K, M, undefined) of
                undefined -> Acc;
                V when is_number(V) -> Acc#{K => V};
                _ -> throw({invalid, <<"metrics.", K/binary>>, <<"must be a number">>})
            end;
        ({K, string}, Acc) ->
            case maps:get(K, M, undefined) of
                undefined -> Acc;
                V when is_binary(V) -> Acc#{K => V};
                _ -> throw({invalid, <<"metrics.", K/binary>>, <<"must be a string">>})
            end
    end, #{<<"name">> => Name},
    [{<<"unit">>, string}, {<<"description">>, string}, {<<"min">>, number}, {<<"max">>, number}]),
    case Out of
        #{<<"min">> := Lo, <<"max">> := Hi} when Lo > Hi ->
            throw({invalid, <<"metrics.min">>, <<"greater than max for ", Name/binary>>});
        _ -> Out
    end;
metric(_) ->
    throw({invalid, <<"metrics">>, <<"each metric must be an object with a name">>}).

%% Only tools that exist and are allowed now (opt-in / local-only rules).
check_tool(T) when is_binary(T) ->
    Allowed = [atom_to_binary(A, utf8) || A <- agent_tools:list_tools()],
    lists:member(T, Allowed)
        orelse throw({invalid, <<"tools">>, <<"unknown or disabled tool: ", T/binary>>});
check_tool(_) ->
    throw({invalid, <<"tools">>, <<"tool names must be strings">>}).

req_bin(K, M) ->
    case maps:get(K, M, undefined) of
        V when is_binary(V), V =/= <<>> -> V;
        _ -> throw({invalid, K, <<"required string">>})
    end.

list_field(K, M) ->
    case maps:get(K, M, []) of
        L when is_list(L) -> L;
        _ -> throw({invalid, K, <<"must be a list">>})
    end.

%% "Pump-X200.v2" -> "pump-x200_v2"
default_domain(Id) ->
    Lower = string:lowercase(Id),
    Clean = re:replace(Lower, <<"[^a-z0-9_-]">>, <<"_">>, [global, {return, binary}]),
    Trimmed = re:replace(Clean, <<"^[_-]+">>, <<>>, [{return, binary}]),
    case Trimmed of
        <<>> -> <<"device">>;
        _ -> binary:part(Trimmed, 0, min(64, byte_size(Trimmed)))
    end.

%% -- Prompt -------------------------------------------------------------------

-spec build_prompt(map()) -> binary().
build_prompt(P) -> build_prompt(P, #{}).

%% With all profiles: the related owners it can ask are named.
-spec build_prompt(map(), #{binary() => map()}) -> binary().
build_prompt(P, Ps) ->
    #{<<"id">> := Id, <<"name">> := Name, <<"kind">> := Kind, <<"docs_domain">> := Domain,
      <<"metrics">> := Metrics, <<"tools">> := Tools} = P,
    Has = fun(T) -> lists:member(T, Tools) end,
    Lines = [
        %% first, so the stack keys this instance's calls as its own project
        case instance_path(Id) of
            undefined -> [];
            Path      -> [<<"Working directory: ">>, Path, <<"\n">>]
        end,
        [<<"You are the dedicated assistant for the ">>, Kind, <<" \"">>, Name,
         <<"\" (id: ">>, Id, <<").">>],
        opt(<<"description">>, P, fun(D) -> [<<"\n">>, D] end),
        <<"\n\nHow to work:">>,
        [[<<"\n- Documentation: before answering about behaviour, configuration, errors or ">>,
          <<"procedures, search it with knowledge_base_retrieval using domain \"">>, Domain,
          <<"\". Say which source and section you relied on.">>] || Has(<<"knowledge_base_retrieval">>)],
        [[<<"\n- Live data: use device_metrics with device \"">>, Id,
          <<"\" (list_metrics, summary, recent) to check current values before diagnosing ">>,
          <<"anything. Compare against the normal ranges below and say explicitly when a ">>,
          <<"value is outside them.">>] || Has(<<"device_metrics">>)],
        case maps:get(<<"api_base_url">>, P, undefined) of
            undefined -> [];
            Url ->
                Access = case maps:get(<<"api_access">>, P, <<"read">>) of
                    <<"read_write">> ->
                        <<" Reads (GET) are fine; send requests that change state only when "
                          "the user explicitly asks for it.">>;
                    _ ->
                        <<" Access is read-only (GET).">>
                end,
                [<<"\n- API: call the ">>, Kind, <<"'s HTTP API (">>, Url,
                 <<") with device_api, device \"">>, Id, <<"\" and a path.">>, Access]
        end,
        case Metrics of
            [] -> [];
            _  -> [<<"\n\nMetrics of interest:">> | [metric_line(M) || M <- Metrics]]
        end,
        owners_lines(P, Ps),
        opt(<<"instructions">>, P, fun(I) -> [<<"\n\nAdditional instructions:\n">>, I] end),
        <<"\n\nBase answers on the documentation and metrics. If they do not cover ">>,
        <<"something, say so instead of guessing.">>
    ],
    iolist_to_binary(Lines).

%% This node's profiles and, in a cluster, every live peer's (this node's
%% win on the same id): related owners may live on any node. Read from the
%% peers' own processes, never this one, so it can run here.
with_peers(Ps) ->
    lists:foldl(fun({_, Peer}, Acc) when is_map(Peer) -> maps:merge(Peer, Acc); (_, Acc) -> Acc end,
                Ps, catch_list(fun() -> eagent_cluster:on_peers(eagent_owners, local_profiles, []) end)).

catch_list(F) -> try F() of L when is_list(L) -> L; _ -> [] catch _:_ -> [] end.

%% Related owners (eagent_owners): who they are and when to ask them.
owners_lines(P, Ps) ->
    #{depends_on := Deps, consults := Cons, dependents := Dents} = eagent_owners:related(P, Ps),
    Line = fun(X) ->
               Q = maps:get(X, Ps),
               [<<"\n- ">>, X, <<": ">>, maps:get(<<"name">>, Q), <<" (">>, maps:get(<<"kind">>, Q), <<")">>,
                case maps:get(<<"description">>, Q, undefined) of
                    undefined -> [];
                    D -> [<<", ">>, binary:part(D, 0, min(160, byte_size(D)))]
                end]
           end,
    Section = fun(_, []) -> [];
                 (Title, Ids) -> [Title | [Line(X) || X <- Ids]]
              end,
    case Deps ++ Cons ++ Dents of
        [] -> [];
        _ ->
            [<<"\n\nOther owners (eagent instances) you work with:">>,
             Section(<<"\nThis one depends on:">>, Deps),
             Section(<<"\nYou may consult:">>, Cons),
             Section(<<"\nThey depend on this one:">>, Dents),
             <<"\nWhen something here is abnormal, or a question involves one of them (a possible ">>,
             <<"cause outside this component, an effect on another), call ask_owner yourself (owner = ">>,
             <<"its id) before answering: do not guess its state and do not tell the user to ask it. ">>,
             <<"Say what it answered.">>]
    end.

metric_line(M) ->
    Unit = case maps:get(<<"unit">>, M, undefined) of
        undefined -> [];
        U -> [<<" (">>, U, <<")">>]
    end,
    Range = case {maps:get(<<"min">>, M, undefined), maps:get(<<"max">>, M, undefined)} of
        {undefined, undefined} -> [];
        {Lo, undefined} -> [<<", normal at least ">>, num(Lo)];
        {undefined, Hi} -> [<<", normal at most ">>, num(Hi)];
        {Lo, Hi}        -> [<<", normal range ">>, num(Lo), <<" to ">>, num(Hi)]
    end,
    Desc = case maps:get(<<"description">>, M, undefined) of
        undefined -> [];
        D -> [<<": ">>, D]
    end,
    [<<"\n- ">>, maps:get(<<"name">>, M), Unit, Range, Desc].

opt(K, P, F) ->
    case maps:get(K, P, undefined) of
        undefined -> [];
        V -> F(V)
    end.

num(N) when is_integer(N) -> integer_to_binary(N);
num(N) when is_float(N) -> float_to_binary(N, [short]).

%% -- gen_server ---------------------------------------------------------------

init([]) ->
    process_flag(trap_exit, true),
    Profiles = load_all(),
    logger:info("[device_profiles] loaded ~p profile(s) from ~s", [map_size(Profiles), profiles_dir()]),
    S = #{profiles => Profiles, agents => #{}, monitors => #{}, dependents => #{}},
    {ok, maps:fold(fun(_, P, Acc) -> index(P, Acc) end, S, Profiles)}.

handle_call({put, #{<<"id">> := Id} = P}, _From, #{profiles := Ps} = S) ->
    case save(P) of
        ok ->
            %% its agent and its related owners' agents start again with
            %% current prompts (who depends on whom) when next used
            {Old, S0} = case maps:find(Id, Ps) of
                {ok, OP} -> {related_ids(OP, S), unindex(OP, S)};
                error -> {[], S}
            end,
            S1 = index(P, S0#{profiles := Ps#{Id => P}}),
            Affected = lists:usort([Id | Old ++ related_ids(P, S1)]),
            S2 = lists:foldl(fun stop_profile_agent/2, S1, Affected),
            eagent_monitor:changed(Id),
            {reply, {ok, P}, S2};
        Error ->
            {reply, Error, S}
    end;
handle_call({prompt, Id}, _From, #{profiles := Ps} = S) ->
    {reply, case maps:find(Id, Ps) of {ok, P} -> build_prompt(P, with_peers(relations(P, S))); error -> {error, not_found} end, S};
handle_call({get, Id}, _From, #{profiles := Ps} = S) ->
    {reply, case maps:find(Id, Ps) of {ok, P} -> {ok, P}; error -> {error, not_found} end, S};
handle_call({relations_of, Id}, _From, #{profiles := Ps} = S) ->
    {reply, case maps:find(Id, Ps) of
                {ok, P} -> relations(P, S);
                error -> #{}
            end, S};
handle_call(list, _From, #{profiles := Ps, agents := As} = S) ->
    {reply, [#{<<"id">> => Id, <<"name">> => maps:get(<<"name">>, P), <<"kind">> => maps:get(<<"kind">>, P),
               <<"agent_id">> => case maps:find(Id, As) of {ok, {A, _}} -> A; error -> null end}
             || {Id, P} <- lists:keysort(1, maps:to_list(Ps))], S};
handle_call({delete, Id}, _From, #{profiles := Ps} = S) ->
    case maps:is_key(Id, Ps) of
        false -> {reply, {error, not_found}, S};
        true ->
            P = maps:get(Id, Ps),
            Related = related_ids(P, S),
            S1 = lists:foldl(fun stop_profile_agent/2, S, [Id | Related]),
            _ = file:delete(path(Id)),
            eagent_monitor:deleted(Id),
            {reply, ok, (unindex(P, S1))#{profiles := maps:remove(Id, Ps)}}
    end;
handle_call({agent_of, Id}, _From, #{agents := As} = S) ->
    {reply, case maps:find(Id, As) of {ok, {A, Pid}} -> {ok, A, Pid}; error -> none end, S};
handle_call({start_agent, Id, Opts}, _From, #{profiles := Ps, agents := As} = S) ->
    case {maps:find(Id, Ps), maps:find(Id, As), maps:get(restart, Opts, false)} of
        {error, _, _} ->
            {reply, {error, not_found}, S};
        {{ok, _}, {ok, {AgentId, Pid}}, false} ->
            {reply, {ok, #{agent_id => AgentId, pid => Pid, started => false}}, S};
        {{ok, P}, _, _} ->
            S1 = stop_profile_agent(Id, S),
            case launch(P, relations(P, S)) of
                {ok, AgentId, Pid} ->
                    Ref = monitor(process, Pid),
                    #{agents := As1, monitors := Ms} = S1,
                    {reply, {ok, #{agent_id => AgentId, pid => Pid, started => true}},
                     S1#{agents := As1#{Id => {AgentId, Pid}}, monitors := Ms#{Ref => Id}}};
                {error, _} = E ->
                    {reply, E, S1}
            end
    end;
handle_call(_Req, _From, S) ->
    {reply, {error, unknown_request}, S}.

handle_cast(_Msg, S) -> {noreply, S}.

handle_info({'DOWN', Ref, process, _Pid, _Reason}, #{agents := As, monitors := Ms} = S) ->
    case maps:take(Ref, Ms) of
        {Id, Ms1} ->
            case maps:find(Id, As) of
                {ok, {AgentId, _}} -> catch agent_registry:unregister_agent(AgentId);
                error -> ok
            end,
            {noreply, S#{agents := maps:remove(Id, As), monitors := Ms1}};
        error ->
            {noreply, S}
    end;
handle_info(_Info, S) ->
    {noreply, S}.

terminate(_Reason, _S) -> ok.
code_change(_OldVsn, S, _Extra) -> {ok, S}.

%% -- Internal -----------------------------------------------------------------

%% Who depends on whom, kept as an index so nothing scans every profile:
%% dependents => #{Id => #{Dependent => true}}: a set per target, so that adding or removing
%% one dependent costs O(log n) however many share the target (the Antodon team, 19 December
%% 2026: with a sorted list, attaching n owners under one site was quadratic).
index(#{<<"id">> := Id} = P, #{dependents := Dx} = S) ->
    Dx1 = lists:foldl(fun(T, Acc) -> Acc#{T => (maps:get(T, Acc, #{}))#{Id => true}} end,
                      Dx, depends_on(P)),
    S#{dependents := Dx1}.

unindex(#{<<"id">> := Id} = P, #{dependents := Dx} = S) ->
    Dx1 = lists:foldl(fun(T, Acc) ->
                          Set = maps:remove(Id, maps:get(T, Acc, #{})),
                          case map_size(Set) of
                              0 -> maps:remove(T, Acc);
                              _ -> Acc#{T => Set}
                          end
                      end, Dx, depends_on(P)),
    S#{dependents := Dx1}.

depends_on(P) -> [T || T <- lists:usort(maps:get(<<"depends_on">>, P, [])), is_binary(T)].

%% P and the profiles on this node related to it: what it depends on or
%% consults, and what depends on it. eagent_owners:related/2 over this small
%% map gives the same answer as over all profiles.
relations(#{<<"id">> := Id} = P, #{profiles := Ps, dependents := Dx}) ->
    Named = depends_on(P) ++ [C || C <- maps:get(<<"consults">>, P, []), is_binary(C)],
    maps:put(Id, P, maps:with(Named ++ maps:keys(maps:get(Id, Dx, #{})), Ps)).

related_ids(P, S) -> eagent_owners:related_ids(P, relations(P, S)).

%% Rel: P and its related owners on this node (relations/2).
launch(#{<<"id">> := Id, <<"name">> := Name, <<"tools">> := Tools0} = P, Rel) ->
    AgentId = <<"profile-", Id/binary>>,
    %% its related owners may live on other nodes of the cluster
    Ps = with_peers(Rel),
    AskOwner = [<<"ask_owner">> || eagent_owners:related_ids(P, Ps) =/= [], not lists:member(<<"ask_owner">>, Tools0)],
    %% every instance can calculate exactly (eagent_calc), unless its profile
    %% says "calculate": false
    Calc = [<<"calculate">> || not lists:member(<<"calculate">>, Tools0),
                               maps:get(<<"calculate">>, P, true) =/= false],
    Tools = Tools0 ++ AskOwner ++ Calc ++ mcp_tools(P),
    Config0 = #{id => AgentId,
                name => <<Name/binary, " agent">>,
                type => ai,
                tools => [binary_to_existing_atom(T, utf8) || T <- Tools],
                system_prompt => build_prompt(P, Ps)},
    Config1 = case maps:get(<<"model">>, P, undefined) of
        undefined -> Config0;
        M         -> Config0#{model => M}
    end,
    Config = maps:merge(Config1, maps:from_list([{K, V} || {PK, K} <- [{<<"max_tool_rounds">>, max_tool_rounds},
                                                                        {<<"output_schema">>, output_schema},
                                                                        {<<"temperature">>, temperature}],
                                                           V <- [maps:get(PK, P, undefined)], V =/= undefined])),
    case agent_supervisor:start_agent(Config) of
        {ok, Pid} ->
            catch agent_registry:register_agent(AgentId, Pid,
                #{type => ai, name => maps:get(name, Config), label => maps:get(name, Config),
                  tools => Tools, profile => Id, model => maps:get(model, Config, <<"tier default">>),
                  created_at => erlang:system_time(millisecond), status => <<"active">>}),
            {ok, AgentId, Pid};
        Error ->
            {error, {agent_start_failed, Error}}
    end.

%% The profile's MCP tools as currently registered (servers that are down
%% contribute nothing until the agent is restarted).
mcp_tools(#{<<"mcp_tools">> := Patterns}) ->
    case erlang:function_exported(tools_mcp, expand, 1) of
        true  -> try tools_mcp:expand(Patterns) catch _:_ -> [] end;
        false -> []
    end;
mcp_tools(_) ->
    [].

stop_profile_agent(Id, #{agents := As, monitors := Ms} = S) ->
    case maps:find(Id, As) of
        {ok, {AgentId, Pid}} ->
            Ms1 = maps:filter(fun(Ref, PId) ->
                      case PId =:= Id of
                          true -> demonitor(Ref, [flush]), false;
                          false -> true
                      end
                  end, Ms),
            stop_in_background(Pid),
            catch agent_registry:unregister_agent(AgentId),
            S#{agents := maps:remove(Id, As), monitors := Ms1};
        error ->
            S
    end.

%% Stop an agent without waiting for it here: gen_server:stop/1 waited with no
%% limit, and an agent busy with a long request (a proof, a coding stage: up to
%% EAGENT_AGENT_TIMEOUT_MS) reads its stop only after it, so this server, and
%% every profile request with it, hung (examples/formal-check, 2026-11-27).
%% The agent gets 5 s to stop, then is killed: its request belonged to the
%% profile that just changed.
stop_in_background(Pid) ->
    spawn(fun() ->
                  case catch gen_server:stop(Pid, shutdown, 5000) of
                      ok -> ok;
                      _ -> exit(Pid, kill)
                  end
          end),
    ok.

save(#{<<"id">> := Id} = P) ->
    File = path(Id),
    case filelib:ensure_dir(File) of
        ok ->
            Tmp = File ++ ".tmp",
            case file:write_file(Tmp, jsx:encode(P, [{space, 1}, {indent, 2}])) of
                ok    -> file:rename(Tmp, File);
                Error -> {error, {profile_write_failed, Error}}
            end;
        Error ->
            {error, {profile_write_failed, Error}}
    end.

load_all() ->
    Dir = profiles_dir(),
    lists:foldl(fun(F, Acc) ->
        Path = filename:join(Dir, F),
        case file:read_file(Path) of
            {ok, Bin} ->
                case catch validate(allowed_tools_only(jsx:decode(Bin, [return_maps]), Path)) of
                    {ok, #{<<"id">> := Id} = P} -> Acc#{Id => P};
                    Other ->
                        logger:warning("[device_profiles] skipping ~s: ~p", [Path, Other]),
                        Acc
                end;
            _ -> Acc
        end
    end, #{}, filelib:wildcard("*.json", Dir)).

%% A stored profile may name a tool that has since been disabled (opt-in,
%% local-only); keep the profile and drop that tool rather than lose it.
allowed_tools_only(#{<<"tools">> := Tools} = Raw, Path) when is_list(Tools) ->
    Allowed = [atom_to_binary(A, utf8) || A <- agent_tools:list_tools()],
    case [T || T <- Tools, not lists:member(T, Allowed)] of
        [] -> Raw;
        Dropped ->
            logger:warning("[device_profiles] ~s: tools not available now, dropped: ~p", [Path, Dropped]),
            Raw#{<<"tools">> => Tools -- Dropped}
    end;
allowed_tools_only(Raw, _Path) ->
    Raw.


path(Id) -> filename:join(profiles_dir(), binary_to_list(Id) ++ ".json").

fmt(T) -> iolist_to_binary(io_lib:format("~p", [T])).
