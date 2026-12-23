%% agent_tools.erl
%% The tools eagent instances' agents can call, and their execution.
%%
%% Built in: knowledge_base_retrieval (the instance's own documentation),
%% device_metrics, device_api (the target's HTTP API, writes wait for the
%% owner), translate_de_en (NCM, local), ask_owner (another instance) and
%% calculate (exact arithmetic, eagent_calc; every instance has it) and,
%% when the node has a proof checker, formal_check (Lean 4, eagent_formal).
%% Tools from MCP servers are registered by tools_mcp (register_tool/2).
%% An instance gets the tools its profile lists (device_profiles).
%%
%% Calls that may take long run in the caller, never in this server: MCP
%% tools, translate_de_en, ask_owner. A circuit breaker per tool
%% (stem_circuit_breaker) refuses a tool for 10 s after 3 outages in a row.
-module(agent_tools).
-behaviour(gen_server).

-export([outage/1, public_safe/1, start_link/1, register_tool/2, register_executor/3, unregister_tool/1,
         get_tools/1, get_enhanced_tools/1, execute_tool/2, list_tools/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).
-export([element_type/1]).
-ifdef(TEST).
-export([predefined_executor/2, own_domain/2]).
-endif.

-define(MAX_LISTED, 50).
-define(SERVER, ?MODULE).

-include_lib("agents/include/agent_logging.hrl").

-record(state, {
    tools = #{} :: map(),       %% name => schema
    executors = #{} :: map()    %% name => fun(Name, Args)
}).

%% -- API ---------------------------------------------------------------------------

%% Options: register_predefined => false (no built-in tools; tests).
start_link(Options) ->
    gen_server:start_link({local, ?SERVER}, ?MODULE, Options, []).

register_tool(Name, Schema) ->
    gen_server:call(?SERVER, {register_tool, Name, Schema}).

register_executor(Name, ExecutorFn, Options) ->
    gen_server:call(?SERVER, {register_executor, Name, ExecutorFn, Options}).

unregister_tool(Name) ->
    gen_server:call(?SERVER, {unregister_tool, Name}).

%% Schemas of the named tools (unknown names are skipped).
get_tools(ToolNames) ->
    gen_server:call(?SERVER, {get_tools, ToolNames}).

%% The named tools in the chat API's format.
get_enhanced_tools(ToolNames) ->
    format_tools_for_openai(get_tools(ToolNames)).

list_tools() ->
    gen_server:call(?SERVER, list_tools).

execute_tool(Name, Arguments0) ->
    case get(eagent_public) =:= true andalso not public_safe(Name) of
        true -> {error, <<"not available in a public chat">>};
        false -> execute_tool1(Name, Arguments0)
    end.

%% Tools a public chat (anyone, not signed in) may use: they only read, and
%% reach no person. device_api, ask_owner, notify_owner, follow_up, remember,
%% doc_create, doc_edit and MCP tools that write are left out.
-spec public_safe(atom() | binary()) -> boolean().
public_safe(Name) ->
    N = to_text(Name),
    lists:member(N, [<<"device_metrics">>, <<"knowledge_base_retrieval">>, <<"calculate">>,
                     <<"formal_check">>, <<"instance_history">>, <<"doc_search">>, <<"doc_read">>]
                    %% an extension's (eagent_ext public_tools: run_code, translate_de_en, ...)
                    ++ eagent_ext:public_tools())
        orelse (is_mcp_tool(Name) andalso catch tools_mcp:read_only(N) =:= true).

execute_tool1(Name, Arguments0) ->
    Arguments = own_domain(Name, Arguments0),
    StartTime = erlang:monotonic_time(millisecond),
    ?LOG_INFO("[TOOLS] ~p", [Name]),
    Breaker = breaker_name(Name),
    Allowed = case catch stem_circuit_breaker:allow(Breaker) of
        deny -> false;
        _ -> true                         %% allowed, or no breaker (yet)
    end,
    Result = case Allowed of
        false ->
            {error, {circuit_breaker_open, iolist_to_binary(
                [to_text(Name), " is unavailable right now: its last calls failed (timeouts, no connection). "
                 "Don't retry it in this answer; say it couldn't be reached."])}};
        true ->
            case {is_mcp_tool(Name), Name} of
                %% tools from MCP servers run here, in the caller (tools_mcp)
                {true, _} -> tools_mcp:call(Name, Arguments);
                %% metrics are read in the caller too: in this server every agent's
                %% reads waited on each other (and get_tools on them; at 10,000
                %% devices they timed out, satellite-swarm-eagents 2026-12-06)
                {false, N} when N =:= device_metrics; N =:= <<"device_metrics">> -> device_metrics_tool(Arguments);
                %% another instance answers: may take a model call
                {false, N} when N =:= ask_owner; N =:= <<"ask_owner">> -> eagent_owners:tool(Arguments);
                %% the instance's own history, owner, follow-ups and notes
                {false, N} when N =:= instance_history; N =:= <<"instance_history">>;
                                N =:= notify_owner; N =:= <<"notify_owner">>;
                                N =:= follow_up; N =:= <<"follow_up">>;
                                N =:= remember; N =:= <<"remember">>;
                                N =:= doc_search; N =:= <<"doc_search">>;
                                N =:= doc_read; N =:= <<"doc_read">>;
                                N =:= doc_create; N =:= <<"doc_create">>;
                                N =:= doc_edit; N =:= <<"doc_edit">> ->
                    try eagent_owner_tools:tool(binary_to_existing_atom(to_text(N)), Arguments)
                    catch throw:{error, _} = E -> E
                    end;
                %% so does a proof check (Lean, seconds to minutes)
                {false, N} when N =:= formal_check; N =:= <<"formal_check">> -> eagent_formal:tool(Arguments);
                {false, N} ->
                    case eagent_ext:tool(N) of
                        %% a domain's tool (eagent_ext: commerce's, the market's, ...),
                        %% in the caller: a quote, a payment or a deal is a call out
                        {_, {M, F}} ->
                            try M:F(binary_to_existing_atom(to_text(N)), Arguments)
                            catch throw:{error, _} = E -> E
                            end;
                        none -> gen_server:call(?SERVER, {execute_tool, Name, Arguments}, infinity)
                    end
            end
    end,
    Ms = erlang:monotonic_time(millisecond) - StartTime,
    case Result of
        {ok, _} ->
            breaker(Breaker, record_success),
            ?LOG_INFO("[TOOLS] ~p ok in ~p ms", [Name, Ms]);
        {error, {circuit_breaker_open, _}} ->
            ?LOG_WARNING("[TOOLS] ~p refused: its circuit breaker is open", [Name]);
        {error, Reason} ->
            %% only an outage counts against the tool; an error about the
            %% arguments means it answered
            breaker(Breaker, case outage(Reason) of true -> record_failure; false -> record_success end),
            ?LOG_WARNING("[TOOLS] ~p failed after ~p ms: ~p", [Name, Ms, Reason])
    end,
    Result.

%% STEM's circuit breaker, one per tool (stem_cb_sup, started at its first
%% outcome): a tool whose service is down (3 outages in a row) is refused for
%% 10 s, then probed; the other tools are not affected. Until 2026-11-27 one
%% breaker was asked under a name no breaker had, so it never opened.
breaker_name(Name) -> list_to_atom("tool_" ++ to_list(Name)).

breaker(Breaker, F) ->
    case whereis(list_to_atom("cb_" ++ atom_to_list(Breaker))) of
        undefined ->
            case catch stem_cb_sup:start_cb(Breaker) of
                {ok, _} -> catch stem_circuit_breaker:F(Breaker);
                {error, {already_started, _}} -> catch stem_circuit_breaker:F(Breaker);
                _ -> ok                   %% no STEM in this node
            end;
        _ -> catch stem_circuit_breaker:F(Breaker)
    end,
    ok.

%% An error that says the tool's service can't be reached or didn't answer
%% in time, as opposed to one about the request.
-spec outage(term()) -> boolean().
outage(Reason) ->
    Text = string:lowercase(unicode:characters_to_list(io_lib:format("~0tp", [Reason]))),
    lists:any(fun(W) -> string:find(Text, W) =/= nomatch end,
              ["timeout", "timed out", "econnrefused", "nxdomain", "ehostunreach", "enetunreach",
               "failed_connect", "closed", "noproc", "not reachable", "unavailable", "answered http 5"]).

to_list(A) when is_atom(A) -> atom_to_list(A);
to_list(B) when is_binary(B) -> binary_to_list(B);
to_list(L) when is_list(L) -> L.

to_text(N) -> unicode:characters_to_binary(to_list(N)).

is_mcp_tool(Name) ->
    erlang:function_exported(tools_mcp, is_mcp, 1) andalso tools_mcp:is_mcp(Name).

%% -- gen_server --------------------------------------------------------------------

init(Options) ->
    Tools = case maps:get(register_predefined, Options, true) of
        true -> predefined_tools();
        false -> #{}
    end,
    %% formal_check only where a proof checker is configured (LEAN_CHECK_URL)
    Tools1 = case maps:get(register_predefined, Options, true) andalso eagent_formal:configured() of
        true -> Tools#{formal_check => eagent_formal:tool_schema()};
        false -> Tools
    end,
    {ok, #state{tools = maps:merge(Tools1, maps:get(default_tools, Options, #{})),
                executors = maps:map(fun(_, _) -> fun predefined_executor/2 end, Tools1)}}.

