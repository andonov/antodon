%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% antodon_handler.erl — the security console's API (R0 W9.3; the
%% dashboard at /antodon uses it). The owner's: a client team's token is
%% refused (nova_auth). Changes are POSTs with a JSON body
%% (content-type application/json), which a page of another site cannot
%% send with the owner's cookie.
%%
%% GET  /api/antodon/overview                 everything the home page shows
%% GET  /api/antodon/findings?status=open|all&instance=&min_severity=
%% GET  /api/antodon/findings/:id
%% POST /api/antodon/findings/:id/:verdict    true_positive | false_positive | resolved
%%                                             (resolved: eAgent's benign)
%%                                            {"note"?}
%% GET  /api/antodon/events?minutes=&ip=&user=&text=&class=&outcome=&component=&limit=
%% GET  /api/antodon/firewall                 active blocks, recent verifications
%% POST /api/antodon/firewall/block           {"ip", "hours"?, "direction"?, "reason"?}
%% POST /api/antodon/firewall/unblock         {"ip"}
%% GET  /api/antodon/guard                    kill switch and rate guard
%% POST /api/antodon/guard/kill_switch_on     {"rollback"?: true}
%% POST /api/antodon/guard/kill_switch_off
%% POST /api/antodon/guard/resume
%% GET  /api/antodon/audit?from_seq=&limit=   audit records (newest last)
%% POST /api/antodon/audit/verify             check the chain now
%% GET  /api/antodon/owner                    is an owner set up, who
%% POST /api/antodon/owner/begin              {"name", "password"}: a new
%%                                            authenticator secret (nothing saved)
%% POST /api/antodon/owner/confirm            {"code"}: saved
%%      (owner: the operator token only, i.e. root's CLI; never a session,
%%       so a stolen browser session cannot change the owner's password)
%% (/api/v1/overview, /api/v1/findings/..., ... reach the same.)
-module(antodon_handler).
-export([init/2]).
-export([json_safe/1]).   %% for tests

-define(MAX_BODY, 16 * 1024).

init(Req0, State) ->
    Req = case nova_auth:client(Req0) of
        undefined ->
            try handle(cowboy_req:method(Req0), cowboy_req:binding(what, Req0),
                       cowboy_req:binding(id, Req0), cowboy_req:binding(action, Req0), Req0)
            catch C:E:St ->
                logger:error("[antodon_handler] ~0p:~0p ~0p", [C, E, St]),
                reply(500, #{error => <<"internal error">>}, Req0)
            end;
        _ -> reply(403, #{error => <<"the security console is the owner's">>}, Req0)
    end,
    {ok, Req, State}.

%% -- GET ----------------------------------------------------------------------

handle(<<"GET">>, <<"overview">>, undefined, undefined, Req) ->
    Findings = findings(#{status => open}),
    Open = [F || #{status := St} = F <- Findings, St =/= <<"resolved">>],
    BySev = maps:from_list([{integer_to_binary(S), length([F || #{severity_id := X} = F <- Open, X =:= S])}
                            || S <- [1, 2, 3, 4, 5]]),
    Approvals = safe(fun() -> eagent_approvals:list(#{status => pending}) end, []),
    reply(200, #{
        time => erlang:system_time(millisecond),
        host => list_to_binary(element(2, inet:gethostname())),
        signed_in => case nova_auth:person(Req) of undefined -> null; P -> P end,
        source_url => application:get_env(web, source_url, <<"https://antodon.com/source">>),
        findings => #{open => length(Open), by_severity => BySev,
                      latest => lists:sublist(sort_findings(Open), 8)},
        approvals => #{pending => length(Approvals), latest => lists:sublist(Approvals, 5)},
        firewall => firewall(),
        guard => safe(fun respond_guard:status/0, #{running => false}),
        sources => safe(fun collect:health/0, #{}),
        detection => #{rules => safe(fun() -> maps:with([rules, correlations, refused, hits], detect_rules:status()) end, #{}),
                       indicators => safe(fun() -> maps:with([indicators, sources, refused, hits], detect_ioc:status()) end, #{})},
        events => safe(fun() -> maps:with([counts, appended, sealed_blocks, disk_bytes, retention], evstore:status()) end, #{}),
        model => safe(fun antodon_model:describe/0, #{configured => false}),
        audit => safe(fun() -> {Seq, H} = audit_log:head(), #{records => Seq, head => hex(H)} end, #{running => false}),
        components => safe(fun() -> [maps:with([<<"id">>, <<"name">>], P) || P <- device_profiles:list_profiles()] end, [])
    }, Req);
handle(<<"GET">>, <<"findings">>, undefined, undefined, Req) ->
    Qs = cowboy_req:parse_qs(Req),
    Status = case qs(<<"status">>, Qs) of <<"all">> -> all; _ -> open end,
    Opts = case qs(<<"instance">>, Qs) of undefined -> #{status => Status}; I -> #{status => Status, instance => I} end,
    Min = int(qs(<<"min_severity">>, Qs), 1, 1, 5),
    Fs = [F || F <- findings(Opts), maps:get(severity_id, F, 1) >= Min],
    reply(200, #{findings => sort_findings(Fs)}, Req);
handle(<<"GET">>, <<"findings">>, Id, undefined, Req) ->
    case [F || #{id := X} = F <- findings(#{status => all}), X =:= Id] of
        [F] -> reply(200, #{finding => F}, Req);
        [] -> reply(404, #{error => <<"unknown finding">>}, Req)
    end;
handle(<<"GET">>, <<"events">>, undefined, undefined, Req) ->
    events(cowboy_req:parse_qs(Req), Req);
handle(<<"GET">>, <<"firewall">>, undefined, undefined, Req) ->
    reply(200, (firewall())#{verifications => safe(fun respond_verify:recent/0, [])}, Req);
handle(<<"GET">>, <<"knock">>, undefined, undefined, Req) ->
    case safe(fun knock:status/0, none) of
        none -> reply(503, #{error => <<"port knocking is not running">>}, Req);
        St -> reply(200, St, Req)
    end;
%% the fleet controller's question: this host's attackers of the last hour and its blocks
handle(<<"GET">>, <<"system">>, <<"report">>, undefined, Req) ->
    Blocked = case safe(fun respond_helper:firewall_state/0, {error, unavailable}) of
        {ok, #{<<"blocks">> := Bs}} -> lists:usort([Ip || #{<<"ip">> := Ip} <- Bs, binary:match(Ip, <<"/">>) =:= nomatch]);
        _ -> []
    end,
    %% the rules not at their own stage, or in shadow: their evidence (a rollout's)
    Rules = [#{id => Id, stage => St, hits => H, addresses => A, blocked_by_others => B}
             || #{id := Id, stage := St, set_by_owner := O, shadow := #{hits := H, addresses := A, blocked_by_others := B}}
                    <- safe(fun detect_stage:status/0, []), O orelse St =:= shadow],
    reply(200, #{host => list_to_binary(element(2, inet:gethostname())), at => erlang:system_time(millisecond),
                 attackers => safe(fun detect_campaign:attackers/0, []), blocked => Blocked, rules => Rules,
                 flows => safe(fun detect_flows:flows/0, []),
                 %% for the critical assets' owners (fleet_owner): open high and critical
                 %% findings of the last day, the configuration's drift from severity 3
                 findings => report_findings(),
                 drift => [maps:with([key, severity, title], D) || #{severity := Sv} = D <- maps:get(drift, safe(fun posture:status/0, #{}), []),
                                                                   Sv >= 3],
                 %% what should be alike within a tier (the fleet finds its weakest member)
                 posture => maps:filter(fun(K, _) -> lists:any(fun(P) -> binary:longest_common_prefix([K, P]) =:= byte_size(P) end,
                                                               [<<"ssh:">>, <<"updates:">>, <<"sysctl:">>]) end,
                                        safe(fun posture:facts/0, #{}))}, Req);
%% the detection rules: each one's stage (shadow / active) and what it did
%% in shadow (detect_stage)
handle(<<"GET">>, <<"rules">>, undefined, undefined, Req) ->
    reply(200, #{rules => safe(fun detect_stage:status/0, [])}, Req);
handle(<<"GET">>, <<"fleet">>, <<"graph">>, undefined, Req) ->
    case whereis(fleet_ctl) of
        undefined -> reply(404, #{error => <<"no fleet controller on this node">>}, Req);
        _ -> reply(200, safe(fun fleet_ctl:graph/0, #{}), Req)
    end;
handle(<<"GET">>, <<"fleet">>, undefined, undefined, Req) ->
    case whereis(fleet_ctl) of
        undefined -> reply(200, #{members => [], note => <<"no fleet controller on this node">>}, Req);
        _ -> reply(200, safe(fun fleet_ctl:status/0, #{}), Req)
    end;
%% the configuration against its accepted baseline (posture)
handle(<<"GET">>, <<"posture">>, undefined, undefined, Req) ->
    case whereis(posture) of
        undefined -> reply(503, #{error => <<"the configuration baseline is not running">>}, Req);
        _ -> reply(200, safe(fun posture:status/0, #{}), Req)
    end;
%% attackers recognised by what they do across addresses (detect_actors)
handle(<<"GET">>, <<"actors">>, undefined, undefined, Req) ->
    reply(200, #{actors => safe(fun detect_actors:actors/0, [])}, Req);
handle(<<"GET">>, <<"actors">>, Id, undefined, Req) when is_binary(Id) ->
    case safe(fun() -> detect_actors:actor(Id) end, not_found) of
        {ok, A} -> reply(200, A, Req);
        not_found -> reply(404, #{error => <<"no such actor">>}, Req)
    end;
handle(<<"GET">>, <<"integrity">>, undefined, undefined, Req) ->
    case safe(fun integrity:last/0, none) of
        {ok, R} -> reply(200, R, Req);
        none -> reply(200, #{at => null, note => <<"no check yet: POST /api/antodon/integrity/run">>}, Req)
    end;
handle(<<"GET">>, <<"netaudit">>, undefined, undefined, Req) ->
    case safe(fun netaudit:last/0, none) of
        {ok, R} -> reply(200, R, Req);
        none -> reply(200, #{at => null, note => <<"no audit yet: POST /api/antodon/netaudit/run">>}, Req)
    end;
handle(<<"GET">>, <<"guard">>, undefined, undefined, Req) ->
    reply(200, safe(fun respond_guard:status/0, #{running => false}), Req);
handle(<<"GET">>, <<"owner">>, undefined, undefined, Req) ->
    reply(200, safe(fun antodon_owner:status/0, #{configured => false}), Req);
handle(<<"GET">>, <<"audit">>, undefined, undefined, Req) ->
    Qs = cowboy_req:parse_qs(Req),
    Limit = int(qs(<<"limit">>, Qs), 100, 1, 1000),
    From = case qs(<<"from_seq">>, Qs) of
        undefined ->                                     %% the newest Limit records
            {Seq, _} = audit_log:head(), max(1, Seq - Limit + 1);
        F -> int(F, 1, 1, 1 bsl 40)
    end,
    reply(200, #{records => [audit_record(R) || R <- audit_log:list(#{from_seq => From, limit => Limit})]}, Req);

%% -- POST ---------------------------------------------------------------------

handle(<<"POST">>, What, Id, Action, Req0) ->
    case cowboy_req:header(<<"content-type">>, Req0) of
        <<"application/json", _/binary>> ->
            case cowboy_req:read_body(Req0, #{length => ?MAX_BODY}) of
                {ok, Body, Req} ->
                    case catch jsx:decode(case Body of <<>> -> <<"{}">>; _ -> Body end, [return_maps]) of
                        In when is_map(In) -> post(What, Id, Action, In, Req);
                        _ -> reply(400, #{error => <<"the body must be a JSON object">>}, Req)
                    end;
                {more, _, Req} -> reply(413, #{error => <<"body too large">>}, Req)
            end;
        _ -> reply(415, #{error => <<"send JSON (content-type: application/json)">>}, Req0)
    end;
handle(_, _, _, _, Req) ->
    reply(405, #{error => <<"method not allowed">>}, Req).

post(<<"findings">>, Id, Verdict, In, Req) when Verdict =:= <<"true_positive">>; Verdict =:= <<"false_positive">>;
                                              Verdict =:= <<"resolved">> ->
    V = case Verdict of <<"resolved">> -> benign; _ -> binary_to_atom(Verdict) end,
    case eagent_monitor:verdict(Id, V, who(Req), text(<<"note">>, In)) of
        {ok, F} -> reply(200, #{finding => flat(F)}, Req);
        {error, not_found} -> reply(404, #{error => <<"unknown finding">>}, Req)
    end;
post(<<"firewall">>, Action, undefined, In, Req) when Action =:= <<"block">>; Action =:= <<"unblock">> ->
    Params0 = maps:with([<<"ip">>, <<"direction">>, <<"reason">>], In),
    Params = case {Action, maps:get(<<"hours">>, In, undefined)} of
        {<<"block">>, H} when is_integer(H) -> Params0#{<<"ttl_s">> => H * 3600};
        {<<"unblock">>, _} -> maps:with([<<"ip">>, <<"direction">>], Params0);
        _ -> Params0
    end,
    case respond:request(#{instance => maps:get(<<"component">>, In, <<"firewall">>), action => <<Action/binary, "_ip">>,
                           params => Params, origin => owner, by => who(Req), reason => text(<<"reason">>, In)}) of
        {ok, #{status := executed} = R} -> reply(200, R, Req);
        {ok, #{status := failed, error := Why}} -> reply(409, #{error => Why}, Req);
        {error, Why} -> reply(400, #{error => Why}, Req)
    end;
%% a hold: a component's (or "*": the host's) automatic actions wait for the owner
post(<<"guard">>, <<"hold">>, undefined, In, Req) ->
    case hold_target(maps:get(<<"instance">>, In, null)) of
        {ok, I} -> reply(200, element(2, respond_guard:hold(I, who(Req), text(<<"reason">>, In))), Req);
        {error, Why} -> reply(400, #{error => Why}, Req)
    end;
post(<<"guard">>, <<"release">>, undefined, In, Req) ->
    case hold_target(maps:get(<<"instance">>, In, null)) of
        {ok, I} ->
            case respond_guard:release(I, who(Req)) of
                {ok, St} -> reply(200, St, Req);
                {error, not_held} -> reply(404, #{error => <<I/binary, " is not held">>}, Req)
            end;
        {error, Why} -> reply(400, #{error => Why}, Req)
    end;
post(<<"guard">>, Action, undefined, In, Req) ->
    By = who(Req),
    R = case Action of
        <<"kill_switch_on">> -> respond_guard:kill_switch(on, #{by => By, rollback => maps:get(<<"rollback">>, In, false) =:= true});
        <<"kill_switch_off">> -> respond_guard:kill_switch(off, #{by => By});
        <<"resume">> -> respond_guard:resume(By);
        _ -> unknown
    end,
    case R of
        {ok, St} -> reply(200, St, Req);
        unknown -> reply(404, #{error => <<"kill_switch_on, kill_switch_off or resume">>}, Req)
    end;
post(<<"owner">>, Step, undefined, In, Req) when Step =:= <<"begin">>; Step =:= <<"confirm">> ->
    case nova_auth:person(Req) of
        undefined ->
            R = case Step of
                <<"begin">> -> antodon_owner:begin_setup(text(<<"name">>, In), maps:get(<<"password">>, In, null));
                <<"confirm">> -> antodon_owner:confirm(case text(<<"code">>, In) of null -> <<>>; C -> string:trim(C) end)
            end,
            case R of
                {ok, M} -> reply(200, M, Req);
                ok -> reply(200, #{configured => true}, Req);
                {error, Why} -> reply(400, #{error => Why}, Req)
            end;
        _ -> reply(403, #{error => <<"the owner's sign-in is changed on the server: sudo antodon setup">>}, Req)
    end;
post(<<"knock">>, Peer, undefined, _In, Req) when is_binary(Peer) ->
    case safe(fun() -> knock:send(Peer) end, {error, <<"port knocking is not running">>}) of
        {ok, R} -> reply(200, R, Req);
        {error, Why} -> reply(400, #{error => Why}, Req)
    end;
%% a goal from the fleet controller: a request like a detection's (origin
%% system), decided by this host's policy, guard, never-block list, proxies and
%% lock-out protection
%% a rule's stage: shadow (it only records what it would do), active, or
%% default (its own "x-antodon-stage"); the owner's, or the fleet controller's
%% rolling a rule out
post(<<"rules">>, <<"stage">>, undefined, In, Req) ->
    Stage = case maps:get(<<"stage">>, In, null) of
        <<"shadow">> -> shadow;
        <<"active">> -> active;
        <<"default">> -> default;
        _ -> bad
    end,
    case {maps:get(<<"rule">>, In, null), Stage} of
        {Id, St} when is_binary(Id), St =/= bad ->
            case detect_stage:set(Id, St, who(Req)) of
                {ok, R} -> reply(200, R, Req);
                {error, Why} -> reply(404, #{error => Why}, Req)
            end;
        _ -> reply(400, #{error => <<"rule (an id) and stage (shadow, active or default) are needed">>}, Req)
    end;
%% holding an asset or a tier from the fleet controller (fleet_ctl:hold/4)
post(<<"fleet">>, Act, undefined, In, Req) when Act =:= <<"hold">>; Act =:= <<"release">> ->
    case {whereis(fleet_ctl), maps:get(<<"target">>, In, null)} of
        {undefined, _} -> reply(404, #{error => <<"no fleet controller on this node">>}, Req);
        {_, T} when is_binary(T) ->
            case fleet_ctl:hold(T, Act =:= <<"hold">>, who(Req), text(<<"reason">>, In)) of
                {ok, R} -> reply(200, R, Req);
                {error, Why} -> reply(400, #{error => Why}, Req)
            end;
        _ -> reply(400, #{error => <<"target: an asset or a tier">>}, Req)
    end;
%% a rollout step on the fleet controller (fleet_ctl:rollout/4)
post(<<"fleet">>, <<"rollout">>, undefined, In, Req) ->
    Step = case maps:get(<<"step">>, In, null) of
        <<"shadow">> -> shadow;
        <<"canary">> -> canary;
        <<"active">> -> active;
        _ -> bad
    end,
    Canary = [C || C <- maps:get(<<"canary">>, In, []), is_binary(C)],
    case {whereis(fleet_ctl), maps:get(<<"rule">>, In, null), Step} of
        {undefined, _, _} -> reply(404, #{error => <<"no fleet controller on this node">>}, Req);
        {_, Rule, St} when is_binary(Rule), St =/= bad ->
            case fleet_ctl:rollout(Rule, St, Canary, who(Req)) of
                {ok, R} -> reply(200, R, Req);
                {error, Why} -> reply(400, #{error => Why}, Req)
            end;
        _ -> reply(400, #{error => <<"rule (an id) and step (shadow, canary or active) are needed">>}, Req)
    end;
post(<<"system">>, <<"goal">>, undefined, In, Req) ->
    Ip = maps:get(<<"ip">>, In, null),
    Proxy = is_binary(Ip) andalso case binary:match(Ip, <<"/">>) of
        nomatch -> detect_proxies:is_proxy(Ip);
        _ -> detect_proxies:overlaps(Ip)
    end,
    case Proxy of
        true -> reply(200, #{status => <<"refused: a proxy">>}, Req);
        _ ->
            R = respond:request(#{instance => <<"firewall">>, action => <<"block_ip">>, origin => system,
                                  params => #{<<"ip">> => Ip, <<"ttl_s">> => maps:get(<<"ttl_s">>, In, 86_400)},
                                  reason => text(<<"reason">>, In), by => who(Req)}),
            case R of
                {ok, #{status := St}} -> reply(200, #{status => St}, Req);
                {error, Why} -> reply(400, #{error => Why}, Req)
            end
    end;
post(<<"posture">>, <<"run">>, undefined, _In, Req) ->
    case safe(fun posture:run/0, {error, <<"the configuration baseline is not running">>}) of
        {ok, R} -> reply(200, R, Req);
        {error, Why} when is_binary(Why) -> reply(503, #{error => Why}, Req);
        {error, Why} -> reply(503, #{error => iolist_to_binary(io_lib:format("~0p", [Why]))}, Req)
    end;
%% the baseline takes these facts' current values ("facts": [...] or "all"); audited
post(<<"posture">>, <<"accept">>, undefined, In, Req) ->
    Keys = case maps:get(<<"facts">>, In, null) of
        <<"all">> -> all;
        L when is_list(L), L =/= [] -> [K || K <- L, is_binary(K)];
        _ -> bad
    end,
    case Keys of
        bad -> reply(400, #{error => <<"facts: a list of facts, or \"all\"">>}, Req);
        _ ->
            case safe(fun() -> posture:accept(Keys, who(Req)) end, {error, <<"the configuration baseline is not running">>}) of
                {ok, R} -> reply(200, R, Req);
                {error, Why} -> reply(400, #{error => Why}, Req)
            end
    end;
post(<<"integrity">>, <<"run">>, undefined, _In, Req) ->
    case safe(fun integrity:run/0, {error, <<"the integrity checks are not running">>}) of
        {ok, R} -> reply(200, R, Req);
        {error, Why} when is_binary(Why) -> reply(503, #{error => Why}, Req);
        {error, Why} -> reply(503, #{error => iolist_to_binary(io_lib:format("~0p", [Why]))}, Req)
    end;
post(<<"netaudit">>, <<"run">>, undefined, _In, Req) ->
    case safe(fun netaudit:run/0, {error, <<"the audit is not running">>}) of
        {ok, R} -> reply(200, R, Req);
        {error, Why} when is_binary(Why) -> reply(503, #{error => Why}, Req);
        {error, Why} -> reply(503, #{error => iolist_to_binary(io_lib:format("~0p", [Why]))}, Req)
    end;
post(<<"audit">>, <<"verify">>, undefined, _In, Req) ->
    case audit_log:current_file() of
        undefined -> reply(503, #{error => <<"the audit log is off">>}, Req);
        File ->
            case audit_verify:file(File) of
                {ok, #{records := N, head := {Seq, H}}} ->
                    reply(200, #{ok => true, records => N, head => #{seq => Seq, hash => hex(H)}}, Req);
                {error, E} -> reply(200, #{ok => false, problem => E}, Req)
            end
    end;
post(_, _, _, _, Req) ->
    reply(404, #{error => <<"no such action">>}, Req).

%% -- data ---------------------------------------------------------------------

findings(Opts) ->
    [flat(F) || #{kind := finding} = F <- safe(fun() -> eagent_monitor:alerts(Opts) end, [])].

%% A finding with Antodon's fields (in eAgent's data: attack, entity,
%% detection, finding_uid) where the console reads them.
flat(F) -> maps:merge(maps:get(data, F, #{}), maps:remove(data, F)).

sort_findings(Fs) ->
    lists:sort(fun(A, B) ->
                   {maps:get(severity_id, A, 0), last(A)} >= {maps:get(severity_id, B, 0), last(B)}
               end, Fs).

last(F) -> maps:get(last_seen, F, maps:get(opened_at, F, 0)).

firewall() ->
    case safe(fun respond_helper:firewall_state/0, {error, unavailable}) of
        {ok, St} -> St#{helper => <<"ok">>};
        {error, unavailable} -> #{helper => <<"unreachable">>, blocks => []};
        {error, {C, M}} -> #{helper => <<C/binary, ": ", M/binary>>, blocks => []}
    end.

events(Qs, Req) ->
    Now = erlang:system_time(millisecond),
    Minutes = int(qs(<<"minutes">>, Qs), 60, 1, 43_200),
    Limit = int(qs(<<"limit">>, Qs), 50, 1, 500),
    F0 = #{from => Now - Minutes * 60_000, to => Now + 60_000},
    F1 = lists:foldl(fun({K, Key}, Acc) ->
                         case qs(K, Qs) of undefined -> Acc; V -> Acc#{Key => V} end
                     end, F0, [{<<"ip">>, ip}, {<<"user">>, user}, {<<"text">>, text}, {<<"component">>, component}]),
    F2 = case qs(<<"class">>, Qs) of
        undefined -> F1;
        C -> case class(C) of any -> F1; Uid -> F1#{class_uid => Uid} end
    end,
    F = case qs(<<"outcome">>, Qs) of
        <<"success">> -> F2#{fields => [{[<<"status_id">>], 1}]};
        <<"failure">> -> F2#{fields => [{[<<"status_id">>], 2}]};
        _ -> F2
    end,
    case safe(fun() -> evstore:query(F, #{limit => Limit}) end, {error, <<"the event store is not running">>}) of
        {ok, #{events := Es, next := Next}} ->
            reply(200, #{events => [E || #{event := E} <- Es], more => Next =/= null}, Req);
        {error, Why} -> reply(503, #{error => Why}, Req)
    end.

class(<<"authentication">>) -> 3002;
class(<<"account_change">>) -> 3001;
class(<<"group_management">>) -> 3006;
class(<<"process">>) -> 1007;
class(<<"network">>) -> 4001;
class(<<"package">>) -> 6002;
class(<<"finding">>) -> 2004;
class(_) -> any.

audit_record(R) ->
    maps:map(fun(K, V) when K =:= hash; K =:= prev_hash; K =:= data_hash -> hex(V);
                (_, V) -> V end, R).

%% -- helpers ------------------------------------------------------------------

%% A part that is not running answers Default (the overview still renders).
safe(F, Default) ->
    try F() catch _:_ -> Default end.

who(Req) ->
    case nova_auth:person(Req) of
        undefined -> <<"owner">>;
        Name -> Name
    end.

text(K, In) ->
    case maps:get(K, In, null) of
        B when is_binary(B), byte_size(B) =< 500 -> B;
        _ -> null
    end.

qs(K, Qs) ->
    case proplists:get_value(K, Qs) of
        V when is_binary(V), V =/= <<>> -> V;
        _ -> undefined
    end.

int(undefined, Def, _, _) -> Def;
int(B, Def, Min, Max) ->
    try binary_to_integer(B) of
        N when N >= Min, N =< Max -> N;
        _ -> Def
    catch _:_ -> Def
    end.

hex(B) when is_binary(B) -> binary:encode_hex(B, lowercase);
hex(X) -> X.

%% Anything the parts return, as something jsx can encode: tuples become
%% lists, bytes that are not UTF-8 become hex, pids and refs text.
-spec json_safe(term()) -> term().
json_safe(M) when is_map(M) -> maps:fold(fun(K, V, Acc) -> Acc#{key(K) => json_safe(V)} end, #{}, M);
json_safe(L) when is_list(L) -> [json_safe(X) || X <- L];
json_safe(T) when is_tuple(T) -> json_safe(tuple_to_list(T));
json_safe(B) when is_binary(B) ->
    case unicode:characters_to_binary(B) of
        B -> B;
        _ -> hex(B)
    end;
json_safe(X) when is_atom(X); is_number(X) -> X;
json_safe(X) -> iolist_to_binary(io_lib:format("~0p", [X])).

key(K) when is_atom(K); is_binary(K) -> K;
key(K) -> iolist_to_binary(io_lib:format("~0p", [K])).

reply(Status, Body, Req) ->
    cowboy_req:reply(Status, #{<<"content-type">> => <<"application/json">>,
                               <<"cache-control">> => <<"no-store">>}, jsx:encode(json_safe(Body)), Req).

%% a component (an instance of this node), or "*" for the whole host
hold_target(<<"*">>) -> {ok, <<"*">>};
hold_target(I) when is_binary(I) ->
    case catch device_profiles:get_profile(I) of
        {ok, _} -> {ok, I};
        _ -> {error, <<"no such component: ", I/binary>>}
    end;
hold_target(_) -> {error, <<"instance: a component, or \"*\" for the whole host">>}.

report_findings() ->
    Since = erlang:system_time(millisecond) - 86_400_000,
    Fs = [#{key => K, title => maps:get(title, A, <<>>), severity_id => Sv, instance => maps:get(instance, A, null)}
          || #{key := K, severity_id := Sv, opened_at := At} = A <- safe(fun() -> eagent_monitor:alerts(#{}) end, []),
             is_binary(K), is_integer(Sv), Sv >= 4, At >= Since,
             binary:longest_common_prefix([K, <<"asset:">>]) =/= 6],
    %% the most severe first, at most 50
    [F || {_, F} <- lists:sublist(lists:reverse(lists:keysort(1, [{maps:get(severity_id, F), F} || F <- Fs])), 50)].
