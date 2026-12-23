%%% eagent_log_formatter_test.erl — one JSON object per line, with the
%%% request's metadata; never a crash.
-module(eagent_log_formatter_test).
-include_lib("eunit/include/eunit.hrl").

-define(T, 1792600000000000).   %% microseconds

event(Msg, Meta) -> #{level => info, msg => Msg, meta => maps:merge(#{time => ?T}, Meta)}.

decode(IoData) ->
    Bin = iolist_to_binary(IoData),
    ?assertEqual($\n, binary:last(Bin)),
    ?assertEqual(nomatch, binary:match(binary:part(Bin, 0, byte_size(Bin) - 1), <<"\n">>)),
    json:decode(Bin).

format_string_test() ->
    J = decode(eagent_log_formatter:format(
              event({"analysis of ~s failed: ~p", ["tu-x", {badarg, [1, 2]}]},
                    #{mfa => {eagent_monitor, analyse, 3}, instance => <<"tu-x">>,
                      requester => <<"techupgrade:coa">>, run_id => <<"r1">>, pid => self()}),
              #{format => json})),
    ?assertMatch(#{<<"level">> := <<"info">>, <<"msg">> := <<"analysis of tu-x failed: {badarg,[1,2]}">>,
                   <<"mfa">> := <<"eagent_monitor:analyse/3">>, <<"instance">> := <<"tu-x">>,
                   <<"requester">> := <<"techupgrade:coa">>, <<"run_id">> := <<"r1">>}, J),
    ?assertEqual(<<"2026-10-21T16:26:40.000Z">>, maps:get(<<"time">>, J)),
    ?assertNot(maps:is_key(<<"pid">>, J)).

report_on_one_line_test() ->
    J = decode(eagent_log_formatter:format(
              event({report, #{label => {supervisor, child_terminated}, reason => "a\nb"}}, #{}),
              #{format => json})),
    ?assertEqual(nomatch, binary:match(maps:get(<<"msg">>, J), <<"\n">>)).

report_cb_test() ->
    Cb = fun(#{n := N}) -> {"~b items", [N]} end,
    J = decode(eagent_log_formatter:format(event({report, #{n => 3}}, #{report_cb => Cb}), #{format => json})),
    ?assertEqual(<<"3 items">>, maps:get(<<"msg">>, J)).

unicode_and_long_test() ->
    J = decode(eagent_log_formatter:format(event({string, <<"Pumpe läuft 5,8 °C"/utf8>>}, #{}), #{format => json})),
    ?assertEqual(<<"Pumpe läuft 5,8 °C"/utf8>>, maps:get(<<"msg">>, J)),
    Long = decode(eagent_log_formatter:format(event({"~p", [lists:seq(1, 100000)]}, #{}), #{format => json})),
    ?assert(byte_size(maps:get(<<"msg">>, Long)) < 10000).

never_crashes_test() ->
    J = decode(eagent_log_formatter:format(event({"~s ~s", [only_one]}, #{instance => {weird, term}}),
                                           #{format => json})),
    ?assertMatch(#{<<"level">> := <<"info">>}, J).

text_mode_test() ->
    Out = iolist_to_binary(eagent_log_formatter:format(event({string, "plain"}, #{}), #{format => text})),
    ?assertNotEqual(nomatch, binary:match(Out, <<"plain">>)),
    ?assertEqual(nomatch, binary:match(Out, <<"{\"">>)).
