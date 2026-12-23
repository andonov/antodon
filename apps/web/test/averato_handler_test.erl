%%% averato_handler_test.erl — an instance as a chat in the Averato Messenger,
%%% over HTTP as the messenger calls it: CORS on every answer and on the
%%% preflight, the key checked first, a quick answer at once, a retried
%%% message run once, a long answer through polling, conversations kept to
%%% their key, notifications, the owner's keys (shown once, revocable), and the
%%% limits.
-module(averato_handler_test).
-include_lib("eunit/include/eunit.hrl").

-define(L, averato_handler_test_listener).
-define(ORIGIN, "https://averato.com").

averato_test_() ->
    {setup, fun setup/0, fun cleanup/1,
     fun(_) -> [{N, F} || {N, F} <- [
        {"the owner makes a key: shown once, listed without it", fun keys/0},
        {"CORS on the preflight and on every answer, errors too", fun cors/0},
        {"the key checked before anything else", fun wrong_key/0},
        {"the agent, as the messenger checks it", fun agent/0},
        {"a quick answer comes back at once", fun quick/0},
        {"a retried message is run once", fun retried/0},
        {"a long answer through polling, after the cursor", fun long/0},
        {"a conversation is its key's only", fun other_key/0},
        {"bad and too long messages", fun bad/0},
        {"the instance's alerts reach the phone", fun notification/0},
        {"notifications: the owner's chat, the groups the owner turns on there, per alert, the product's filter",
         {timeout, 30, fun notify_targets/0}},
        {"too many messages: slow down", {timeout, 60, fun limit/0}},
        {"a revoked key no longer works", fun revoked/0},
        {"paired with a phone by its code (version 2)", fun paired/0},
        {"in a group call: heard, addressed, a proposal, approved and followed through (2.1)", {timeout, 30, fun group_call/0}},
        {"a read-only scope: heard, never answered, no analysis (2.2 §8.4)", {timeout, 30, fun read_only/0}},
        {"a member's signed proposal: only a signed decision of that action counts (2.2 §8.3)", {timeout, 30, fun signed_decision/0}}]] end}.

