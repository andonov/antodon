%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% detect_findings.erl — hits become findings (spec FR-DE-06..09, R0 W5.5):
%% the detection stage's default on_hit.
%%
%% A finding belongs to a component (the hit's event, the first event of a
%% correlation) and is one per detection and entity: the correlation's
%% group, the indicator, or the event's source address, user or process.
%% The same finding again is an occurrence of the open one (eagent_monitor
%% counts it), never a second finding.
%%
%% Severity (FR-DE-08, R0 defaults): the rule's level (informational 1 ...
%% critical 5); +1 when the component is exposed to the internet, +1 when
%% its criticality is 1, -1 when it is 4 (profile fields exposure and
%% criticality, when the component template sets them); 1 to 5.
%% Confidence: an indicator's own, 80 for a correlation, 60 for one event.
%% ATT&CK: from the rule's tags (attack.t1110, attack.credential_access).
%%
%% Each finding is also an OCSF Detection Finding in the event store:
%% Create when it opens, Update at every 10th occurrence.
%%
%% A rule may propose a response ("x-antodon-response", detect_sigma): when
%% its finding opens, the action is requested for the finding's source
%% address (respond: automatic where the component's policy allows it,
%% otherwise an approval for the owner; the helper's lock-out protection
%% applies either way). Once per finding: further occurrences ask nothing.
%% Only for a recent attack: when the finding's newest event is older than
%% response_max_age_s (detect app env, 3600), the finding opens but nothing is
%% requested. A backlog read after days down (collect_journald's catch-up)
%% must not block addresses for attacks long over.
-module(detect_findings).

-export([on_hit/2, finding/2, severity/2, attack/1, entity/1, fresh/3, source_ip/1]).

-define(LEVELS, #{<<"informational">> => 1, <<"low">> => 2, <<"medium">> => 3, <<"high">> => 4, <<"critical">> => 5}).

-spec on_hit(map(), map()) -> ok.
on_hit(Rule, Hit) ->
    %% a rule in shadow (detect_stage) only records what it would have done
    case detect_stage:stage(Rule) of
        shadow -> detect_stage:record(Rule, Hit);
        active -> on_hit0(Rule, Hit)
    end.

on_hit0(#{ignore_proxies := true} = Rule, Hit) ->
    %% a rule of volume (a flood): a proxy's volume is its visitors', not an attack
    case source_ip(Hit) of
        Ip when is_binary(Ip) ->
            case detect_proxies:is_proxy(Ip) of
                true -> ok;
                false -> on_hit1(Rule, Hit)
            end;
        _ -> on_hit1(Rule, Hit)
    end;
on_hit0(Rule, Hit) -> on_hit1(Rule, Hit).

on_hit1(Rule, Hit) ->
    #{instance := Inst, key := Key} = F = finding(Rule, Hit),
    case whereis(eagent_monitor) of
        undefined ->
            logger:warning("[detect_findings] no monitor: finding ~s on ~s not kept", [Key, Inst]);
        _ ->
            case eagent_monitor:raise(Inst, Key, alert_fields(F)) of
                {ok, #{id := Id, occurrences := N} = A} when N =:= 1; N rem 10 =:= 0 ->
                    Act = case N of 1 -> create; _ -> update end,
                    store(ocsf_finding:event(Act, (maps:merge(F, A))#{uid => Id})),
                    N =:= 1 andalso respond(Rule, Hit, Inst, Id);
                {ok, _} -> ok;
                {error, Why} -> logger:warning("[detect_findings] cannot raise ~s: ~0p", [Key, Why])
            end
    end,
    ok.

%% A finding as eAgent's monitor keeps it: its own fields, and Antodon's
%% (ATT&CK, the entity, the detection, the OCSF uid) in data.
alert_fields(F) ->
    Ours = [attack, entity, detection, finding_uid],
    (maps:without([key | Ours], F))#{kind => finding, data => maps:with(Ours, F)}.

%% The rule's proposed response for a new finding, on its source address.
%% Never for a proxy's address (detect_proxies: Cloudflare and the like
%% carry many visitors): the finding is kept, nothing is requested.
respond(#{response := #{action := Action, hours := H}, title := Title}, Hit, Inst, FindingId) ->
    MaxAge = application:get_env(detect, response_max_age_s, 3600) * 1000,
    case source_ip(Hit) of
        undefined -> ok;
        Ip ->
            case {detect_proxies:is_proxy(Ip), fresh(Hit, erlang:system_time(millisecond), MaxAge)} of
                {true, _} ->
                    logger:notice("[detect_findings] ~s for ~s on ~s (~s) not requested: a proxy (proxies.list) "
                                  "carries many visitors", [Action, Ip, Inst, FindingId]);
                {false, false} ->
                    logger:notice("[detect_findings] ~s for ~s on ~s (~s) not requested: the attack is older than ~b s",
                                  [Action, Ip, Inst, FindingId, MaxAge div 1000]);
                {false, true} ->
                    Req = #{instance => Inst, action => Action, origin => detect, finding => FindingId,
                            params => #{<<"ip">> => Ip, <<"ttl_s">> => H * 3600}, reason => Title},
                    case catch respond:request(Req) of
                        {ok, #{status := S}} ->
                            logger:notice("[detect_findings] ~s for ~s on ~s (~s): ~s", [Action, Ip, Inst, FindingId, S]);
                        Other ->
                            logger:warning("[detect_findings] cannot request ~s for ~s: ~0p", [Action, Ip, Other])
                    end
            end
    end,
    ok;
respond(_, _, _, _) -> ok.

%% Is the hit's newest event (OCSF time, ms) at most MaxAge old? A hit whose
%% events carry no time is taken as recent.
-spec fresh(map(), integer(), integer()) -> boolean().
fresh(Hit, Now, MaxAge) ->
    Events = case Hit of #{events := Es} -> Es; #{event := E} -> [E]; _ -> [] end,
    case [T || #{<<"time">> := T} <- Events, is_integer(T)] of
        [] -> true;
        Ts -> Now - lists:max(Ts) =< MaxAge
    end.

%% The address a finding is about: the correlation's group, else the event's source.
source_ip(#{kind := correlation, group := #{<<"src_endpoint.ip">> := Ip}}) when is_binary(Ip) -> Ip;
source_ip(#{event := #{<<"src_endpoint">> := #{<<"ip">> := Ip}}}) when is_binary(Ip) -> Ip;
source_ip(#{events := [#{<<"src_endpoint">> := #{<<"ip">> := Ip}} | _]}) when is_binary(Ip) -> Ip;
source_ip(_) -> undefined.

%% A hit as a finding (pure; on_hit/2 raises it).
-spec finding(map(), map()) -> map().
finding(#{id := RId, title := Title} = Rule, #{kind := Kind} = Hit) ->
    Events = case Hit of #{events := Es} -> Es; #{event := E} -> [E] end,
    Inst = case [C || E <- Events, C <- [ocsf:component(E)], C =/= null] of
        [C | _] -> C;
        [] -> <<"os-linux">>
    end,
    Entity = entity(Hit),
    #{instance => Inst, key => <<"finding:", RId/binary, "|", Entity/binary>>,
      title => Title, description => maps:get(description, Rule, <<>>),
      severity_id => severity(maps:get(level, Rule, <<"medium">>), profile(Inst)),
      confidence => case Hit of #{indicator := #{confidence := Conf}} -> Conf; _ when Kind =:= correlation -> 80; _ -> 60 end,
      attack => attack(maps:get(tags, Rule, [])), entity => Entity,
      detection => #{id => RId, kind => Kind, level => maps:get(level, Rule, <<"medium">>)},
      evidence => [evidence(E) || E <- lists:sublist(lists:reverse(Events), 10)]}.

%% What the finding is about.
-spec entity(map()) -> binary().
entity(#{kind := correlation, group := G}) ->
    iolist_to_binary(lists:join(<<",">>, [[K, <<"=">>, to_bin(V)] || {K, V} <- lists:sort(maps:to_list(G))]));
entity(#{kind := ioc, indicator := #{value := V}}) -> V;
entity(#{event := E}) ->
    case [V || P <- [[<<"src_endpoint">>, <<"ip">>], [<<"user">>, <<"name">>], [<<"process">>, <<"file">>, <<"path">>],
                     [<<"actor">>, <<"user">>, <<"name">>], [<<"process">>, <<"cmd_line">>]],
               V <- [get_in(P, E)], is_binary(V)] of
        [V | _] -> V;
        [] -> <<"-">>
    end.

-spec severity(binary(), map()) -> 1..5.
severity(Level, Profile) ->
    Base = maps:get(Level, ?LEVELS, 3),
    Exposure = case maps:get(<<"exposure">>, Profile, undefined) of <<"internet">> -> 1; _ -> 0 end,
    Crit = case maps:get(<<"criticality">>, Profile, undefined) of 1 -> 1; 4 -> -1; _ -> 0 end,
    max(1, min(5, Base + Exposure + Crit)).

%% Sigma's attack.* tags → techniques (T1110, T1059.004) and tactics.
-spec attack([binary()]) -> #{techniques := [binary()], tactics := [binary()]}.
attack(Tags) ->
    Attack = [string:lowercase(T) || T <- Tags, is_binary(T)],
    Ts = [string:uppercase(X) || <<"attack.", X/binary>> <- Attack,
                                 re:run(X, <<"^t\\d{4}(\\.\\d{3})?$">>, [{capture, none}]) =:= match],
    Tac = [X || <<"attack.", X/binary>> <- Attack,
                re:run(X, <<"^[a-z_]+$">>, [{capture, none}]) =:= match, X =/= <<"g">>, X =/= <<"s">>],
    #{techniques => Ts, tactics => Tac}.

%% A small summary of an event, for the finding and the dashboard.
evidence(E) ->
    M = #{<<"time">> => maps:get(<<"time">>, E, null), <<"class_uid">> => maps:get(<<"class_uid">>, E, null),
          <<"message">> => clip(maps:get(<<"message">>, E, <<>>), 300)},
    lists:foldl(fun({K, P}, Acc) -> case get_in(P, E) of V when is_binary(V) -> Acc#{K => V}; _ -> Acc end end, M,
                [{<<"src_ip">>, [<<"src_endpoint">>, <<"ip">>]}, {<<"user">>, [<<"user">>, <<"name">>]},
                 {<<"uid">>, [<<"metadata">>, <<"uid">>]}]).

store(Event) ->
    case whereis(evstore_writer) of
        undefined -> ok;
        _ -> catch evstore:append_async([Event]), ok
    end.

profile(Inst) ->
    case catch device_profiles:get_profile(Inst) of
        {ok, P} -> P;
        _ -> #{}
    end.

clip(B, N) when is_binary(B), byte_size(B) > N -> binary:part(B, 0, N);
clip(B, _) when is_binary(B) -> B;
clip(_, _) -> <<>>.

to_bin(B) when is_binary(B) -> B;
to_bin(N) when is_integer(N) -> integer_to_binary(N);
to_bin(T) -> iolist_to_binary(io_lib:format("~0p", [T])).

get_in([], V) -> V;
get_in([K | Rest], M) when is_map(M) ->
    case maps:find(K, M) of {ok, V} -> get_in(Rest, V); error -> undefined end;
get_in(_, _) -> undefined.
