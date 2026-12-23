%% eagent_approvals.erl
%% Decisions that wait for an instance's owner (profile `owner`, policy in
%% profile `approval`):
%%   write      the model, or a replayed procedure, wants to change the
%%              target (device_api POST / PUT / PATCH / DELETE), or to run
%%              an MCP tool not marked read-only (tools_mcp). The call is
%%              not made; it waits here. Approved, it is made then
%%              (device_api_tool:call_approved/1) and its result kept;
%%              rejected or not decided within approval.expire_hours (24),
%%              it never runs.
%%   procedure  a learned procedure qualified for the fast path; with
%%              approval.procedures it waits as "awaiting_approval" instead
%%              of going live. Approved: committed; rejected: retired.
%%   proposal   a plan for people to carry out (eagent_averato: an agent in a
%%              chat or a call proposes; the engineer approves from the
%%              messenger). Nothing runs: the decision is recorded, and the
%%              agent follows it through.
%%   document   an instance's edit of a document in its domain (eagent_docs,
%%              the doc_edit tool). Approved, it is made then, unless the
%%              document changed since (then failed: nothing overwritten).
%%   (a domain's) any other kind, registered by an extension (eagent_ext,
%%              approval_kinds): its module carries the decision out
%%              (approved/1, rejected/1); commerce's is "commerce".
%%   api_url    a client team asks for an API base URL outside what it may
%%              call (eagent_client_urls:propose/3); decided by the operator.
%%              Approved: the client may call URLs under it, and the
%%              instance's api_base_url is set to it.
%% With an owner, writes wait by default (approval.writes); procedures only
%% with approval.procedures. Without an owner nothing waits.
%%
%% Requests are listed on the dashboard and by list/1
%% (GET /api/eagents/approvals), decided with decide/4, announced on MQTT
%% (eagent/approvals/<instance>) when the bridge runs. Kept in ETS,
%% snapshotted to AGENTS_STATS_DIR (eagent_approvals.ets); decided ones for
%% 30 days. eagent has no per-person logins: whoever holds the API token may
%% decide; the name given is recorded.
-module(eagent_approvals).
-behaviour(gen_server).

-export([start_link/0, policy/1, request/1, list/1, decide/4, get/1, forget/1, annotate/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).
-compile({no_auto_import, [get/1]}).

-define(TAB, eagent_approvals).
-define(TICK_MS, 60_000).
-define(KEEP_DECIDED_MS, 30 * 86_400_000).

%% -- API ----------------------------------------------------------------------

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% What waits for this profile's owner.
-spec policy(map()) -> #{owner := map() | null, writes := boolean(), procedures := boolean(),
                         expire_ms := pos_integer()}.
policy(P) ->
    Owner = case maps:get(<<"owner">>, P, undefined) of #{} = O -> O; _ -> null end,
    A = case maps:get(<<"approval">>, P, #{}) of #{} = X -> X; _ -> #{} end,
    #{owner => Owner,
      writes => Owner =/= null andalso maps:get(<<"writes">>, A, true),
      procedures => Owner =/= null andalso maps:get(<<"procedures">>, A, false),
      expire_ms => maps:get(<<"expire_hours">>, A, 24) * 3_600_000}.

%% A new request (or the same one already pending: a model retrying a write
%% does not queue it twice). Req: instance, kind (write | procedure), action
%% (write: the device_api arguments) or procedure (id), summary.
-spec request(map()) -> {ok, map()} | {error, term()}.
request(Req) ->
    gen_server:call(?MODULE, {request, Req}).

%% Opts: status => pending | all (default pending), instance => Id | {prefix, P}.
-spec list(map()) -> [map()].
list(Opts) ->
    Status = maps:get(status, Opts, pending),
    Inst = maps:get(instance, Opts, all),
    L = [A || {_, A} <- ets:tab2list(?TAB),
              eagent_scope:match(Inst, maps:get(instance, A)),
              Status =:= all orelse maps:get(status, A) =:= <<"pending">>],
    lists:sort(fun(A, B) -> maps:get(requested_at, A) >= maps:get(requested_at, B) end, L).

-spec get(binary()) -> {ok, map()} | not_found.
get(Id) ->
    case ets:lookup(?TAB, Id) of
        [{_, A}] -> {ok, A};
        [] -> not_found
    end.

%% approve | reject a pending request. An approved write is made now, in the
%% caller; its outcome is the request's status (executed | failed).
-spec decide(binary(), approve | reject, binary() | null, binary() | null) ->
    {ok, map()} | {error, not_found | {not_pending, binary()}}.