handle_call({register_tool, Name, Schema}, _From, State) ->
    case is_map(Schema) andalso maps:is_key(<<"name">>, Schema) of
        true -> {reply, ok, State#state{tools = (State#state.tools)#{Name => Schema}}};
        false -> {reply, {error, invalid_schema}, State}
    end;
handle_call({register_executor, Name, Fun, _Options}, _From, State) ->
    case maps:is_key(Name, State#state.tools) of
        true -> {reply, ok, State#state{executors = (State#state.executors)#{Name => Fun}}};
        false -> {reply, {error, {unknown_tool, Name}}, State}
    end;
handle_call({unregister_tool, Name}, _From, State) ->
    {reply, ok, State#state{tools = maps:remove(Name, State#state.tools),
                            executors = maps:remove(Name, State#state.executors)}};
handle_call({get_tools, Names}, _From, State) ->
    {reply, [S || N <- Names, {ok, S} <- [maps:find(N, State#state.tools)]], State};
handle_call(list_tools, _From, State) ->
    {reply, maps:keys(State#state.tools), State};
handle_call({execute_tool, Name, Arguments}, _From, State) ->
    Result = case maps:find(Name, State#state.executors) of
        {ok, Fun} ->
            try Fun(Name, Arguments)
            catch E:R:S -> {error, {tool_execution_failed, E, R, S}}
            end;
        error ->
            {error, {unknown_tool, Name}}
    end,
    {reply, Result, State};
handle_call(_Request, _From, State) ->
    {reply, {error, unknown_request}, State}.

handle_cast(_Msg, State) -> {noreply, State}.
handle_info(_Info, State) -> {noreply, State}.
terminate(_Reason, _State) -> ok.
code_change(_OldVsn, State, _Extra) -> {ok, State}.

%% -- Built-in tools ----------------------------------------------------------------

predefined_tools() ->
    Ext = maps:from_list([{element(1, T), element(2, T)} || T <- eagent_ext:tools()]),
    maps:merge(maps:merge(eagent_owner_tools:schemas(), Ext), builtin_tools()).

builtin_tools() ->
    #{
        knowledge_base_retrieval => #{
            <<"name">> => <<"knowledge_base_retrieval">>,
            <<"description">> => <<"Semantic search over indexed documentation (manuals, specs, runbooks). Returns the most relevant text chunks with scores. An unknown domain returns the list of available domains.">>,
            <<"parameters">> => #{
                <<"type">> => <<"object">>,
                <<"properties">> => #{
                    <<"domain">> => #{
                        <<"type">> => <<"string">>,
                        <<"description">> => <<"Name of an indexed documentation domain, e.g. one per device or software component">>
                    },
                    <<"query">> => #{
                        <<"type">> => <<"string">>,
                        <<"description">> => <<"The search query or topic to find information about">>
                    },
                    <<"max_results">> => #{
                        <<"type">> => <<"integer">>,
                        <<"description">> => <<"Maximum number of chunks to return, 1-20 (default: 5)">>
                    }
                },
                <<"required">> => [<<"domain">>, <<"query">>, <<"max_results">>],
                <<"additionalProperties">> => false
            }
        },
        
        device_api => #{
            <<"name">> => <<"device_api">>,
            <<"description">> => <<"Call a device's own HTTP API, as configured in its profile. Give a path under that API (e.g. /status); the host is fixed by the profile. GET is always allowed; other methods only if the profile permits writes.">>,
            <<"parameters">> => #{
                <<"type">> => <<"object">>,
                <<"properties">> => #{
                    <<"device">> => #{<<"type">> => <<"string">>, <<"description">> => <<"Device or component id">>},
                    <<"path">> => #{<<"type">> => <<"string">>, <<"description">> => <<"Path under the device API, starting with /">>},
                    <<"method">> => #{<<"type">> => <<"string">>, <<"enum">> => [<<"GET">>, <<"POST">>, <<"PUT">>, <<"PATCH">>, <<"DELETE">>],
                                      <<"description">> => <<"Default GET">>},
                    <<"query">> => #{<<"type">> => <<"object">>, <<"description">> => <<"Query parameters">>},
                    <<"body">> => #{<<"type">> => <<"object">>, <<"description">> => <<"JSON body for writes">>}
                },
                <<"required">> => [<<"device">>, <<"path">>]
            }
        },


        %% eagent_calc: arithmetic done exactly, never in the model's head
        calculate => #{
            <<"name">> => <<"calculate">>,
            <<"description">> => <<"Evaluate an arithmetic expression exactly. Use it for every calculation in an answer (rates, totals, percentages, time left) instead of working it out yourself. Numbers, + - * / ^, % after a number (50% = 0.5), parentheses, and min(), max(), sum(), round(x) or round(x, digits), floor(), ceil(), abs(), sqrt(). Example: 6000 / 218 + 2, or round(6000 * 0.085 * 1.03, 1).">>,
            <<"parameters">> => #{
                <<"type">> => <<"object">>,
                <<"properties">> => #{
                    <<"expression">> => #{<<"type">> => <<"string">>, <<"description">> => <<"The arithmetic to evaluate">>}
                },
                <<"required">> => [<<"expression">>]
            }
        },

        %% eagent_owners: ask a related owner (another instance)
        ask_owner => #{
            <<"name">> => <<"ask_owner">>,
            <<"description">> => <<"Ask the owner of a related component (another eagent instance, by id: one this component depends on, one that depends on it, or one listed to consult). It answers from its own documentation, metrics and experience. Use it when a cause or an effect lies outside this component.">>,
            <<"parameters">> => #{
                <<"type">> => <<"object">>,
                <<"properties">> => #{
                    <<"owner">> => #{<<"type">> => <<"string">>, <<"description">> => <<"The other instance's id">>},
                    <<"question">> => #{<<"type">> => <<"string">>, <<"description">> => <<"A specific question, with the facts it needs">>}
                },
                <<"required">> => [<<"owner">>, <<"question">>]
            }
        },

        device_metrics => #{
            <<"name">> => <<"device_metrics">>,
            <<"description">> => <<"Read metrics reported by devices and software components: list devices, list a device's metrics, get recent samples, or summarise a metric over a time window (count, min, max, mean, stddev, last value, trend per minute); summary without a metric summarises every metric of the device. Analysis: trend (slope, and when the metric reaches its normal range's limit at this rate), compare (this window against one offset_minutes earlier, default a day), correlate (metric with metric2, minute by minute). A metric may be named by its id or by what it measures (\"motor temperature\"). An instance's own device is the default.">>,
            <<"parameters">> => #{
                <<"type">> => <<"object">>,
                <<"properties">> => #{
                    <<"operation">> => #{
                        <<"type">> => <<"string">>,
                        <<"enum">> => [<<"list_devices">>, <<"list_metrics">>, <<"summary">>, <<"recent">>,
                                       <<"trend">>, <<"compare">>, <<"correlate">>],
                        <<"description">> => <<"What to read">>
                    },
                    <<"device">> => #{
                        <<"type">> => <<"string">>,
                        <<"description">> => <<"Device or component id (list_metrics, summary, recent)">>
                    },
                    <<"metric">> => #{
                        <<"type">> => <<"string">>,
                        <<"description">> => <<"Metric id, or what it measures (summary, recent, trend, compare, correlate)">>
                    },
                    <<"metric2">> => #{
                        <<"type">> => <<"string">>,
                        <<"description">> => <<"The second metric (correlate)">>
                    },
                    <<"offset_minutes">> => #{
                        <<"type">> => <<"integer">>,
                        <<"description">> => <<"How far back the window to compare with starts (compare; default 1440, a day)">>
                    },
                    <<"window_minutes">> => #{
                        <<"type">> => <<"integer">>,
                        <<"description">> => <<"Time window to summarise or read, in minutes (default 60)">>
                    },
                    <<"limit">> => #{
                        <<"type">> => <<"integer">>,
                        <<"description">> => <<"Max samples for recent, newest kept (default 50, max 500)">>
                    }
                },
                <<"required">> => [<<"operation">>]
            }
        }
    }.

