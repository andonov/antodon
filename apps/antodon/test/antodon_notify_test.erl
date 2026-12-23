%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% antodon_notify_test.erl — what reaches the owner's phone and mail: what
%% waits for them and what changed the system's safety, not each attacker
%% Antodon blocked by itself.
-module(antodon_notify_test).
-include_lib("eunit/include/eunit.hrl").

alert(Key, Data) -> #{type => <<"alert.opened">>, instance => <<"ssh">>, data => Data#{key => Key}}.

wanted_test() ->
    W = fun antodon_notify:wanted/1,
    %% a block the policy leaves to the owner
    ?assert(W(#{type => <<"approval.requested">>, instance => <<"ssh">>, data => #{kind => <<"action">>}})),
    %% each brute force or scan: blocked by itself, on the console
    ?assertNot(W(alert(<<"finding:antodon-r0-ssh-brute-force|src_endpoint.ip=203.0.113.9">>,
                       #{severity_id => 5, data => #{detection => #{level => <<"high">>}}}))),
    %% a critical detection (an IOC, a compromise)
    ?assert(W(alert(<<"finding:antodon-ioc-c2|dst=203.0.113.66">>, #{data => #{detection => #{level => <<"critical">>}}}))),
    [?assert(W(alert(K, #{}))) || K <- [<<"respond:rate_guard">>, <<"integrity:/etc/passwd">>,
                                        <<"fleet:lateral:web1>db1:22">>, <<"campaign:dictionary:ssh:ab12">>,
                                        <<"golden:latency">>]],
    %% the firewall audit from severity 3
    ?assert(W(alert(<<"netaudit:ipv6-open">>, #{severity_id => 4}))),
    ?assertNot(W(alert(<<"netaudit:routes:defaults:IPv4">>, #{severity_id => 2}))),
    %% the configuration's drift from 3: a new sudo member, not a stricter SSH setting
    ?assert(W(alert(<<"posture:group:sudo:mallory">>, #{severity_id => 4}))),
    ?assertNot(W(alert(<<"posture:ssh:passwordauthentication">>, #{severity_id => 1}))),
    ?assert(W(alert(<<"permissions:/etc/shadow">>, #{severity_id => 5}))),
    %% what it does not know about: yes
    ?assert(W(#{type => <<"something.new">>})).

%% Registered: eAgent asks Antodon's filter (the Messenger's and the mail's notifications).
registered_test() ->
    Old = application:get_env(agents, extensions),
    try
        application:set_env(agents, extensions, [antodon_ext]),
        ok = eagent_ext:load(),
        ?assertNot(eagent_ext:notify_wanted(alert(<<"finding:x|y">>, #{data => #{detection => #{level => <<"high">>}}}))),
        ?assert(eagent_ext:notify_wanted(alert(<<"integrity:/etc/shadow">>, #{})))
    after
        case Old of {ok, V} -> application:set_env(agents, extensions, V); undefined -> application:unset_env(agents, extensions) end,
        persistent_term:erase({eagent_ext, registry})
    end.
