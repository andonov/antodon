%%% eagent_limits_test.erl — limits per team, configurable, in windows.
-module(eagent_limits_test).
-include_lib("eunit/include/eunit.hrl").

limits_test_() ->
    {setup,
     fun() ->
         os:putenv("AGENTS_CLIENT_LIMITS", "{\"default\": {\"requests_per_minute\": 3}, \"big\": {\"requests_per_minute\": 5}}"),
         persistent_term:erase({eagent_limits, config}),
         {ok, P} = eagent_limits:start_link(), unlink(P), P
     end,
     fun(P) ->
         gen_server:stop(P),
         os:unsetenv("AGENTS_CLIENT_LIMITS"),
         persistent_term:erase({eagent_limits, config})
     end,
     [fun per_team/0]}.

per_team() ->
    ?assertEqual(3, eagent_limits:limit(<<"small">>, requests)),
    ?assertEqual(5, eagent_limits:limit(<<"big">>, requests)),
    ?assertEqual(300, eagent_limits:limit(<<"small">>, model_calls)),      %% the default
    [ok = eagent_limits:take(<<"small">>, requests) || _ <- lists:seq(1, 3)],
    {limited, Retry, 3} = eagent_limits:take(<<"small">>, requests),
    ?assert(Retry >= 1 andalso Retry =< 61),
    %% another team is not affected, nor another kind
    ok = eagent_limits:take(<<"big">>, requests),
    ok = eagent_limits:take(<<"small">>, model_calls),
    #{requests := #{used := 4, limit := 3}, model_calls := #{used := 1}} = eagent_limits:usage(<<"small">>).
