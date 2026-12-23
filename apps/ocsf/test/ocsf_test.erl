%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% ocsf_test.erl — every journal fixture record maps to an OCSF 1.9.0
%% event that passes the schema check, with the class and fields expected.
-module(ocsf_test).
-include_lib("eunit/include/eunit.hrl").

-define(FIXTURES, ["ubuntu-22.04-auth.jsonl", "ubuntu-24.04-auth.jsonl", "ubuntu-newer-auth.jsonl"]).

fixtures_valid_test_() ->
    [{F ++ ": " ++ integer_to_list(N), fun() -> valid(E) end}
     || F <- ?FIXTURES, {N, E} <- lists:zip(lists:seq(1, length(entries(F))), entries(F))].

valid(Entry) ->
    R = collect_journald:record(Entry),
    {ok, E} = ocsf:from_record(R),
    ?assertEqual({maps:get(type, R), ok}, {maps:get(type, R), ocsf_validate:validate(E)}),
    ?assertEqual(maps:get(message, R), maps:get(<<"message">>, E)),
    ?assertEqual(maps:get(time, R), maps:get(<<"time">>, E)),
    #{<<"unmapped">> := #{<<"antodon">> := #{<<"component">> := C, <<"cursor">> := _}},
      <<"metadata">> := #{<<"version">> := <<"1.9.0">>, <<"uid">> := Uid}} = E,
    ?assert(lists:member(C, [<<"ssh">>, <<"accounts">>])),
    ?assertEqual(64, byte_size(Uid)).

classes_test() ->
    C = fun(Ident, Msg) ->
            {ok, E} = ocsf:from_record(rec(Ident, Msg)),
            {maps:get(<<"class_uid">>, E), maps:get(<<"activity_id">>, E), maps:get(<<"status_id">>, E, none)}
        end,
    ?assertEqual({3002, 1, 2}, C(<<"sshd">>, <<"Failed password for root from 203.0.113.9 port 4022 ssh2">>)),
    ?assertEqual({3002, 1, 1}, C(<<"sshd">>, <<"Accepted publickey for alice from 198.51.100.2 port 50000 ssh2">>)),
    ?assertEqual({4001, 4, 2}, C(<<"sshd">>, <<"Did not receive identification string from 192.0.2.7 port 1">>)),
    ?assertEqual({1007, 1, 1}, C(<<"sudo">>, <<"  bob : PWD=/home/bob ; USER=root ; COMMAND=/usr/bin/id">>)),
    ?assertEqual({3002, 7, 2}, C(<<"su">>, <<"FAILED SU (to root) bob on pts/1">>)),
    ?assertEqual({3001, 1, 1}, C(<<"useradd">>, <<"new user: name=x, UID=1005, GID=1005, home=/home/x, shell=/bin/sh">>)),
    ?assertEqual({3006, 3, 1}, C(<<"usermod">>, <<"add 'x' to group 'sudo'">>)),
    ?assertEqual({0, 99, none}, C(<<"sshd">>, <<"something nobody parses">>)).

fields_test() ->
    {ok, E} = ocsf:from_record(rec(<<"sshd">>, <<"Failed password for invalid user admin from 203.0.113.9 port 4022 ssh2">>)),
    #{<<"user">> := #{<<"name">> := <<"admin">>},
      <<"src_endpoint">> := #{<<"ip">> := <<"203.0.113.9">>, <<"port">> := 4022},
      <<"dst_endpoint">> := #{<<"hostname">> := <<"srv1">>},
      <<"status_detail">> := <<"invalid user">>, <<"auth_protocol">> := <<"password">>,
      <<"severity_id">> := 2, <<"logon_type_id">> := 10, <<"is_remote">> := true} = E,
    %% the store indexes its terms from the OCSF event
    ?assertEqual(<<"ssh">>, evstore_terms:component(E)),
    ?assert(lists:member({ip, <<"203.0.113.9">>}, evstore_terms:terms(E))),
    ?assert(lists:member({user, <<"admin">>}, evstore_terms:terms(E))),
    {ok, S} = ocsf:from_record(rec(<<"sudo">>, <<"  bob : TTY=pts/0 ; PWD=/srv ; USER=root ; COMMAND=/bin/systemctl stop ufw">>)),
    #{<<"actor">> := #{<<"user">> := #{<<"name">> := <<"bob">>}},
      <<"process">> := #{<<"user">> := #{<<"name">> := <<"root">>}, <<"cmd_line">> := <<"/bin/systemctl stop ufw">>,
                         <<"working_directory">> := <<"/srv">>},
      <<"device">> := #{<<"hostname">> := <<"srv1">>}} = S.

validator_catches_test() ->
    {ok, E} = ocsf:from_record(rec(<<"sshd">>, <<"Accepted password for a from 192.0.2.1 port 1 ssh2">>)),
    {error, Errs} = ocsf_validate:validate(maps:remove(<<"user">>, E#{<<"severity_id">> => 9, <<"bogus">> => 1})),
    ?assert(lists:member({missing, <<"user">>}, Errs)),
    ?assert(lists:member({unknown_attribute, [<<"bogus">>]}, Errs)),
    ?assert(lists:member({not_in_enum, [<<"severity_id">>], 9}, Errs)),
    {error, Errs2} = ocsf_validate:validate(E#{<<"type_uid">> => 1}),
    ?assert(lists:member({type_uid, 1, 300201}, Errs2)).

rec(Ident, Msg) ->
    collect_journald:record(#{<<"SYSLOG_IDENTIFIER">> => Ident, <<"MESSAGE">> => Msg, <<"_HOSTNAME">> => <<"srv1">>,
                              <<"__REALTIME_TIMESTAMP">> => <<"1792900000000000">>, <<"__CURSOR">> => <<"s=t;i=1">>,
                              <<"SYSLOG_PID">> => <<"42">>}).

entries(Name) ->
    {ok, Bin} = file:read_file(filename:join([code:lib_dir(collect), "test", "fixtures", Name])),
    [json:decode(L) || L <- binary:split(Bin, <<"\n">>, [global]), L =/= <<>>].
