%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% antodon_notify.erl — which events are worth telling the owner, by mail and
%% in the Averato Messenger (eAgent's notify_filters, antodon_ext). Antodon
%% blocks attackers by itself, about 150 a day on one exposed server: a
%% message for each would bury the ones that need the owner. So:
%%
%%   always   what waits for the owner (approval.requested: a block the policy
%%            leaves to them); automation paused (respond:); a changed system
%%            file (integrity:); lateral movement between assets (fleet:); a
%%            coordinated attack (campaign:); a component's health (eAgent's
%%            own alerts: metrics, golden signals)
%%   when     the firewall audit (netaudit:), the configuration's drift from
%%            its baseline (posture:) and permissions against their policy
%%            (permissions:) at severity 3 or more; a detection
%%            (finding:) only when its rule is critical (an IOC, a compromise),
%%            not each brute force or scan, which is blocked by itself and
%%            counted on the console
%%
%% Anything Antodon does not know: yes (a lost alert is worse than an extra one).
-module(antodon_notify).

-export([wanted/1]).

-spec wanted(map()) -> boolean().
wanted(#{type := <<"approval.requested">>}) -> true;
wanted(#{type := <<"alert.opened">>, data := #{key := Key} = A}) -> alert(Key, A);
wanted(_) -> true.

alert(<<"netaudit:", _/binary>>, A) -> maps:get(severity_id, A, 3) >= 3;
alert(<<"posture:", _/binary>>, A) -> maps:get(severity_id, A, 3) >= 3;
alert(<<"permissions:", _/binary>>, A) -> maps:get(severity_id, A, 3) >= 3;
alert(<<"finding:", _/binary>>, A) -> level(A) =:= <<"critical">>;
alert(_, _) -> true.

level(#{data := #{detection := #{level := L}}}) -> L;
level(_) -> null.
