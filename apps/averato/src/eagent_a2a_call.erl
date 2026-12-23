%% eagent_a2a_call: an eagent instance calling another member of the agent
%% network (formats v0.2 §4, plan D2), as the Averato reference caller does:
%%
%%   - a session key per target, an Ed25519 key certified once by the
%%     instance's hybrid key in the key process (fvllmp-a2a-session-key, an
%%     hour; renewed when less than RENEW_S is left);
%%   - each request signed with it (fvllmp-a2a-request), its body hash over
%%     params without metadata.fvllmp; A2A 1.0 shapes and the A2A-Version
%%     header;
%%   - the bundle sent once per target, then its hash; sent again when the
%%     target says bundle_required (it may have forgotten it);
%%   - the task reference it starts remembered (eagent_a2a_net:mine/1), so a
%%     chain that comes back here is refused as a cycle;
%%   - the target's receipt checked before the answer is trusted: signed by
%%     the target, naming this caller, this request and these artifacts.
%%
%% The caller's own grant must allow a2a:call, and the depth its own limit.
%% The request goes through outbound_policy: in local-only mode (the default)
%% only targets at loopback or private addresses are reached.
-module(eagent_a2a_call).

-export([call/4]).

-define(SESSIONS, eagent_a2a_call_sessions).  %% {{Instance, TargetId}, SPub, SPriv, Item, ExpS, SentTo}
-define(LIFE_S, 3600).
-define(RENEW_S, 600).
-define(REQ_LIFE_S, 300).
-define(TIMEOUT_MS, 1_500_000).

