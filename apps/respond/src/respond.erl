%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% respond.erl — actions requested and taken (spec §7.7, FR-RE-01..05; R0
%% W7.2). A request names a component, an action from respond_actions and
%% its parameters, and why (a finding, an agent's analysis, the owner).
%% respond_policy says whether it runs now or waits; waiting means an
%% approval of kind action (eagent_approvals) with tier, target, effect,
%% rollback and expiry. Not decided by expiry: it never runs. Approved: it
%% runs then, through the helper (respond_helper), which checks it again
%% (lock-out protection, limits).
%%
%%   respond:request(#{instance => <<"ssh">>, action => <<"block_ip">>,
%%                     params => #{<<"ip">> => ..., <<"ttl_s">> => 86400},
%%                     reason => ..., origin => agent | detect | system | owner,
%%                     (system: the fleet controller's goal; decided as detect's)
%%                     finding => AlertId, by => Name})
%%     -> {ok, #{status := executed | pending | failed, ...}} | {error, Why}
-module(respond).

-export([request/1, execute_approved/1, state_dir/0]).

-spec request(map()) -> {ok, map()} | {error, binary()}.
request(#{instance := Inst, action := Name} = Req) ->
    Origin = maps:get(origin, Req, agent),
    %% the request's reason goes with the action (the helper keeps it with the block)
    Params0 = maps:get(params, Req, #{}),
    Params1 = case {Params0, maps:get(reason, Req, null)} of
        {#{<<"reason">> := R0}, _} when is_binary(R0), R0 =/= <<>> -> Params0;
        {_, R1} when is_binary(R1), R1 =/= <<>> -> Params0#{<<"reason">> => R1};
        _ -> Params0
    end,
    case action(Name, Params1) of
        {ok, Def, Params} ->
            Profile = profile(Inst),
            Reason = maps:get(reason, Req, null),
            Decision = case respond_policy:decide(Inst, Def, Origin, Profile) of
                %% automatic: only when the kill switch and the rate guard allow
                {run, W} when Origin =/= owner ->
                    case respond_guard:claim(Inst, guard_class(Name, Params)) of
                        ok -> {run, W};
                        {no, Stop} -> {approval, Stop}
                    end;
                D0 -> D0
            end,
            case Decision of
                {run, Why} ->
                    execute(Inst, Name, Params, #{origin => Origin, by => maps:get(by, Req, null), policy => Why,
                                                  reason => Reason, finding => maps:get(finding, Req, null)});
                {approval, Why} ->
                    D = respond_actions:describe(Name, Params),
                    Summary = iolist_to_binary([maps:get(effect, D),
                                                case Reason of R when is_binary(R), R =/= <<>> -> [<<" — "/utf8>>, R]; _ -> [] end]),
                    %% eAgent hands an extension's kind only the action on approval
                    %% (antodon_ext:approved/1): the instance and the details go in it
                    Details = D#{tier => maps:get(tier, Def), policy => Why, reason => Reason,
                                 origin => Origin, finding => maps:get(finding, Req, null)},
                    case eagent_approvals:request(
                           #{instance => Inst, kind => action, summary => Summary,
                             action => #{<<"name">> => Name, <<"params">> => Params,
                                         <<"instance">> => Inst, <<"details">> => Details}}) of
                        {ok, #{id := Id, expires_at := Exp}} ->
                            {ok, #{status => pending, approval => Id, expires_at => Exp, policy => Why}};
                        {error, E} -> {error, iolist_to_binary(io_lib:format("cannot queue the approval: ~0p", [E]))}
                    end
            end;
        {error, _} = E -> E
    end.

%% The owner approved an action: run it. The approval's action, as eAgent
%% hands it to the extension (antodon_ext:approved/1): name, params, instance
%% and details; antodon_ext:approved/2 adds who decided (decided_by) and the
%% approval's id.
-spec execute_approved(map()) -> {ok, map()} | {error, term()}.
execute_approved(#{<<"name">> := Name, <<"params">> := Params, <<"instance">> := Inst} = Action) ->
    case action(Name, Params) of
        {ok, _Def, P} ->
            Details = case maps:get(<<"details">>, Action, null) of #{} = D -> D; _ -> #{} end,
            case execute(Inst, Name, P, #{origin => maps:get(origin, Details, agent),
                                          by => case maps:get(<<"decided_by">>, Action, null) of
                                                    B when is_binary(B) -> B;
                                                    _ -> <<"owner">>
                                                end,
                                          policy => <<"approved by the owner">>,
                                          approval => maps:get(<<"approval">>, Action, null),
                                          reason => maps:get(reason, Details, null),
                                          finding => maps:get(finding, Details, null)}) of
                {ok, #{status := executed, result := R}} -> {ok, R};
                {ok, #{error := Why}} -> {error, Why}
            end;
        {error, _} = E -> E
    end;
execute_approved(#{<<"name">> := _}) ->
    %% asked before eAgent 0.6.0: its action does not say for which component
    {error, <<"this approval was asked for before the upgrade: ask again">>}.

%% -- Internal -----------------------------------------------------------------

action(Name, Params0) ->
    case respond_actions:get(Name) of
        {ok, Def} ->
            case respond_actions:validate(Name, Params0) of
                {ok, Params} -> {ok, Def, Params};
                {error, _} = E -> E
            end;
        {error, _} = E -> E
    end.

execute(Inst, Name, Params, Meta) ->
    Ev = maps:merge(Meta, #{action => Name, params => Params}),
    case respond_helper:call(Name, Params) of
        {ok, R} ->
            logger:notice("[respond] ~s on ~s: ~s (~s)", [Name, Inst, maps:get(<<"ip">>, Params, <<>>),
                                                           maps:get(policy, Meta)]),
            emit(<<"action.executed">>, Inst, Ev#{result => R}),
            respond_verify:watch(Inst, Name, Params),
            {ok, #{status => executed, result => R, policy => maps:get(policy, Meta)}};
        {error, Why} ->
            Msg = case Why of
                {Code, M} when is_binary(Code), is_binary(M) -> <<Code/binary, ": ", M/binary>>;
                unavailable -> <<"the privileged helper is not reachable">>;
                _ -> iolist_to_binary(io_lib:format("~0p", [Why]))
            end,
            logger:warning("[respond] ~s on ~s failed: ~s", [Name, Inst, Msg]),
            emit(<<"action.failed">>, Inst, Ev#{error => Msg}),
            {ok, #{status => failed, error => Msg, policy => maps:get(policy, Meta)}}
    end.

%% Where respond keeps its state: the app env state_dir, else
%% ANTODON_RESPOND_DIR, else AGENTS_STATS_DIR; undefined keeps it in memory.
-spec state_dir() -> string() | undefined.
state_dir() ->
    case application:get_env(respond, state_dir) of
        {ok, D} -> D;
        undefined ->
            case [V || E <- ["ANTODON_RESPOND_DIR", "AGENTS_STATS_DIR"], V <- [os:getenv(E)], is_list(V), V =/= ""] of
                [D | _] -> D;
                [] -> undefined
            end
    end.

emit(Type, Inst, Data) ->
    Actor = case Data of
        #{by := By} when is_binary(By) -> By;
        #{origin := owner} -> <<"owner">>;
        _ -> <<"antodon">>
    end,
    _ = audit_log:append(Actor, Type, maps:get(<<"ip">>, maps:get(params, Data, #{}), null),
                         maps:put(instance, Inst, maps:without([by], Data))),
    case whereis(eagent_events) of
        undefined -> ok;
        _ -> catch eagent_events:emit(Type, Inst, Data), ok
    end.

profile(Inst) ->
    case catch device_profiles:get_profile(Inst) of
        {ok, P} -> P;
        _ -> #{}
    end.

%% A short block (an hour or less: a flood's) counts against the guard's
%% volume budget, not the main one: a distributed flood must not use up what
%% brute force and scans need (found in the protection simulation).
guard_class(<<"block_ip">>, #{<<"ttl_s">> := T}) when is_integer(T), T =< 3600 -> volume;
guard_class(_, _) -> normal.