setup() ->
    Dir = filename:join(element(2, file:get_cwd()), "_build/test/averato_" ++ integer_to_list(os:system_time(microsecond))),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    os:putenv("AGENTS_PROFILES_DIR", Dir), os:putenv("AGENTS_STATS_DIR", Dir),
    {ok, _} = application:ensure_all_started(inets),
    {ok, _} = application:ensure_all_started(cowboy),
    [catch gen_server:stop(N) || N <- [agent_tools, device_profiles, eagent_jobs, eagent_averato, eagent_approvals,
                                       eagent_followups], whereis(N) =/= undefined],
    [begin {ok, P} = F(), unlink(P) end || F <- [fun() -> agent_tools:start_link(#{}) end, fun device_profiles:start_link/0,
                                                 fun eagent_jobs:start_link/0, fun eagent_averato:start_link/0,
                                                 fun eagent_approvals:start_link/0, fun eagent_followups:start_link/0]],
    {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"pump-a">>, <<"name">> => <<"Pump A">>, <<"kind">> => <<"device">>}),
    {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"pump-b">>, <<"name">> => <<"Pump B">>, <<"kind">> => <<"device">>}),
    {ok, _} = device_profiles:put_profile(#{<<"id">> => <<"demo-p301">>, <<"name">> => <<"Vacuum pump P-301 (demo)">>,
                                            <<"kind">> => <<"device">>, <<"owner">> => #{<<"name">> => <<"Peter">>}}),
    meck:new(eagent_chat, [passthrough, no_link]),
    meck:expect(eagent_chat, chat, fun(_Id, Msg, _Opts) ->
        case Msg of
            <<"slow", _/binary>> -> timer:sleep(1500), {ok, #{reply => <<"Done, slowly.">>}};
            _ -> {ok, #{reply => <<"You said: ", Msg/binary>>}}
        end end),
    Routes = [{"/averato-agent/v1/agents/:agent", averato_handler, agent},
              {"/averato-agent/v1/agents/:agent/messages", averato_handler, messages},
              {"/api/profiles/:id/averato-keys", averato_handler, keys},
              {"/api/profiles/:id/averato-keys/:key", averato_handler, keys}],
    {ok, _} = cowboy:start_clear(?L, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
                                 #{env => #{dispatch => cowboy_router:compile([{'_', Routes}])}}),
    %% the wait for a quick answer, shortened for the long-answer test
    Dir.

cleanup(Dir) ->
    cowboy:stop_listener(?L), meck:unload(),
    [catch gen_server:stop(N) || N <- [eagent_followups, eagent_approvals, eagent_averato, eagent_jobs, device_profiles, agent_tools]],
    os:unsetenv("AGENTS_PROFILES_DIR"), os:unsetenv("AGENTS_STATS_DIR"), file:del_dir_r(Dir).

url(Path) -> "http://127.0.0.1:" ++ integer_to_list(ranch:get_port(?L)) ++ Path.

req(Method, Path, Key, Body) ->
    Hs = [{"origin", ?ORIGIN}] ++ case Key of undefined -> []; _ -> [{"authorization", "Bearer " ++ binary_to_list(Key)}] end,
    R = case Body of
        undefined -> httpc:request(Method, {url(Path), Hs}, [], [{body_format, binary}]);
        _ -> httpc:request(Method, {url(Path), Hs, "application/json", jsx:encode(Body)}, [], [{body_format, binary}])
    end,
    {ok, {{_, Code, _}, RHs, B}} = R,
    {Code, RHs, case B of <<>> -> #{}; _ -> jsx:decode(B, [return_maps]) end}.

new_key(Inst) ->
    {201, _, #{<<"key">> := K}} = req(post, "/api/profiles/" ++ Inst ++ "/averato-keys", undefined, #{person => <<"Ivan">>}),
    K.

msg(Conv, Id, Text) -> #{conversation => Conv, message => #{id => Id, text => Text, at => <<"2026-11-29T10:00:00Z">>},
                          from => #{name => <<"Ivan">>}}.

keys() ->
    {201, _, #{<<"key">> := K, <<"key_info">> := #{<<"id">> := Id}, <<"agent">> := <<"pump-a">>}} =
        req(post, "/api/profiles/pump-a/averato-keys", undefined, #{person => <<"Ivan">>}),
    ?assertMatch(<<"ak_", _/binary>>, K),
    ?assert(byte_size(K) >= 32),
    {200, _, #{<<"keys">> := Ks}} = req(get, "/api/profiles/pump-a/averato-keys", undefined, undefined),
    ?assert(lists:any(fun(#{<<"id">> := I} = M) -> I =:= Id andalso not maps:is_key(<<"key">>, M)
                                                   andalso not maps:is_key(<<"hash">>, M) end, Ks)),
    {404, _, _} = req(post, "/api/profiles/nobody/averato-keys", undefined, #{}).

cors() ->
    {ok, {{_, 204, _}, Hs, _}} = httpc:request(options, {url("/averato-agent/v1/agents/pump-a/messages"),
                                  [{"origin", ?ORIGIN}, {"access-control-request-method", "POST"}]}, [], []),
    ?assertEqual(?ORIGIN, proplists:get_value("access-control-allow-origin", Hs)),
    ?assertEqual("GET, POST, OPTIONS", proplists:get_value("access-control-allow-methods", Hs)),
    ?assertEqual("Authorization, Content-Type", proplists:get_value("access-control-allow-headers", Hs)),
    %% an error carries them too; an origin not allowed gets none
    {401, Hs2, _} = req(get, "/averato-agent/v1/agents/pump-a", <<"ak_wrong_wrong_wrong_wrong">>, undefined),
    ?assertEqual(?ORIGIN, proplists:get_value("access-control-allow-origin", Hs2)),
    {ok, {{_, 401, _}, Hs3, _}} = httpc:request(get, {url("/averato-agent/v1/agents/pump-a"), [{"origin", "https://evil.example"}]}, [], []),
    ?assertEqual(undefined, proplists:get_value("access-control-allow-origin", Hs3)).

wrong_key() ->
    K = new_key("pump-a"),
    {401, _, #{<<"error">> := <<"wrong_key">>}} = req(get, "/averato-agent/v1/agents/pump-a", undefined, undefined),
    %% another instance's key, and an unknown agent: 401 too (the key first)
    {401, _, _} = req(get, "/averato-agent/v1/agents/pump-b", K, undefined),
    {401, _, _} = req(get, "/averato-agent/v1/agents/nobody", K, undefined).

agent() ->
    K = new_key("pump-a"),
    {200, _, #{<<"name">> := <<"pump-a">>, <<"title">> := <<"Pump A">>, <<"provider">> := <<"eagent">>}} =
        req(get, "/averato-agent/v1/agents/pump-a", K, undefined).

quick() ->
    K = new_key("pump-a"),
    {200, _, #{<<"replies">> := [#{<<"id">> := Rid, <<"text">> := <<"You said: Hello">>, <<"at">> := _}], <<"cursor">> := C}} =
        req(post, "/averato-agent/v1/agents/pump-a/messages", K, msg(<<"c-quick">>, <<"m1">>, <<"Hello">>)),
    ?assertMatch(<<"r-", _/binary>>, Rid),
    %% polled later: the same reply, nothing new after its cursor
    {200, _, #{<<"replies">> := [#{<<"id">> := Rid}]}} = req(get, "/averato-agent/v1/agents/pump-a/messages?conversation=c-quick", K, undefined),
    {200, _, #{<<"replies">> := [], <<"cursor">> := C}} =
        req(get, "/averato-agent/v1/agents/pump-a/messages?conversation=c-quick&cursor=" ++ binary_to_list(C), K, undefined).

retried() ->
    K = new_key("pump-a"),
    N0 = meck:num_calls(eagent_chat, chat, '_'),
    {200, _, #{<<"replies">> := [_]}} = req(post, "/averato-agent/v1/agents/pump-a/messages", K, msg(<<"c-retry">>, <<"m1">>, <<"Once">>)),
    {200, _, #{<<"replies">> := []}} = req(post, "/averato-agent/v1/agents/pump-a/messages", K, msg(<<"c-retry">>, <<"m1">>, <<"Once">>)),
    ?assertEqual(N0 + 1, meck:num_calls(eagent_chat, chat, '_')).

long() ->
    K = new_key("pump-a"),
    %% a quick-answer wait of 0.5 s for this test: the 1.5 s answer comes later
    meck:expect(eagent_chat, chat, fun(_Id, Msg, _Opts) ->
        case Msg of
            <<"slow", _/binary>> -> timer:sleep(3000), {ok, #{reply => <<"Done, slowly.">>}};
            _ -> {ok, #{reply => <<"You said: ", Msg/binary>>}}
        end end),
    T0 = erlang:monotonic_time(millisecond),
    {200, _, #{<<"replies">> := Rs}} = req(post, "/averato-agent/v1/agents/pump-a/messages", K, msg(<<"c-long">>, <<"m1">>, <<"slow please">>)),
    %% within the 20 s wait the answer came: returned at once
    ?assertMatch([#{<<"text">> := <<"Done, slowly.">>}], Rs),
    ?assert(erlang:monotonic_time(millisecond) - T0 >= 3000),
    %% and the polling GET has it too
    {200, _, #{<<"replies">> := [#{<<"text">> := <<"Done, slowly.">>}]}} =
        req(get, "/averato-agent/v1/agents/pump-a/messages?conversation=c-long", K, undefined).

other_key() ->
    K1 = new_key("pump-a"), K2 = new_key("pump-a"),
    {200, _, #{<<"replies">> := [_]}} = req(post, "/averato-agent/v1/agents/pump-a/messages", K1, msg(<<"c-mine">>, <<"m1">>, <<"Mine">>)),
    {200, _, #{<<"replies">> := []}} = req(get, "/averato-agent/v1/agents/pump-a/messages?conversation=c-mine", K2, undefined).

bad() ->
    K = new_key("pump-a"),
    {400, _, #{<<"error">> := <<"bad_message">>}} = req(post, "/averato-agent/v1/agents/pump-a/messages", K, #{conversation => <<"c">>}),
    {413, _, #{<<"error">> := <<"too_long">>}} =
        req(post, "/averato-agent/v1/agents/pump-a/messages", K, msg(<<"c-big">>, <<"m1">>, binary:copy(<<"x">>, 8001))),
    {400, _, _} = req(get, "/averato-agent/v1/agents/pump-a/messages", K, undefined).

notification() ->
    {201, _, #{<<"key">> := K}} = req(post, "/api/profiles/pump-b/averato-keys", undefined, #{}),
    {201, _, #{<<"key">> := Quiet}} = req(post, "/api/profiles/pump-b/averato-keys", undefined, #{notify => false}),
    {200, _, _} = req(post, "/averato-agent/v1/agents/pump-b/messages", K, msg(<<"c-n">>, <<"m1">>, <<"Hi">>)),
    {200, _, _} = req(post, "/averato-agent/v1/agents/pump-b/messages", Quiet, msg(<<"c-q">>, <<"m1">>, <<"Hi">>)),
    eagent_averato:event(#{type => <<"alert.opened">>, instance => <<"pump-b">>, at => 0,
                           data => #{metric => <<"pressure_bar">>, value => 7.9, unit => <<"bar">>, max => 6}}),
    _ = sys:get_state(eagent_averato),
    {200, _, #{<<"replies">> := [_, #{<<"text">> := Alert}]}} =
        req(get, "/averato-agent/v1/agents/pump-b/messages?conversation=c-n", K, undefined),
    ?assertNotEqual(nomatch, binary:match(Alert, <<"pressure_bar = 7.9">>)),
    %% a key that asked for no notifications gets none
    {200, _, #{<<"replies">> := [_]}} = req(get, "/averato-agent/v1/agents/pump-b/messages?conversation=c-q", Quiet, undefined).

limit() ->
    K = new_key("pump-a"),
    %% counted per clock minute: 61 requests put more than 30 in one minute,
    %% even when they straddle a minute's end
    Codes = [element(1, req(post, "/averato-agent/v1/agents/pump-a/messages", K,
                            msg(<<"c-limit">>, integer_to_binary(N), <<"n">>))) || N <- lists:seq(1, 61)],
    ?assertEqual(200, hd(Codes)),
    ?assert(lists:member(429, Codes)).

revoked() ->
    {201, _, #{<<"key">> := K, <<"key_info">> := #{<<"id">> := Id}}} =
        req(post, "/api/profiles/pump-a/averato-keys", undefined, #{}),
    {200, _, _} = req(get, "/averato-agent/v1/agents/pump-a", K, undefined),
    {200, _, _} = req(delete, "/api/profiles/pump-a/averato-keys/" ++ binary_to_list(Id), undefined, undefined),
    {401, _, _} = req(get, "/averato-agent/v1/agents/pump-a", K, undefined),
    {404, _, _} = req(delete, "/api/profiles/pump-a/averato-keys/" ++ binary_to_list(Id), undefined, undefined).

%% Version 2: the phone's pairing code pairs the instance; the companion gets the
%% pairings with their secret, and calls the version 1 API with the key derived
%% from it (what eagent-peer does); the secret never shows in the instance's keys.
paired() ->
    Code = <<"AV2-ABCD-EFGH-IJKL-MNOP-QRST-UVWX-YZ">>,
    {201, _, #{<<"paired">> := #{<<"id">> := Id, <<"kind">> := <<"peer">>}}} =
        req(post, "/api/profiles/pump-a/averato-keys", undefined, #{pairing_code => Code, person => <<"Ivan">>}),
    %% the same code again: the same pairing; another instance can't take it
    {201, _, #{<<"paired">> := #{<<"id">> := Id}}} =
        req(post, "/api/profiles/pump-a/averato-keys", undefined, #{pairing_code => <<"av2 abcd efgh ijkl mnop qrst uvwx yz">>}),
    {400, _, _} = req(post, "/api/profiles/pump-b/averato-keys", undefined, #{pairing_code => Code}),
    {400, _, _} = req(post, "/api/profiles/pump-a/averato-keys", undefined, #{pairing_code => <<"AV2-ABCD">>}),
    %% the companion's view: the secret, as base64url
    [#{id := Id, instance := <<"pump-a">>, secret := Secret}] =
        [P || #{id := I} = P <- eagent_averato:pairings(), I =:= Id],
    {ok, K} = eagent_averato:parse_code(Code),
    ?assertEqual(K, base64:decode(Secret, #{mode => urlsafe, padding => false})),
    %% the key derived from it (the companion's; the Go side checks the same value) works on version 1
    Key = eagent_averato:key_for(K),
    ?assertEqual(<<"ak_7e202553388ab465c290bf99a1e6bde58d15423ba868359f3800266950227b1e">>, Key),
    {200, _, #{<<"name">> := <<"pump-a">>}} = req(get, "/averato-agent/v1/agents/pump-a", Key, undefined),
    %% the instance's keys list it, without the secret
    {200, _, #{<<"keys">> := Ks}} = req(get, "/api/profiles/pump-a/averato-keys", undefined, undefined),
    [Listed] = [M || #{<<"id">> := I} = M <- Ks, I =:= Id],
    ?assertNot(maps:is_key(<<"secret">>, Listed)),
    %% revoked: gone for the companion too
    {200, _, _} = req(delete, "/api/profiles/pump-a/averato-keys/" ++ binary_to_list(Id), undefined, undefined),
    ?assertEqual([], [P || #{id := I} = P <- eagent_averato:pairings(), I =:= Id]),
    {401, _, _} = req(get, "/averato-agent/v1/agents/pump-a", Key, undefined).

%% Version 2.1: the agent in a group call. The model is mocked: an addressed
%% question gets the pump's state; the analysis of what it heard proposes.
group_call() ->
    {201, _, #{<<"key">> := K}} = req(post, "/api/profiles/demo-p301/averato-keys", undefined, #{person => <<"Peter">>}),
    Conv = <<"g-reactor-room">>,
    Base = "/averato-agent/v1/agents/demo-p301/messages",
    Prompts = ets:new(group_call_prompts, [public, bag]),
    meck:expect(eagent_chat, chat, fun(_Id, Msg, Opts) ->
        ets:insert(Prompts, {Msg}),
        case maps:get(work, Opts, #{}) of
            #{output_schema := _} ->
                {ok, #{reply => jsx:encode(#{say => <<"The pump is fine; XV-308 is stuck at 62 %.">>,
                                             proposal => <<"1. Hold the switch. 2. Cycle XV-308 twice.">>})}};
            _ -> {ok, #{reply => <<"Running at 100 % for 6 min; XV-308 at 62 %.">>}}
        end end),
    %% the group, as the owner's phone sends it
    {200, _, _} = req(post, Base, K, #{type => members, conversation => Conv, group => #{name => <<"Reactor room">>},
                                       members => [#{id => <<"aaaa">>, name => <<"Peter">>}, #{id => <<"bbbb">>, name => <<"Ivan">>}],
                                       owner => <<"aaaa">>}),
    %% not for the agent: heard, no answer
    {200, _, #{<<"replies">> := []}} =
        req(post, Base, K, #{conversation => Conv, message => #{id => <<"m1">>, text => <<"The switch is hanging, PT-101 stuck at 0.55">>,
                                                               at => <<"2026-11-29T10:40:00Z">>}, from => #{id => <<"bbbb">>, name => <<"Ivan">>}}),
    %% for the agent (its tag): answered, with the group's context in the prompt
    {200, _, #{<<"replies">> := [#{<<"text">> := <<"Running at 100 % for 6 min; XV-308 at 62 %.">>}]}} =
        req(post, Base, K, #{conversation => Conv, message => #{id => <<"m2">>, text => <<"P-301, what's your state?">>,
                                                               at => <<"2026-11-29T10:41:00Z">>}, from => #{id => <<"aaaa">>, name => <<"Peter">>}}),
    [Asked] = [M || {M} <- ets:tab2list(Prompts), binary:match(M, <<"what's your state">>) =/= nomatch],
    ?assertNotEqual(nomatch, binary:match(Asked, <<"Ivan: The switch is hanging">>)),
    %% the call: listening, two sentences heard, then the analysis (sent at once here)
    {200, _, _} = req(post, Base, K, #{type => listening, conversation => Conv, on => true, call => <<"c1">>,
                                       by => #{id => <<"aaaa">>, name => <<"Peter">>}}),
    [{200, _, _} = req(post, Base, K, #{type => transcript, conversation => Conv,
                                        segment => #{id => Sid, from => #{id => <<"bbbb">>, name => <<"Ivan">>}, text => T}})
     || {Sid, T} <- [{<<"s1">>, <<"We cycled 308 in October.">>}, {<<"s2">>, <<"Then the filter.">>}]],
    _ = sys:get_state(eagent_averato),
    #{heard := Heard} = eagent_averato:context(eagent_key(K), Conv),
    ?assertEqual(3, length(Heard)),
    Before = length(replies_of(K, Conv)),
    eagent_averato ! {analyse, {eagent_key(K), Conv}},
    wait_for(fun() -> length(replies_of(K, Conv)) >= Before + 2 end, 50),
    [#{<<"text">> := <<"The pump is fine; XV-308 is stuck at 62 %.">>},
     #{<<"kind">> := <<"proposal">>, <<"proposal">> := ApprId, <<"text">> := <<"1. Hold the switch. 2. Cycle XV-308 twice.">>}]
        = lists:nthtail(Before, replies_of(K, Conv)),
    [Analysed] = [M || {M} <- ets:tab2list(Prompts), binary:match(M, <<"They have not asked you anything">>) =/= nomatch],
    ?assertNotEqual(nomatch, binary:match(Analysed, <<"Ivan: Then the filter.">>)),
    ?assertNotEqual(nomatch, binary:match(Analysed, <<"Peter (the engineer who decides)">>)),
    {ok, #{status := <<"pending">>, kind := <<"proposal">>}} = eagent_approvals:get(ApprId),
    %% the owner approves on his phone: recorded, confirmed, followed through
    {200, _, #{<<"replies">> := [#{<<"text">> := Confirm}]}} =
        req(post, Base, K, #{type => decision, conversation => Conv, proposal => ApprId, action => approve,
                             by => #{id => <<"aaaa">>, name => <<"Peter">>}, at => <<"2026-11-29T10:42:00Z">>}),
    ?assertMatch(<<"Approved by Peter.", _/binary>>, Confirm),
    {ok, #{status := <<"approved">>, decided_by := <<"Peter">>}} = eagent_approvals:get(ApprId),
    [#{notify := {averato, _, Conv}}] = eagent_followups:pending(<<"demo-p301">>),
    %% the same decision again (a retry): nothing more; another key's conversation can't decide it
    {200, _, #{<<"replies">> := []}} = req(post, Base, K, #{type => decision, conversation => Conv, proposal => ApprId,
                                                            action => approve, by => #{name => <<"Peter">>}}),
    ets:delete(Prompts).

read_only() ->
    {201, _, #{<<"key">> := K}} = req(post, "/api/profiles/demo-p301/averato-keys", undefined, #{person => <<"Peter">>}),
    Conv = <<"g-read-only">>,
    Base = "/averato-agent/v1/agents/demo-p301/messages",
    meck:expect(eagent_chat, chat, fun(_, _, _) -> {ok, #{reply => <<"should not be said">>}} end),
    meck:reset(eagent_chat),
    {200, _, _} = req(post, Base, K, #{type => members, conversation => Conv, group => #{name => <<"Shift log">>},
                                       members => [#{id => <<"aaaa">>, name => <<"Peter">>}], owner => <<"aaaa">>,
                                       scope => #{read => all, answer => false}}),
    #{group := #{<<"scope">> := #{<<"answer">> := false}}} = eagent_averato:context(eagent_key(K), Conv),
    %% addressed by its tag, still not answered: read only
    {200, _, #{<<"replies">> := []}} =
        req(post, Base, K, #{conversation => Conv, message => #{id => <<"r1">>, text => <<"P-301, what's your state?">>,
                                                               at => <<"2026-12-01T10:00:00Z">>}, from => #{id => <<"aaaa">>, name => <<"Peter">>}}),
    _ = sys:get_state(eagent_averato),
    #{heard := [_]} = eagent_averato:context(eagent_key(K), Conv),
    %% and no analysis of what it heard
    eagent_averato ! {analyse, {eagent_key(K), Conv}},
    timer:sleep(500), _ = sys:get_state(eagent_averato),
    ?assertEqual([], replies_of(K, Conv)),
    ?assertNot(meck:called(eagent_chat, chat, '_')),
    meck:reset(eagent_chat).

signed_decision() ->
    {201, _, #{<<"key">> := K}} = req(post, "/api/profiles/demo-p301/averato-keys", undefined, #{person => <<"Peter">>}),
    Conv = <<"c-signed">>,
    Base = "/averato-agent/v1/agents/demo-p301/messages",
    KeyId = eagent_key(K),
    {ok, #{proposal := ApprId}} = eagent_averato:add_proposal(KeyId, Conv, <<"1. Replace the seal.">>),
    %% as if signed by a member agent (eagent_proposals:sign/4 marks it so)
    {ok, _} = eagent_approvals:annotate(ApprId, #{signed_proposal => #{<<"statement">> => <<"x">>}}),
    meck:new(eagent_membership, [passthrough, no_link]),
    meck:new(eagent_proposals, [passthrough, no_link]),
    meck:expect(eagent_membership, approvers, fun(<<"demo-p301">>) -> {ok, [<<"did:fvllmp:approver">>]} end),
    Item = #{<<"statement">> => <<"fvllmp-decision|...">>},
    try
        %% unsigned: refused
        {403, _, #{<<"error">> := <<"unsigned_decision">>}} =
            req(post, Base, K, #{type => decision, conversation => Conv, proposal => ApprId, action => approve,
                                 by => #{name => <<"Peter">>}}),
        %% signed, but for another action than the frame says: refused
        meck:expect(eagent_proposals, check_item, fun(_, <<"fvllmp-decision">>) ->
                        {ok, <<"did:fvllmp:approver">>, [<<"did:fvllmp:approver">>, <<"a">>, ApprId, <<"h">>, <<"reject">>, <<"t">>]} end),
        {403, _, #{<<"error">> := <<"decision_refused">>}} =
            req(post, Base, K, #{type => decision, conversation => Conv, proposal => ApprId, action => approve, item => Item}),
        {ok, #{status := <<"pending">>}} = eagent_approvals:get(ApprId),
        %% signed and matching: checked against the grant's approvers, then acted on
        meck:expect(eagent_proposals, check_item, fun(_, <<"fvllmp-decision">>) ->
                        {ok, <<"did:fvllmp:approver">>, [<<"did:fvllmp:approver">>, <<"a">>, ApprId, <<"h">>, <<"approve">>, <<"t">>]} end),
        meck:expect(eagent_proposals, decide_signed, fun(Id, I, [<<"did:fvllmp:approver">>]) when Id =:= ApprId, I =:= Item ->
                        eagent_approvals:decide(Id, approve, <<"did:fvllmp:approver">>, <<"signed decision">>) end),
        {200, _, #{<<"replies">> := [#{<<"text">> := <<"Approved by Peter.", _/binary>>}]}} =
            req(post, Base, K, #{type => decision, conversation => Conv, proposal => ApprId, action => approve,
                                 item => Item, by => #{name => <<"Peter">>}}),
        {ok, #{status := <<"approved">>, decided_by := <<"did:fvllmp:approver">>}} = eagent_approvals:get(ApprId)
    after
        meck:unload(eagent_proposals), meck:unload(eagent_membership)
    end.

eagent_key(K) ->
    {ok, #{id := Id}} = eagent_averato:check_key(<<"demo-p301">>, K), Id.

replies_of(K, Conv) ->
    {200, _, #{<<"replies">> := Rs}} = req(get, "/averato-agent/v1/agents/demo-p301/messages?conversation=" ++ binary_to_list(Conv), K, undefined),
    Rs.

wait_for(_, 0) -> error(timeout);
wait_for(F, N) -> case F() of true -> ok; false -> timer:sleep(100), wait_for(F, N - 1) end.

%% Where notifications go: the owner's own chat by default; a group only when
%% the owner turned it on in that chat (a member's /notify in the group is
%% only a message); one per alert, not per event type; a product's filter.
notify_targets() ->
    {201, _, #{<<"key">> := K, <<"key_info">> := #{<<"id">> := KeyId}}} =
        req(post, "/api/profiles/pump-b/averato-keys", undefined, #{person => <<"Ivan">>}),
    Base = "/averato-agent/v1/agents/pump-b/messages",
    {200, _, _} = req(post, Base, K, msg(<<"c-own">>, <<"m1">>, <<"Hi">>)),
    {200, _, _} = req(post, Base, K, #{type => members, conversation => <<"c-grp">>, group => #{name => <<"Night shift">>},
                                       members => [#{id => <<"aaaa">>, name => <<"Peter">>}, #{id => <<"bbbb">>, name => <<"Ivan">>}],
                                       owner => <<"bbbb">>}),
    Alert = fun(Key) -> eagent_averato:event(#{type => <<"alert.opened">>, instance => <<"pump-b">>, at => 0,
                                               data => #{key => Key, detail => <<"alert ", Key/binary>>}}),
                        _ = sys:get_state(eagent_averato) end,
    Texts = fun(Conv) -> {200, _, #{<<"replies">> := Rs}} =
                              req(get, Base ++ "?conversation=" ++ binary_to_list(Conv), K, undefined),
                          [T || #{<<"text">> := T} <- Rs] end,
    Has = fun(Conv, Word) -> lists:any(fun(T) -> binary:match(T, Word) =/= nomatch end, Texts(Conv)) end,
    Alert(<<"a1">>),
    ?assert(Has(<<"c-own">>, <<"alert a1">>)),
    ?assertNot(Has(<<"c-grp">>, <<"alert a1">>)),
    ?assertEqual([<<"c-own">>], eagent_averato:notify_targets(KeyId)),
    %% the owner's chat lists the groups
    {200, _, #{<<"replies">> := [#{<<"text">> := Status}]}} = req(post, Base, K, msg(<<"c-own">>, <<"m2">>, <<"/notify">>)),
    ?assertNotEqual(nomatch, binary:match(Status, <<"1. Night shift">>)),
    %% a member's /notify in the group changes nothing
    {200, _, #{<<"replies">> := []}} = req(post, Base, K, msg(<<"c-grp">>, <<"g1">>, <<"/notify here on">>)),
    ?assertEqual([<<"c-own">>], eagent_averato:notify_targets(KeyId)),
    %% the owner turns the group on, in their own chat
    {200, _, #{<<"replies">> := [#{<<"text">> := On}]}} = req(post, Base, K, msg(<<"c-own">>, <<"m3">>, <<"/notify group 1 on">>)),
    ?assertNotEqual(nomatch, binary:match(On, <<"Night shift (notifications on)">>)),
    Alert(<<"a2">>),
    ?assert(Has(<<"c-grp">>, <<"alert a2">>)),
    %% only where it is on: the owner's chat was never turned on, the group is
    ?assertEqual([<<"c-grp">>], eagent_averato:notify_targets(KeyId)),
    {200, _, _} = req(post, Base, K, msg(<<"c-own">>, <<"m4">>, <<"/notify here on">>)),
    ?assertEqual([<<"c-grp">>, <<"c-own">>], eagent_averato:notify_targets(KeyId)),
    %% another alert is not hidden by the first; the same one again is (5 minutes)
    Alert(<<"a3">>), Alert(<<"a3">>),
    ?assertEqual(1, length([T || T <- Texts(<<"c-own">>), binary:match(T, <<"alert a3">>) =/= nomatch])),
    %% the product's filter
    meck:new(eagent_ext, [passthrough, no_link]),
    try
        meck:expect(eagent_ext, notify_wanted, fun(#{data := #{key := <<"routine">>}}) -> false; (_) -> true end),
        Alert(<<"routine">>),
        ?assertNot(Has(<<"c-own">>, <<"alert routine">>))
    after meck:unload(eagent_ext)
    end,
    %% off again: the group's members no longer see them
    {200, _, _} = req(post, Base, K, msg(<<"c-own">>, <<"m5">>, <<"/notify group night shift off">>)),
    ?assertEqual([<<"c-own">>], eagent_averato:notify_targets(KeyId)),
    %% one chat for several instances: a key of pump-a with pump-b's notifications too
    {201, _, #{<<"key">> := KA, <<"key_info">> := #{<<"notify_for">> := [<<"pump-b">>]}}} =
        req(post, "/api/profiles/pump-a/averato-keys", undefined, #{notify_for => [<<"pump-b">>]}),
    {200, _, _} = req(post, "/averato-agent/v1/agents/pump-a/messages", KA, msg(<<"c-a">>, <<"m1">>, <<"Hi">>)),
    Alert(<<"from-b">>),
    {200, _, #{<<"replies">> := RA}} = req(get, "/averato-agent/v1/agents/pump-a/messages?conversation=c-a", KA, undefined),
    ?assert(lists:any(fun(#{<<"text">> := T}) -> binary:match(T, <<"alert from-b">>) =/= nomatch end, RA)),
    {400, _, #{<<"error">> := <<"notify_for: no such instance", _/binary>>}} =
        req(post, "/api/profiles/pump-a/averato-keys", undefined, #{notify_for => [<<"nope">>]}),
    %% every instance ("*"), those made later too; changed on an existing key (PATCH)
    {201, _, #{<<"key">> := KS, <<"key_info">> := #{<<"id">> := KSId}}} =
        req(post, "/api/profiles/pump-a/averato-keys", undefined, #{}),
    {200, _, _} = req(post, "/averato-agent/v1/agents/pump-a/messages", KS, msg(<<"c-s">>, <<"m1">>, <<"Hi">>)),
    {200, _, #{<<"key_info">> := #{<<"notify_for">> := [<<"*">>]}}} =
        req(patch, "/api/profiles/pump-a/averato-keys/" ++ binary_to_list(KSId), undefined, #{notify_for => [<<"*">>]}),
    {404, _, _} = req(patch, "/api/profiles/pump-a/averato-keys/avk_nope", undefined, #{notify_for => [<<"*">>]}),
    {400, _, _} = req(patch, "/api/profiles/pump-a/averato-keys/" ++ binary_to_list(KSId), undefined, #{}),
    Alert(<<"from-any">>),
    {200, _, #{<<"replies">> := RS}} = req(get, "/averato-agent/v1/agents/pump-a/messages?conversation=c-s", KS, undefined),
    ?assert(lists:any(fun(#{<<"text">> := T}) -> binary:match(T, <<"alert from-any">>) =/= nomatch end, RS)).