%% call(Instance, #{id := TargetId, url := Url}, Text, Opts) ->
%%   {ok, #{task, answer, receipt}} | {error, Why}
%% Opts: parent (the chain's origin, default -), depth (default 0).
call(Instance, #{id := TargetId, url := Url}, Text, Opts) when is_binary(Text) ->
    try
        {Me, Terms, Bundle} = me(Instance),
        Depth = maps:get(depth, Opts, 0),
        lists:member(<<"a2a:call">>, maps:get(<<"scopes">>, Terms, [])) orelse throw(not_allowed),
        Depth =< max_depth(Terms) orelse throw(too_deep),
        Now = erlang:system_time(second),
        S = session(Instance, Me, TargetId, Now),
        Ref = <<"t-out-", (uuid())/binary>>,
        ok = eagent_a2a_net:mine(Ref),
        Parent = maps:get(parent, Opts, <<"-">>),
        P0 = #{<<"message">> => #{<<"role">> => <<"ROLE_USER">>, <<"messageId">> => uuid(), <<"contextId">> => Ref,
                                  <<"parts">> => [#{<<"text">> => Text, <<"mediaType">> => <<"text/plain">>}]}},
        send(Instance, S, Me, TargetId, Url, P0, Parent, Depth, Bundle, Now, 2)
    catch
        throw:Why -> {error, Why}
    end.

send(_, _, _, _, _, _, _, _, _, _, 0) -> {error, bundle_required};
send(Instance, S, Me, TargetId, Url, P0, Parent, Depth, Bundle, Now, Tries) ->
    {_, SPub, SPriv, Item, _, Sent} = S,
    St = iolist_to_binary(lists:join(<<"|">>, [<<"fvllmp-a2a-request">>, Me, TargetId, <<"SendMessage">>,
                                                eagent_a2a_net:body_sha(P0), uuid(), rfc3339(Now + ?REQ_LIFE_S),
                                                Parent, integer_to_binary(Depth)])),
    Hex = binary:encode_hex(SPub, lowercase),
    Req = #{<<"statement">> => St, <<"session_key">> => Hex,
            <<"session_sig">> => base64:encode(crypto:sign(eddsa, none, St, [SPriv, ed25519]))},
    F = case Sent of
            true -> #{<<"bundle_sha256">> => eagent_jcs:sha256_hex(Bundle), <<"request">> => Req};
            false -> #{<<"bundle">> => Bundle, <<"session_key">> => Item, <<"request">> => Req}
        end,
    Params = P0#{<<"metadata">> => #{<<"fvllmp">> => F}},
    Body = jsx:encode(#{<<"jsonrpc">> => <<"2.0">>, <<"id">> => 1, <<"method">> => <<"SendMessage">>, <<"params">> => Params}),
    Headers = [{"a2a-version", "1.0"}],
    %% as every agent HTTP call: local-only mode reaches private addresses only
    case outbound_policy:request(post, {binary_to_list(Url), Headers, "application/json", Body},
                                 [{timeout, ?TIMEOUT_MS}], [{body_format, binary}]) of
        {ok, {{_, 200, _}, _, RB}} ->
            case catch jsx:decode(RB, [return_maps]) of
                #{<<"result">> := #{<<"task">> := T} = R} ->
                    sent(Instance, TargetId),
                    answer(T, R, Me, TargetId, St);
                #{<<"error">> := #{<<"data">> := #{<<"fvllmp">> := <<"bundle_required">>}}} ->
                    %% the target forgot this caller: everything again
                    S1 = setelement(6, S, false),
                    ets:insert(?SESSIONS, S1),
                    send(Instance, S1, Me, TargetId, Url, P0, Parent, Depth, Bundle, Now, Tries - 1);
                #{<<"error">> := #{<<"data">> := #{<<"fvllmp">> := Code}}} -> {error, {refused, Code}};
                #{<<"error">> := #{<<"message">> := M}} -> {error, {target_error, M}};
                _ -> {error, bad_answer}
            end;
        {ok, {{_, Code, _}, _, _}} -> {error, {http, Code}};
        {error, {non_local_endpoint, _} = W} -> {error, W};
        {error, Why} -> {error, {unreachable, Why}}
    end.

%% The answer counts only with the target's receipt for exactly this request
%% and these artifacts.
answer(#{<<"id">> := TaskId} = T, R, Me, TargetId, St) ->
    Arts = maps:get(<<"artifacts">>, T, []),
    Receipt = case R of #{<<"metadata">> := #{<<"fvllmp">> := #{<<"receipt">> := X}}} -> X; _ -> none end,
    RSha = binary:encode_hex(crypto:hash(sha256, St), lowercase),
    ArtSha = eagent_jcs:sha256_hex(Arts),
    case eagent_proposals:check_item(Receipt, <<"fvllmp-a2a-receipt">>) of
        {ok, TargetId, [TargetId, Me, TaskId, RSha, ArtSha, State, _At]} ->
            {ok, #{task => T, answer => text_of(Arts), receipt => Receipt, state => State}};
        {ok, _, _} -> {error, receipt_does_not_match};
        _ -> {error, no_valid_receipt}
    end;
answer(_, _, _, _, _) -> {error, bad_answer}.

text_of(Arts) ->
    iolist_to_binary(lists:join(<<"\n">>, [T || #{<<"parts">> := Ps} <- Arts, #{<<"text">> := T} <- Ps, is_binary(T)])).

%% The caller: this instance, a member, its grant's terms and its bundle.
me(Instance) ->
    case {catch eagent_membership:stored(Instance), catch eagent_membership:current(Instance)} of
        {{ok, #{<<"parts">> := #{<<"grant">> := G}}}, {ok, B}} ->
            {ok, Pub, _} = eagent_membership:instance_key(Instance),
            {eagent_sig:id(Pub), maps:get(<<"body">>, G, #{}), B};
        _ -> throw(not_a_member)
    end.

max_depth(#{<<"max_delegation_depth">> := D}) when is_integer(D) -> D;
max_depth(_) -> 3.

%% A session key for this target, kept and renewed before it ends.
session(Instance, Me, TargetId, Now) ->
    ensure_table(),
    Key = {Instance, TargetId},
    case ets:lookup(?SESSIONS, Key) of
        [{_, _, _, _, Exp, _} = S] when Exp - Now > ?RENEW_S -> S;
        _ ->
            {SPub, SPriv} = crypto:generate_key(eddsa, ed25519),
            {ok, Pub, Priv} = eagent_membership:instance_key(Instance),
            Exp = Now + ?LIFE_S,
            {ok, Item} = eagent_membership:item(<<"fvllmp-a2a-session-key">>,
                                                [Me, TargetId, binary:encode_hex(SPub, lowercase), rfc3339(Now), rfc3339(Exp)],
                                                Priv, Pub),
            S = {Key, SPub, SPriv, Item, Exp, false},
            ets:insert(?SESSIONS, S),
            S
    end.

sent(Instance, TargetId) ->
    catch ets:update_element(?SESSIONS, {Instance, TargetId}, {6, true}).

ensure_table() ->
    case ets:whereis(?SESSIONS) of
        undefined ->
            %% owned by eagent_a2a_net, which outlives the callers
            gen_server:call(eagent_a2a_net, {table, ?SESSIONS});
        _ -> ok
    end.

uuid() -> binary:encode_hex(crypto:strong_rand_bytes(16), lowercase).

rfc3339(S) -> list_to_binary(calendar:system_time_to_rfc3339(S, [{offset, "Z"}])).
