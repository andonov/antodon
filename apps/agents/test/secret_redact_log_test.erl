%%% secret_redact_log_test.erl — credentials never reach the logs.
-module(secret_redact_log_test).
-include_lib("eunit/include/eunit.hrl").

-define(TOKEN, "a1b2c3d4e5f6a7b8c9d0e1f2a3b4c5d6").

log_test_() ->
    {setup,
     fun() -> os:putenv("AGENTS_API_TOKEN", ?TOKEN), ok = secret_redact:install_log_filter() end,
     fun(_) -> logger:remove_primary_filter(eagent_secrets), os:unsetenv("AGENTS_API_TOKEN") end,
     [fun crash_report_headers/0, fun format_args/0, fun leaves_the_rest/0, fun installed_in_logger/0]}.

%% What cowboy logs when a handler crashes: the whole request.
crash_report_headers() ->
    Req = #{path => <<"/api/examples">>,
            headers => #{<<"authorization">> => <<"Bearer ", ?TOKEN>>,
                         <<"cookie">> => <<"fvllmp_gate=0123456789abcdef0123">>,
                         <<"host">> => <<"10.0.0.6:8080">>}},
    Ev = #{level => error, meta => #{},
           msg => {report, #{label => {error_logger, error_msg},
                             args => [listener, self(), 1, undef, [{examples_handler, init, [Req, []]}]]}}},
    #{msg := {report, R}} = secret_redact:log_filter(Ev, []),
    Text = iolist_to_binary(io_lib:format("~p", [R])),
    ?assertEqual(nomatch, binary:match(Text, <<?TOKEN>>)),
    ?assertEqual(nomatch, binary:match(Text, <<"fvllmp_gate=">>)),
    ?assertNotEqual(nomatch, binary:match(Text, <<"10.0.0.6:8080">>)).

format_args() ->
    Ev = #{level => warning, meta => #{},
           msg => {"call failed: ~p ~s", [{error, <<"token ", ?TOKEN>>}, "key=" ?TOKEN]}},
    #{msg := {_, Args}} = secret_redact:log_filter(Ev, []),
    Text = iolist_to_binary(io_lib:format("~p", [Args])),
    ?assertEqual(nomatch, binary:match(Text, <<?TOKEN>>)),
    ?assertNotEqual(nomatch, binary:match(Text, <<"[redacted]">>)).

leaves_the_rest() ->
    T = {ok, [1, 2, 3], #{<<"name">> => <<"pump">>}, "plain text", improper_list_ok()},
    ?assertEqual(T, secret_redact:scrub(T)).

installed_in_logger() ->
    #{filters := Fs} = logger:get_primary_config(),
    ?assert(lists:keymember(eagent_secrets, 1, Fs)).

improper_list_ok() -> [a | b].