predefined_executor(knowledge_base_retrieval, Arguments) ->
    Domain = maps:get(<<"domain">>, Arguments, <<>>),
    Query = maps:get(<<"query">>, Arguments, <<>>),
    MaxResults = maps:get(<<"max_results">>, Arguments, 5),
    knowledge_base_search(Domain, Query, MaxResults, maps:get(<<"$own">>, Arguments, false) =:= true);
predefined_executor(calculate, #{<<"expression">> := E}) ->
    case eagent_calc:eval(E) of
        {ok, V} -> {ok, #{<<"expression">> => E, <<"result">> => V}};
        {error, Why} -> {error, <<"calculate: ", Why/binary>>}
    end;
predefined_executor(calculate, _) ->
    {error, <<"calculate needs {\"expression\": \"...\"}">>};
predefined_executor(device_metrics, Arguments) ->
    device_metrics_tool(Arguments);
predefined_executor(device_api, Arguments) ->
    device_api_tool:call(Arguments);
predefined_executor(Name, _Arguments) ->
    {error, {unknown_tool, Name}}.

%% Search knowledge base
%% Semantic search over documents indexed into vector_knowledge_store
%% (vecstore), e.g. via POST /api/knowledge/vector/index. Only existing
%% domains are searched: an unknown one returns the available list instead of
%% creating a store, since the domain name comes from the LLM. An instance's
%% own domain before any document is added is no error: an empty answer
%% ("no documentation yet"), so that a run that looked is still learned from
%% and the model is not shown other domains' names.
knowledge_base_search(Domain0, Query, MaxResults0, Own) ->
    Domain = to_bin(Domain0),
    MaxResults = clamp_results(MaxResults0),
    case vector_knowledge_store:domain_exists(Domain) of
        false when Own ->
            {ok, jsx:encode(#{<<"domain">> => Domain, <<"query">> => to_bin(Query), <<"results">> => [],
                              <<"note">> => <<"no documentation has been added for this instance yet">>})};
        false ->
            Available = [atom_to_binary(D, utf8) || D <- vector_knowledge_store:list_domains()],
            {error, {unknown_domain, Domain, #{<<"available_domains">> => Available}}};
        true ->
            case vector_knowledge_store:search(Domain, to_bin(Query), MaxResults) of
                {ok, Hits} ->
                    %% the domain's triples about what the question names (eagent_triples)
                    Facts = [[S, P, O] || #{subject := S, predicate := P, object := O}
                                              <- catch_list(fun() -> eagent_triples:facts(Domain, to_bin(Query), 8) end)],
                    {ok, jsx:encode(maps:merge(#{
                        <<"domain">> => Domain,
                        <<"query">> => to_bin(Query),
                        <<"results">> => [format_kb_hit(H) || H <- Hits]
                    }, case Facts of [] -> #{}; _ -> #{<<"facts">> => Facts} end))};
                {error, Reason} ->
                    {error, {knowledge_base_error, Reason}}
            end
    end.

%% An eagent instance searches only its own documentation: the domain is
%% its profile's docs_domain, whatever the model asked for (instances of
%% different teams share this node).
own_domain(N, Args) when (N =:= knowledge_base_retrieval orelse N =:= <<"knowledge_base_retrieval">>),
                         is_map(Args) ->
    %% "$own" (never the model's: removed first) marks the instance's own
    %% domain for the search, which runs in another process
    Clean = maps:remove(<<"$own">>, Args),
    case get(eagent_agent_id) of
        <<"profile-", Id/binary>> ->
            case catch device_profiles:get_profile(Id) of
                {ok, #{<<"docs_domain">> := D}} ->
                    %% the caller's memory breadth (eagent_callers), when the model did not say
                    Breadth = case {maps:is_key(<<"max_results">>, Clean), get(eagent_kb_breadth)} of
                        {false, B} when is_integer(B) -> #{<<"max_results">> => B};
                        _ -> #{}
                    end,
                    maps:merge(Clean#{<<"domain">> => D, <<"$own">> => true}, Breadth);
                _ -> Clean
            end;
        _ -> Clean
    end;
%% device_metrics without a device: the instance's own (its id is the
%% device's). A small model left it out and got unknown_device, then told the
%% operator the metrics could not be read (examples/device-owner, 2026-11-26).
own_domain(N, Args) when (N =:= device_metrics orelse N =:= <<"device_metrics">>), is_map(Args),
                         not is_map_key(<<"device">>, Args) ->
    case get(eagent_agent_id) of
        <<"profile-", Id/binary>> -> Args#{<<"device">> => Id};
        _ -> Args
    end;
own_domain(_, Args) -> Args.


%% Read-only view of device_metrics for agents. Unknown devices/metrics
%% return what exists, so the model can correct itself.
device_metrics_tool(Args) ->
    Op     = maps:get(<<"operation">>, Args, <<"list_devices">>),
    Device = maps:get(<<"device">>, Args, undefined),
    Metric = maps:get(<<"metric">>, Args, undefined),
    WindowMs = clamp_int(maps:get(<<"window_minutes">>, Args, 60), 1, 60 * 24 * 30, 60) * 60_000,
    Limit  = clamp_int(maps:get(<<"limit">>, Args, 50), 1, 500, 50),
    Result = case Op of
        <<"list_devices">> ->
            {ok, #{<<"devices">> => device_metrics:list_devices()}};
        <<"list_metrics">> ->
            with_device(Device, fun() ->
                {ok, #{<<"device">> => Device, <<"metrics">> => device_metrics:list_metrics(Device)}}
            end);
        %% the whole device at once: "how is the pump?" asked summary without a
        %% metric and got unknown_metric (examples/device-owner, 2026-11-26)
        <<"summary">> when Metric =:= undefined ->
            with_device(Device, fun() ->
                Each = [begin
                            M = maps:get(metric, X),
                            case device_metrics:summary(Device, M, #{window_ms => WindowMs}) of
                                {ok, Stats} -> Stats#{<<"metric">> => M};
                                {error, no_data} -> #{<<"metric">> => M, <<"no_data_in_window">> => true}
                            end
                        end || X <- device_metrics:list_metrics(Device)],
                {ok, #{<<"device">> => Device, <<"window_minutes">> => WindowMs div 60_000, <<"metrics">> => Each}}
            end);
        <<"summary">> ->
            with_metric(Device, Metric, fun(M) ->
                case device_metrics:summary(Device, M, #{window_ms => WindowMs}) of
                    {ok, Stats} -> {ok, Stats#{<<"device">> => Device, <<"metric">> => M}};
                    {error, no_data} ->
                        {error, {no_data_in_window, #{<<"window_minutes">> => WindowMs div 60_000}}}
                end
            end);
        <<"trend">> ->
            with_metric(Device, Metric, fun(M) -> metric_trend(Device, M, WindowMs) end);
        <<"compare">> ->
            Offset = clamp_int(maps:get(<<"offset_minutes">>, Args, 1440), 1, 60 * 24 * 60, 1440) * 60_000,
            %% windows that overlap compare a window with itself: at most the offset long
            with_metric(Device, Metric, fun(M) -> metric_compare(Device, M, min(WindowMs, Offset), Offset) end);
        <<"correlate">> ->
            with_metric(Device, Metric, fun(M) ->
                with_metric(Device, maps:get(<<"metric2">>, Args, undefined), fun(M2) ->
                    metric_correlate(Device, M, M2, WindowMs)
                end)
            end);
        <<"recent">> ->
            with_metric(Device, Metric, fun(M) ->
                Since = erlang:system_time(millisecond) - WindowMs,
                Samples = device_metrics:recent(Device, M, #{since => Since, limit => Limit}),
                {ok, #{<<"device">> => Device, <<"metric">> => M,
                       <<"samples">> => [#{<<"ts">> => T, <<"value">> => V} || {T, V} <- Samples]}}
            end);
        _ ->
            {error, {unknown_operation, Op}}
    end,
    case Result of
        {ok, Map} -> {ok, jsx:encode(Map)};
        Err       -> Err
    end.

with_device(Device, Fun) ->
    case is_binary(Device) andalso device_metrics:known_device(Device) of
        true  -> Fun();
        false ->
            %% what exists, so the model can correct itself; a fleet's ids would
            %% flood its prompt: at most ?MAX_LISTED, and how many there are
            Known = [maps:get(device, D) || D <- device_metrics:list_devices()],
            {error, {unknown_device, Device, #{<<"available_devices">> => lists:sublist(Known, ?MAX_LISTED),
                                               <<"devices_total">> => length(Known)}}}
    end.

%% The metric by its id, or by what it measures: "temperature" finds tt_101
%% when the profile describes it so and nothing else matches as well
%% (models guess plain words; plants name metrics by tags). A metric that
%% isn't found lists the metrics with their descriptions.
with_metric(Device, Metric, Fun) ->
    with_device(Device, fun() ->
        Known = [maps:get(metric, M) || M <- device_metrics:list_metrics(Device)],
        Described = described_metrics(Device, Known),
        Call = Fun,
        case is_binary(Metric) andalso lists:member(Metric, Known) of
            true -> Call(Metric);
            false ->
                case resolve_metric(Metric, Described) of
                    {ok, M} ->
                        case Call(M) of
                            {ok, R} when is_map(R) -> {ok, R#{<<"metric">> => M, <<"resolved_from">> => Metric}};
                            Other -> Other
                        end;
                    none ->
                        {error, {unknown_metric, Metric,
                                 #{<<"available_metrics">> => [#{<<"metric">> => N, <<"measures">> => D}
                                                               || {N, D} <- Described]}}}
                end
        end
    end).

described_metrics(Device, Known) ->
    Descs = case catch device_profiles:get_profile(Device) of
        {ok, P} -> maps:from_list([{N, iolist_to_binary([maps:get(<<"description">>, M, <<>>),
                                                          case maps:get(<<"unit">>, M, undefined) of
                                                              U when is_binary(U), U =/= <<>> -> [" (", U, ")"];
                                                              _ -> []
                                                          end])}
                                   || #{<<"name">> := N} = M <- maps:get(<<"metrics">>, P, []), is_binary(N)]);
        _ -> #{}
    end,
    [{N, maps:get(N, Descs, <<>>)} || N <- Known].

%% The one metric whose id and description share the most words with Asked
%% (a word of 4+ letters may match by its start: "temp" ~ "temperature").
resolve_metric(Asked, Described) when is_binary(Asked), Asked =/= <<>> ->
    Want = metric_words(Asked),
    Scored = lists:reverse(lists:sort([{length([W || W <- Want, matches_word(W, metric_words(<<N/binary, " ", D/binary>>))]), N}
                                       || {N, D} <- Described])),
    case Scored of
        [{S, N} | Rest] when S > 0 ->
            case [x || {S2, _} <- Rest, S2 =:= S] of
                [] -> {ok, N};
                _ -> none                                %% two equally good: don't guess
            end;
        _ -> none
    end;
resolve_metric(_, _) ->
    none.

metric_words(B) ->
    [W || W <- re:split(string:lowercase(B), "[^\\p{L}\\p{N}]+", [unicode, ucp, {return, binary}, trim]),
          byte_size(W) >= 3, not lists:member(W, [<<"the">>, <<"and">>, <<"now">>, <<"current">>, <<"value">>])].

matches_word(W, Words) ->
    lists:any(fun(X) -> X =:= W orelse
                        (byte_size(W) >= 4 andalso byte_size(X) >= 4 andalso
                         (binary:longest_common_prefix([W, X]) >= 4))
              end, Words).

%% -- analysis: trend, compare, correlate ---------------------------------------------

samples_between(Device, Metric, From, To) ->
    [{T, V} || {T, V} <- device_metrics:recent(Device, Metric, #{since => From, limit => 1_000_000}),
               T =< To, is_number(V)].

%% Least-squares slope per minute, and when the metric reaches its normal
%% range's limit at that rate.
metric_trend(Device, Metric, WindowMs) ->
    Now = erlang:system_time(millisecond),
    case samples_between(Device, Metric, Now - WindowMs, Now) of
        S when length(S) < 3 -> {error, {too_few_samples, #{<<"samples">> => length(S), <<"needed">> => 3}}};
        S ->
            Xs = [(T - Now) / 60_000 || {T, _} <- S],
            Ys = [V || {_, V} <- S],
            {Slope, Intercept, R2} = regression(Xs, Ys),
            {_, Last} = lists:last(S),
            {Lo, Hi} = metric_range(Device, Metric),
            Eta = if
                Slope > 0, is_number(Hi), Last < Hi -> #{<<"reaches_max_in_minutes">> => round1((Hi - Last) / Slope), <<"max">> => Hi};
                Slope < 0, is_number(Lo), Last > Lo -> #{<<"reaches_min_in_minutes">> => round1((Lo - Last) / Slope), <<"min">> => Lo};
                true -> #{}
            end,
            {ok, Eta#{<<"device">> => Device, <<"metric">> => Metric, <<"window_minutes">> => WindowMs div 60_000,
                      <<"samples">> => length(S), <<"last">> => Last,
                      <<"slope_per_minute">> => round4(Slope), <<"fit_r2">> => round4(R2),
                      <<"value_now_by_fit">> => round4(Intercept),
                      <<"note">> => <<"a straight-line fit: with fit_r2 below about 0.5 the values do not follow a line">>}}
    end.

%% This window against the same length offset earlier.
metric_compare(Device, Metric, WindowMs, Offset) ->
    Now = erlang:system_time(millisecond),
    A = [V || {_, V} <- samples_between(Device, Metric, Now - WindowMs, Now)],
    B = [V || {_, V} <- samples_between(Device, Metric, Now - Offset - WindowMs, Now - Offset)],
    case {A, B} of
        {[], _} -> {error, {no_data_in_window, now}};
        {_, []} -> {error, {no_data_in_window, #{<<"earlier_window_starts_minutes_ago">> => (Offset + WindowMs) div 60_000}}};
        _ ->
            {MA, MB} = {mean(A), mean(B)},
            {ok, #{<<"device">> => Device, <<"metric">> => Metric, <<"window_minutes">> => WindowMs div 60_000,
                   <<"offset_minutes">> => Offset div 60_000,
                   <<"now">> => window_stats(A), <<"earlier">> => window_stats(B),
                   <<"mean_change">> => round4(MA - MB),
                   <<"mean_change_percent">> => case MB == 0 of true -> null; false -> round1(100 * (MA - MB) / abs(MB)) end}}
    end.

%% Pearson's r of two metrics over the window, from their per-minute means.
metric_correlate(Device, M1, M2, WindowMs) ->
    Now = erlang:system_time(millisecond),
    PerMin = fun(M) -> maps:map(fun(_, Vs) -> mean(Vs) end,
                                lists:foldl(fun({T, V}, Acc) -> maps:update_with(T div 60_000, fun(L) -> [V | L] end, [V], Acc) end,
                                            #{}, samples_between(Device, M, Now - WindowMs, Now)))
             end,
    {P1, P2} = {PerMin(M1), PerMin(M2)},
    Pairs = [{maps:get(K, P1), maps:get(K, P2)} || K <- maps:keys(P1), maps:is_key(K, P2)],
    case length(Pairs) of
        N when N < 5 -> {error, {too_few_shared_minutes, #{<<"minutes">> => N, <<"needed">> => 5}}};
        N ->
            R = pearson([X || {X, _} <- Pairs], [Y || {_, Y} <- Pairs]),
            {ok, #{<<"device">> => Device, <<"metric">> => M1, <<"metric2">> => M2, <<"minutes_compared">> => N,
                   <<"pearson_r">> => case R of undefined -> null; _ -> round4(R) end,
                   <<"reading">> => case R of
                                        undefined -> <<"one of them did not vary: no correlation to measure">>;
                                        _ when abs(R) >= 0.7 -> <<"strongly related">>;
                                        _ when abs(R) >= 0.4 -> <<"moderately related">>;
                                        _ -> <<"hardly related">>
                                    end,
                   <<"note">> => <<"related is not caused: a third thing may drive both">>}}
    end.

metric_range(Device, Metric) ->
    case catch device_profiles:get_profile(Device) of
        {ok, P} ->
            case [M || #{<<"name">> := N} = M <- maps:get(<<"metrics">>, P, []), N =:= Metric] of
                [M | _] -> {maps:get(<<"min">>, M, undefined), maps:get(<<"max">>, M, undefined)};
                [] -> {undefined, undefined}
            end;
        _ -> {undefined, undefined}
    end.

window_stats(Vs) ->
    #{<<"count">> => length(Vs), <<"mean">> => round4(mean(Vs)), <<"min">> => lists:min(Vs), <<"max">> => lists:max(Vs)}.

mean(Vs) -> lists:sum(Vs) / length(Vs).

regression(Xs, Ys) ->
    MX = mean(Xs), MY = mean(Ys),
    Sxx = lists:sum([(X - MX) * (X - MX) || X <- Xs]),
    Sxy = lists:sum([(X - MX) * (Y - MY) || {X, Y} <- lists:zip(Xs, Ys)]),
    Syy = lists:sum([(Y - MY) * (Y - MY) || Y <- Ys]),
    Slope = case Sxx == 0 of true -> 0.0; false -> Sxy / Sxx end,
    Intercept = MY - Slope * MX,
    R2 = case Sxx == 0 orelse Syy == 0 of true -> 0.0; false -> (Sxy * Sxy) / (Sxx * Syy) end,
    {Slope, Intercept, R2}.

pearson(Xs, Ys) ->
    MX = mean(Xs), MY = mean(Ys),
    Sxy = lists:sum([(X - MX) * (Y - MY) || {X, Y} <- lists:zip(Xs, Ys)]),
    Sxx = lists:sum([(X - MX) * (X - MX) || X <- Xs]),
    Syy = lists:sum([(Y - MY) * (Y - MY) || Y <- Ys]),
    case Sxx == 0 orelse Syy == 0 of
        true -> undefined;
        false -> Sxy / math:sqrt(Sxx * Syy)
    end.

round1(X) -> round(X * 10) / 10.
round4(X) -> round(X * 10000) / 10000.

clamp_int(N, Lo, Hi, _Default) when is_integer(N) -> max(Lo, min(Hi, N));
clamp_int(_, _Lo, _Hi, Default) -> Default.

format_kb_hit({Score, Id, Meta}) ->
    #{<<"id">> => Id,
      <<"score">> => round(Score * 1000) / 1000,
      <<"text">> => maps:get(<<"text">>, Meta, <<>>),
      <<"metadata">> => maps:remove(<<"text">>, Meta)}.

clamp_results(N) when is_integer(N) -> max(1, min(N, 20));
clamp_results(_) -> 5.

to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L);
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8).

format_tools_for_openai(Tools) when is_list(Tools) ->
    lists:map(fun(Tool) ->
        #{
            <<"type">> => <<"function">>,
            <<"function">> => #{
                <<"name">>        => maps:get(<<"name">>,        Tool),
                <<"description">> => maps:get(<<"description">>, Tool),
                <<"parameters">>  => maps:get(<<"parameters">>,  Tool)
            }
        }
    end, Tools);
format_tools_for_openai(Tools) ->
    format_tools_for_openai([Tools]).

element_type(Value) when is_atom(Value) -> atom;
element_type(Value) when is_binary(Value) -> binary;
element_type(Value) when is_list(Value) -> list;
element_type(Value) when is_map(Value) -> map;
element_type(Value) when is_tuple(Value) -> tuple;
element_type(Value) when is_integer(Value) -> integer;
element_type(Value) when is_float(Value) -> float;
element_type(Value) when is_pid(Value) -> pid;
element_type(Value) when is_reference(Value) -> reference;
element_type(_) -> unknown.

catch_list(F) -> try F() of L when is_list(L) -> L; _ -> [] catch _:_ -> [] end.
