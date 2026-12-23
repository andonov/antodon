%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% ocsf_finding.erl — a finding as an OCSF 1.9.0 Detection Finding (2004).
%% A finding's history in the store is a sequence of these: Create when it
%% opens, Update when it is seen again, Close when it is resolved (spec
%% §10.2), all with the same finding_info.uid.
-module(ocsf_finding).

-export([event/2]).

%% Finding: #{uid, instance, title, description, severity_id, confidence,
%% attack => #{techniques, tactics}, evidence, detection, occurrences,
%% opened_at, last_seen}; Activity create | update | close.
-spec event(create | update | close, map()) -> map().
event(Activity, F) ->
    Act = case Activity of create -> 1; update -> 2; close -> 3 end,
    Now = erlang:system_time(millisecond),
    Opened = maps:get(opened_at, F, Now),
    Last = maps:get(last_seen, F, Now),
    Attack = maps:get(attack, F, #{}),
    Info0 = #{<<"uid">> => maps:get(uid, F), <<"title">> => maps:get(title, F),
              <<"first_seen_time">> => Opened, <<"last_seen_time">> => Last,
              <<"related_events_count">> => maps:get(occurrences, F, 1)},
    Info1 = case maps:get(description, F, <<>>) of <<>> -> Info0; D -> Info0#{<<"desc">> => D} end,
    Info = case attacks(Attack) of [] -> Info1; As -> Info1#{<<"attacks">> => As} end,
    Conf = maps:get(confidence, F, 50),
    Detection = maps:get(detection, F, #{}),
    E = (ocsf:base(detection_finding, Act, Now,
                   #{<<"component">> => maps:get(instance, F), <<"record_type">> => <<"finding">>,
                     <<"source">> => <<"detect">>, <<"detection">> => Detection}))#{
            <<"finding_info">> => Info,
            <<"severity_id">> => maps:get(severity_id, F, 1),
            <<"confidence_score">> => Conf,
            <<"confidence_id">> => if Conf >= 75 -> 3; Conf >= 40 -> 2; true -> 1 end,
            <<"count">> => maps:get(occurrences, F, 1),
            <<"start_time">> => Opened, <<"end_time">> => Last,
            <<"message">> => maps:get(title, F),
            <<"status_id">> => case Activity of close -> 4; _ -> 1 end},
    case evidences(maps:get(evidence, F, [])) of
        [] -> E;
        Ev -> E#{<<"evidences">> => Ev}
    end.

attacks(#{techniques := Ts, tactics := Tac}) ->
    Tactics = [#{<<"name">> => tactic_name(T), <<"uid">> => tactic_uid(T)} || T <- Tac],
    [maps:merge(#{<<"technique">> => #{<<"uid">> => T}},
                case Tactics of [] -> #{}; _ -> #{<<"tactics">> => Tactics} end) || T <- Ts];
attacks(_) -> [].

%% Evidence summaries (detect_findings) as OCSF evidences.
evidences(Evs) ->
    [lists:foldl(fun({K, Obj}, Acc) -> Acc#{K => Obj} end,
                 #{<<"data">> => maps:with([<<"message">>, <<"time">>, <<"class_uid">>], Ev)},
                 [{<<"src_endpoint">>, #{<<"ip">> => Ip}} || Ip <- [maps:get(<<"src_ip">>, Ev, undefined)], is_binary(Ip)]
                 ++ [{<<"user">>, #{<<"name">> => U}} || U <- [maps:get(<<"user">>, Ev, undefined)], is_binary(U)]
                 ++ [{<<"uid">>, Uid} || Uid <- [maps:get(<<"uid">>, Ev, undefined)], is_binary(Uid)])
     || Ev <- Evs].

tactic_name(T) ->
    iolist_to_binary(lists:join(<<" ">>, [capital(W) || W <- binary:split(T, <<"_">>, [global])])).

capital(<<C, R/binary>>) when C >= $a, C =< $z -> <<(C - 32), R/binary>>;
capital(W) -> W.

%% ATT&CK tactic ids for the tactic names Sigma tags use.
tactic_uid(<<"reconnaissance">>) -> <<"TA0043">>;
tactic_uid(<<"resource_development">>) -> <<"TA0042">>;
tactic_uid(<<"initial_access">>) -> <<"TA0001">>;
tactic_uid(<<"execution">>) -> <<"TA0002">>;
tactic_uid(<<"persistence">>) -> <<"TA0003">>;
tactic_uid(<<"privilege_escalation">>) -> <<"TA0004">>;
tactic_uid(<<"defense_evasion">>) -> <<"TA0005">>;
tactic_uid(<<"credential_access">>) -> <<"TA0006">>;
tactic_uid(<<"discovery">>) -> <<"TA0007">>;
tactic_uid(<<"lateral_movement">>) -> <<"TA0008">>;
tactic_uid(<<"collection">>) -> <<"TA0009">>;
tactic_uid(<<"command_and_control">>) -> <<"TA0011">>;
tactic_uid(<<"exfiltration">>) -> <<"TA0010">>;
tactic_uid(<<"impact">>) -> <<"TA0040">>;
tactic_uid(_) -> <<"unknown">>.