decide(Id, Decision, By, Note) ->
    case gen_server:call(?MODULE, {claim, Id, Decision, By, Note}) of
        {ok, #{kind := <<"write">>, action := Action} = A} when Decision =:= approve ->
            Result = case Action of
                #{<<"mcp_tool">> := Tool, <<"args">> := Args} -> catch tools_mcp:call_approved(Tool, Args);
                _ -> catch device_api_tool:call_approved(Action)
            end,
            {Status, Out} = case Result of
                {ok, Body} -> {<<"executed">>, Body};
                Other -> {<<"failed">>, iolist_to_binary(io_lib:format("~0p", [Other]))}
            end,
            finish(A, #{status => Status, result => Out});
        {ok, #{kind := <<"procedure">>, procedure := ProcId} = A} ->
            New = case Decision of approve -> <<"committed">>; reject -> <<"retired">> end,
            _ = fast_path:set_status(ProcId, New),
            finish(A, #{status => case Decision of approve -> <<"approved">>; reject -> <<"rejected">> end});
        {ok, #{kind := <<"document">>, action := Action} = A} when Decision =:= approve ->
            {Status, Out} = case catch eagent_docs:apply_approved(Action) of
                {ok, #{<<"version">> := V}} -> {<<"executed">>, #{<<"version">> => V}};
                {error, {conflict, V}} ->
                    {<<"failed">>, iolist_to_binary(io_lib:format("the document changed since (now version ~b): "
                                                                  "not applied", [V]))};
                Other -> {<<"failed">>, iolist_to_binary(io_lib:format("~0p", [Other]))}
            end,
            finish(A, #{status => Status, result => Out});
        %% a domain's kind (eagent_ext): its module carries the decision out
        {ok, #{kind := Kind, action := Action} = A} when is_binary(Kind), Kind =/= <<"write">>,
                                                         Kind =/= <<"procedure">>, Kind =/= <<"document">>,
                                                         Kind =/= <<"proposal">>, Kind =/= <<"api_url">> ->
            case eagent_ext:approval_kind(Kind) of
                none when Decision =:= approve ->
                    finish(A, #{status => <<"failed">>, result => <<"no extension in this release decides this kind">>});
                none -> finish(A, #{status => <<"rejected">>});
                Mod when Decision =:= reject ->
                    _ = catch ext_call(Mod, rejected, Action, A),
                    finish(A, #{status => <<"rejected">>});
                Mod ->
                    {Status, Out} = case catch ext_call(Mod, approved, Action, A) of
                        {ok, R} -> {<<"executed">>, R};
                        %% the module's own words, as the owner will read them
                        {error, Why} when is_binary(Why) -> {<<"failed">>, Why};
                        Other -> {<<"failed">>, iolist_to_binary(io_lib:format("~0p", [Other]))}
                    end,
                    finish(A, #{status => Status, result => Out})
            end;
        {ok, #{kind := <<"proposal">>} = A} ->
            finish(A, #{status => case Decision of approve -> <<"approved">>; reject -> <<"rejected">> end});
        {ok, #{kind := <<"api_url">>, client := Client, url := Url, instance := Inst} = A} when Decision =:= approve ->
            ok = eagent_client_urls:approve(Client, Url),
            Applied = case catch device_profiles:get_profile(Inst) of
                {ok, P} -> element(1, catch device_profiles:put_profile(P#{<<"api_base_url">> => Url})) =:= ok;
                _ -> false
            end,
            finish(A, #{status => <<"approved">>, applied => Applied});
        {ok, A} ->                                         %% rejected
            finish(A, #{status => <<"rejected">>});
        Err ->
            Err
    end.

%% annotate(Id, Fields): add fields to a request (a signed proposal, a signed
%% decision), without deciding it.
-spec annotate(binary(), map()) -> {ok, map()} | {error, not_found}.
annotate(Id, Fields) ->
    gen_server:call(?MODULE, {annotate, Id, Fields}).

%% An instance is gone: its pending requests are cancelled (never run).
-spec forget(binary()) -> ok.
forget(Inst) ->
    gen_server:call(?MODULE, {forget, Inst}).

%% -- gen_server ---------------------------------------------------------------

init([]) ->
    process_flag(trap_exit, true),
    Dir = ets_snapshot:usable_dir(eagent_stats:dir()),
    _ = ets_snapshot:restore(?TAB, Dir, fun() ->
            ets:new(?TAB, [named_table, set, protected, {read_concurrency, true}]) end),
    erlang:send_after(?TICK_MS, self(), tick),
    {ok, #{dir => Dir}}.

handle_call({request, #{instance := Inst, kind := Kind} = Req}, _From, S) ->
    KindB = atom_to_binary(Kind),
    Same = [A || {_, #{status := <<"pending">>, instance := I, kind := K} = A} <- ets:tab2list(?TAB),
                 I =:= Inst, K =:= KindB,
                 maps:get(action, A, null) =:= maps:get(action, Req, null),
                 maps:get(procedure, A, null) =:= maps:get(procedure, Req, null),
                 maps:get(url, A, null) =:= maps:get(url, Req, null)],
    case Same of
        [A | _] -> {reply, {ok, A}, S};
        [] ->
            Policy = case catch device_profiles:get_profile(Inst) of
                {ok, P} -> policy(P);
                _ -> policy(#{})
            end,
            Now = now_ms(),
            Id = <<"appr_", (binary:encode_hex(crypto:strong_rand_bytes(6), lowercase))/binary>>,
            A = #{id => Id, instance => Inst, kind => KindB, status => <<"pending">>,
                  owner => maps:get(owner, Policy), requested_at => Now,
                  %% a write, or a domain's kind (eagent_ext), expires: never approved by mistake days later
                  expires_at => case Kind =:= write orelse eagent_ext:approval_kind(KindB) =/= none of
                                    true -> Now + maps:get(expire_ms, Policy);
                                    false -> null
                                end,
                  action => maps:get(action, Req, null), procedure => maps:get(procedure, Req, null),
                  client => maps:get(client, Req, null), url => maps:get(url, Req, null),
                  summary => maps:get(summary, Req, null)},
            ets:insert(?TAB, {Id, A}),
            save(S),
            logger:notice("[eagent_approvals] ~s waits for the owner of ~s: ~s", [Id, Inst, maps:get(summary, A)]),
            publish(A#{event => requested}),
            {reply, {ok, A}, S}
    end;
handle_call({claim, Id, Decision, By, Note}, _From, S) ->
    case ets:lookup(?TAB, Id) of
        [{_, #{status := <<"pending">>} = A}] ->
            A1 = A#{status => <<"deciding">>, decision => atom_to_binary(Decision),
                    decided_by => By, decided_at => now_ms(), note => Note},
            ets:insert(?TAB, {Id, A1}),
            {reply, {ok, A1}, S};
        [{_, #{status := St}}] ->
            {reply, {error, {not_pending, St}}, S};
        [] ->
            {reply, {error, not_found}, S}
    end;
handle_call({annotate, Id, Fields}, _From, S) ->
    case ets:lookup(?TAB, Id) of
        [{_, A}] ->
            A1 = maps:merge(A, Fields),
            ets:insert(?TAB, {Id, A1}),
            save(S),
            {reply, {ok, A1}, S};
        [] -> {reply, {error, not_found}, S}
    end;
handle_call({finish, Id, Fields}, _From, S) ->
    case ets:lookup(?TAB, Id) of
        [{_, A}] ->
            A1 = maps:merge(A, Fields),
            ets:insert(?TAB, {Id, A1}),
            save(S),
            publish(A1#{event => decided}),
            {reply, {ok, A1}, S};
        [] ->
            {reply, {error, not_found}, S}
    end;
handle_call({forget, Inst}, _From, S) ->
    Now = now_ms(),
    [ets:insert(?TAB, {Id, A#{status => <<"cancelled">>, decided_at => Now,
                              note => <<"the instance was deleted">>}})
     || {Id, #{instance := I, status := <<"pending">>} = A} <- ets:tab2list(?TAB), I =:= Inst],
    save(S),
    {reply, ok, S};
handle_call(_Req, _From, S) ->
    {reply, {error, unknown_request}, S}.

handle_cast(_Msg, S) -> {noreply, S}.

handle_info(tick, S) ->
    Now = now_ms(),
    [begin
         ets:insert(?TAB, {Id, A#{status => <<"expired">>, decided_at => Now}}),
         logger:notice("[eagent_approvals] ~s expired: the owner did not decide", [Id]),
         publish(A#{status => <<"expired">>, event => expired})
     end || {Id, #{status := <<"pending">>, expires_at := Exp} = A} <- ets:tab2list(?TAB),
            is_integer(Exp), Exp < Now],
    Cut = Now - ?KEEP_DECIDED_MS,
    [ets:delete(?TAB, Id) || {Id, #{status := St, decided_at := T}} <- ets:tab2list(?TAB),
                             St =/= <<"pending">>, is_integer(T), T < Cut],
    save(S),
    erlang:send_after(?TICK_MS, self(), tick),
    {noreply, S};
handle_info(_Info, S) ->
    {noreply, S}.

terminate(_Reason, S) -> save(S).
code_change(_OldVsn, S, _Extra) -> {ok, S}.

%% -- Internal -----------------------------------------------------------------

finish(#{id := Id}, Fields) ->
    gen_server:call(?MODULE, {finish, Id, Fields}, 30_000).

publish(#{instance := Inst, event := Ev} = A) ->
    eagent_events:emit(<<"approval.", (atom_to_binary(Ev))/binary>>, Inst, maps:remove(event, A)),
    case whereis(mqtt_client) of
        undefined -> ok;
        _ -> catch mqtt_client:publish(<<"eagent/approvals/", Inst/binary>>, jsx:encode(A), 1)
    end,
    ok.

save(#{dir := undefined}) -> ok;
save(#{dir := Dir}) ->
    case ets_snapshot:save([?TAB], Dir) of
        ok -> ok;
        Err -> logger:warning("[eagent_approvals] snapshot to ~s failed: ~p", [Dir, Err])
    end.

now_ms() -> erlang:system_time(millisecond).

%% A domain's module decides with the whole approval (instance, who decided, when) when it
%% exports approved/2 or rejected/2; with the action alone otherwise.
ext_call(Mod, F, Action, Approval) ->
    _ = code:ensure_loaded(Mod),
    case erlang:function_exported(Mod, F, 2) of
        true -> Mod:F(Action, Approval);
        false -> Mod:F(Action)
    end.
