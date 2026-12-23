%%% eagent_webhooks_test.erl — events reach the hooks that want them, signed,
%%% tried again when the endpoint fails; a team's hook only gets its own
%%% instances' events. The timeline keeps them.
-module(eagent_webhooks_test).
-include_lib("eunit/include/eunit.hrl").

-export([init/2]).   %% the receiving endpoint

-define(L, eagent_webhooks_test_receiver).
-define(TEAM, #{owner => <<"techupgrade">>, prefix => <<"tu-">>}).

hooks_test_() ->
    {setup, fun setup/0, fun cleanup/1,
     [fun validation/0, {timeout, 30, fun delivered_signed_scoped/0},
      {timeout, 30, fun retried/0}, fun timeline/0]}.

setup() ->
    Dir = filename:join(element(2, file:get_cwd()), "_build/test/hooks_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    os:putenv("AGENTS_STATS_DIR", Dir),
    {ok, _} = application:ensure_all_started(cowboy),
    {ok, _} = application:ensure_all_started(inets),
    ets:new(received, [named_table, public, bag]),
    ets:new(fail_first, [named_table, public]),
    {ok, _} = cowboy:start_clear(?L, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
                                 #{env => #{dispatch => cowboy_router:compile([{'_', [{"/[...]", ?MODULE, []}]}])}}),
    Pids = [begin {ok, P} = M:start_link(), unlink(P), P end
            || M <- [eagent_client_urls, eagent_events, eagent_webhooks]],
    ok = eagent_client_urls:approve(<<"techupgrade">>, base()),
    {Dir, Pids}.

cleanup({Dir, Pids}) ->
    [gen_server:stop(P) || P <- lists:reverse(Pids)],
    cowboy:stop_listener(?L),
    ets:delete(received), ets:delete(fail_first),
    os:unsetenv("AGENTS_STATS_DIR"),
    file:del_dir_r(Dir).

base() -> list_to_binary("http://127.0.0.1:" ++ integer_to_list(ranch:get_port(?L)) ++ "/").

init(Req0, State) ->
    {ok, Body, Req1} = cowboy_req:read_body(Req0),
    Path = cowboy_req:path(Req1),
    Status = case ets:update_counter(fail_first, Path, 1, {Path, 0}) of
        1 when Path =:= <<"/flaky">> -> 500;
        _ -> ets:insert(received, {Path, cowboy_req:headers(Req1), Body}), 204
    end,
    {ok, cowboy_req:reply(Status, #{}, <<>>, Req1), State}.

validation() ->
    ?assertMatch({error, {invalid, <<"url">>, _}}, eagent_webhooks:create(?TEAM, #{<<"url">> => <<"http://10.99.0.1/x">>})),
    ?assertMatch({error, {invalid, <<"events">>, _}},
                 eagent_webhooks:create(?TEAM, #{<<"url">> => base(), <<"events">> => [<<"nope">>]})),
    ?assertMatch({error, {invalid, <<"instances">>, _}},
                 eagent_webhooks:create(?TEAM, #{<<"url">> => base(), <<"instances">> => [<<"ex-pump">>]})),
    %% external hosts never, whoever asks
    ?assertMatch({error, {invalid, <<"url">>, _}},
                 eagent_webhooks:create(#{owner => <<"operator">>, prefix => <<>>}, #{<<"url">> => <<"https://example.com/x">>})).

delivered_signed_scoped() ->
    {ok, #{id := Id, secret := Secret}} =
        eagent_webhooks:create(?TEAM, #{<<"url">> => <<(base())/binary, "hook">>, <<"events">> => [<<"alert.opened">>]}),
    eagent_events:emit(<<"alert.opened">>, <<"tu-pump">>, #{metric => <<"pressure_bar">>, value => 7.5}),
    eagent_events:emit(<<"alert.opened">>, <<"ex-pump">>, #{}),            %% another team's
    eagent_events:emit(<<"alert.resolved">>, <<"tu-pump">>, #{}),          %% not wanted
    [{_, H, Body}] = wait(<<"/hook">>, 1),
    timer:sleep(200),
    ?assertEqual(1, length(ets:lookup(received, <<"/hook">>))),
    #{<<"type">> := <<"alert.opened">>, <<"instance">> := <<"tu-pump">>, <<"data">> := #{<<"value">> := 7.5}} =
        json:decode(Body),
    Ts = binary_to_integer(maps:get(<<"x-eagent-timestamp">>, H)),
    ?assertEqual(eagent_webhooks:sign(Secret, Ts, Body), maps:get(<<"x-eagent-signature">>, H)),
    {ok, #{deliveries := [#{ok := true, status := 204} | _]}} = eagent_webhooks:get(?TEAM, Id),
    ok = eagent_webhooks:delete(?TEAM, Id).

retried() ->
    {ok, #{id := Id}} = eagent_webhooks:create(?TEAM, #{<<"url">> => <<(base())/binary, "flaky">>}),
    eagent_events:emit(<<"golden.finished">>, <<"tu-pump">>, #{passed => 1, total => 1}),
    [_] = wait(<<"/flaky">>, 1),
    timer:sleep(100),
    {ok, #{deliveries := [#{ok := true, attempt := 2}, #{ok := false, status := 500} | _]}} = eagent_webhooks:get(?TEAM, Id),
    ok = eagent_webhooks:delete(?TEAM, Id).

timeline() ->
    _ = sys:get_state(eagent_events),
    [#{type := <<"golden.finished">>}, #{type := <<"alert.resolved">>}, #{type := <<"alert.opened">>}] =
        eagent_events:timeline(<<"tu-pump">>, #{}),
    [#{type := <<"alert.opened">>}] = eagent_events:timeline(<<"tu-pump">>, #{types => [<<"alert.opened">>]}),
    ok = eagent_events:forget(<<"tu-pump">>),
    ?assertEqual([], eagent_events:timeline(<<"tu-pump">>, #{})).

wait(Path, N) -> wait(Path, N, 100).
wait(Path, _N, 0) -> error({not_received, Path});
wait(Path, N, K) ->
    case ets:lookup(received, Path) of
        L when length(L) >= N -> L;
        _ -> timer:sleep(50), wait(Path, N, K - 1)
    end.
