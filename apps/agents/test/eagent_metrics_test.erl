%%% eagent_metrics_test.erl — counters and histograms in the Prometheus text
%%% format; updates without the table are dropped.
-module(eagent_metrics_test).
-include_lib("eunit/include/eunit.hrl").

no_table_test() ->
    undefined = whereis(eagent_metrics),
    ok = eagent_metrics:inc(eagent_runs_total, [{path, fast}]),
    ok = eagent_metrics:observe(eagent_run_duration_seconds, [], 0.2),
    Text = iolist_to_binary(eagent_metrics:render()),
    ?assertNotEqual(nomatch, binary:match(Text, <<"# TYPE eagent_uptime_seconds gauge">>)).

metrics_test_() ->
    {setup,
     fun() -> {ok, P} = eagent_metrics:start_link(), unlink(P), P end,
     fun(P) -> gen_server:stop(P) end,
     [fun counters_and_histograms/0]}.

counters_and_histograms() ->
    eagent_metrics:inc(eagent_runs_total, [{instance, <<"tu-x">>}, {path, fast}]),
    eagent_metrics:inc(eagent_runs_total, [{path, fast}, {instance, <<"tu-x">>}]),   %% label order does not matter
    eagent_metrics:inc(eagent_runs_total, [{instance, <<"a\"b">>}, {path, deep}]),
    eagent_metrics:observe(eagent_run_duration_seconds, [{path, deep}], 0.3),
    eagent_metrics:observe(eagent_run_duration_seconds, [{path, deep}], 42),
    eagent_metrics:observe(eagent_run_duration_seconds, [{path, deep}], -1),          %% ignored
    eagent_metrics:http(#{req => #{method => <<"GET">>}, resp_status => 404,
                          req_start => 0, resp_end => erlang:convert_time_unit(5, millisecond, native)}),
    T = iolist_to_binary(eagent_metrics:render()),
    Has = fun(S) -> ?assertNotEqual({S, nomatch}, {S, binary:match(T, S)}) end,
    Has(<<"# TYPE eagent_runs_total counter\n">>),
    Has(<<"eagent_runs_total{instance=\"tu-x\",path=\"fast\"} 2\n">>),
    Has(<<"eagent_runs_total{instance=\"a\\\"b\",path=\"deep\"} 1\n">>),
    Has(<<"# TYPE eagent_run_duration_seconds histogram\n">>),
    Has(<<"eagent_run_duration_seconds_bucket{path=\"deep\",le=\"0.25\"} 0\n">>),
    Has(<<"eagent_run_duration_seconds_bucket{path=\"deep\",le=\"0.5\"} 1\n">>),
    Has(<<"eagent_run_duration_seconds_bucket{path=\"deep\",le=\"60\"} 2\n">>),
    Has(<<"eagent_run_duration_seconds_bucket{path=\"deep\",le=\"+Inf\"} 2\n">>),
    Has(<<"eagent_run_duration_seconds_count{path=\"deep\"} 2\n">>),
    Has(<<"eagent_run_duration_seconds_sum{path=\"deep\"} 42.3\n">>),
    Has(<<"eagent_http_requests_total{method=\"GET\",status=\"4xx\"} 1\n">>),
    %% every sample line is "name{labels} value" or "name value"
    [?assertMatch({match, _}, re:run(L, "^[a-z_]+(\\{[^}]*\\})? [0-9.e+-]+$"))
     || L <- binary:split(T, <<"\n">>, [global, trim_all]), binary:first(L) =/= $#].
