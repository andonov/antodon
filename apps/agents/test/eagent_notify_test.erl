%%% eagent_notify_test.erl — owners get a mail when something waits for
%%% them; at most one per instance and event type in 15 minutes. A small
%%% SMTP server (gen_smtp) stands in for mailcow.
-module(eagent_notify_test).
-behaviour(gen_smtp_server_session).
-include_lib("eunit/include/eunit.hrl").

-export([init/4, handle_HELO/2, handle_EHLO/3, handle_MAIL/2, handle_MAIL_extension/2, handle_RCPT/2,
         handle_RCPT_extension/2, handle_DATA/4, handle_RSET/1, handle_VRFY/2, handle_other/3,
         handle_STARTTLS/1, handle_info/2, handle_error/3, code_change/3, terminate/2]).

message_test() ->
    {S, B} = eagent_notify:message(#{type => <<"alert.opened">>, instance => <<"tu-r2">>,
                                     data => #{metric => <<"temp_c">>, value => 712, unit => <<"°C"/utf8>>,
                                               min => 450, max => 650}}, #{dashboard => <<"https://x/eagents">>}),
    ?assertEqual(<<"[eagent] alert on tu-r2: temp_c = 712 °C (normal 450 to 650)"/utf8>>, S),
    ?assertNotEqual(nomatch, binary:match(B, <<"https://x/eagents">>)),
    {S2, _} = eagent_notify:message(#{type => <<"approval.requested">>, instance => <<"tu-r2">>,
                                      data => #{kind => <<"write">>, summary => <<"POST /valve">>, id => <<"a1">>}}, #{}),
    ?assertEqual(<<"[eagent] tu-r2 waits for you: a change on the target">>, S2).

mail_test_() ->
    {setup, fun setup/0, fun cleanup/1, [{timeout, 20, fun mails_the_owner/0}]}.

setup() ->
    ets:new(mails, [named_table, public, bag]),
    {ok, _} = application:ensure_all_started(gen_smtp),
    {ok, _} = gen_smtp_server:start(notify_test_smtp, ?MODULE, [{port, 0}, {domain, "localhost"}, {address, {127, 0, 0, 1}}]),
    Port = ranch:get_port(notify_test_smtp),
    [os:putenv(K, V) || {K, V} <- [{"EAGENT_SMTP_HOST", "127.0.0.1"}, {"EAGENT_SMTP_PORT", integer_to_list(Port)},
                                   {"EAGENT_SMTP_TLS", "never"}, {"EAGENT_SMTP_FROM", "eagent@test.local"}]],
    meck:new(device_profiles, [passthrough, non_strict, no_link]),
    meck:expect(device_profiles, get_profile, fun(<<"tu-r2">>) -> {ok, #{<<"owner">> => #{<<"name">> => <<"Anna">>,
                                                                                         <<"contact">> => <<"anna@tu.example">>}}};
                                                 (_) -> {ok, #{<<"owner">> => #{<<"name">> => <<"Bob">>}}} end),
    {ok, Pid} = eagent_notify:start_link(), unlink(Pid),
    Pid.

cleanup(Pid) ->
    gen_server:stop(Pid),
    meck:unload(device_profiles),
    gen_smtp_server:stop(notify_test_smtp),
    [os:unsetenv(K) || K <- ["EAGENT_SMTP_HOST", "EAGENT_SMTP_PORT", "EAGENT_SMTP_TLS", "EAGENT_SMTP_FROM"]],
    ets:delete(mails).

mails_the_owner() ->
    Ev = fun(I) -> #{type => <<"approval.requested">>, instance => I, at => 1,
                     data => #{kind => <<"write">>, summary => <<"POST /valve {\"open\": 40}">>, id => <<"appr_1">>}} end,
    ok = eagent_notify:event(Ev(<<"tu-r2">>)),
    ok = eagent_notify:event(Ev(<<"tu-r2">>)),                %% within the cooldown: no second mail
    ok = eagent_notify:event(Ev(<<"tu-r3">>)),                %% an owner without an e-mail address
    ok = eagent_notify:event(#{type => <<"alert.resolved">>, instance => <<"tu-r2">>, at => 1, data => #{}}),
    wait(1),
    timer:sleep(300),
    [{mail, [<<"anna@tu.example">>], Data}] = ets:lookup(mails, mail),
    ?assertNotEqual(nomatch, binary:match(Data, <<"Subject: [eagent] tu-r2 waits for you">>)),
    ?assertNotEqual(nomatch, binary:match(Data, <<"POST /valve">>)).

wait(N) -> wait(N, 100).
wait(_, 0) -> error(no_mail);
wait(N, K) -> case length(ets:lookup(mails, mail)) >= N of true -> ok; false -> timer:sleep(50), wait(N, K - 1) end.

%% -- the SMTP server's session (gen_smtp_server_session) ---------------------------

init(Host, _Count, _Peer, _Opts) -> {ok, ["220 ", Host, " test"], #{}}.
handle_HELO(_, S) -> {ok, S}.
handle_EHLO(_, Ext, S) -> {ok, Ext, S}.
handle_MAIL(_, S) -> {ok, S}.
handle_MAIL_extension(_, S) -> {ok, S}.
handle_RCPT(_, S) -> {ok, S}.
handle_RCPT_extension(_, S) -> {ok, S}.
handle_DATA(_From, To, Data, S) -> ets:insert(mails, {mail, To, Data}), {ok, "1", S}.
handle_RSET(S) -> S.
handle_VRFY(_, S) -> {error, "252 no", S}.
handle_other(Verb, _, S) -> {["500 unknown ", Verb], S}.
handle_STARTTLS(S) -> S.
handle_info(_, S) -> {noreply, S}.
handle_error(_, _, S) -> {ok, S}.
code_change(_, S, _) -> {ok, S}.
terminate(R, S) -> {ok, R, S}.
