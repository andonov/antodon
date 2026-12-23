%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% detect_engine.erl — the rule engine, pure: Sigma rules and their
%% correlations loaded from JSON files, and one OCSF event matched against
%% them. detect_rules runs it on the node (with the logging, the audit
%% record, the hit counts and on_hit); the protection simulation (psim) runs
%% the same engine on its simulated components, so what it measures is what
%% ships.
%%
%%   {Engine, Refused} = detect_engine:load(Dirs)
%%   Engine: #{rules, correlations, quiet (base rules a correlation keeps
%%            quiet), files}
%%   {Matched, Hits, Attempts, CorrState1} = detect_engine:match(Engine, Event, CorrState)
%%   Matched: the base rule ids that matched; Hits: [{Rule, Hit}] for the
%%   base rules not kept quiet (#{kind := match, event}) and the correlations
%%   that fired (#{kind := correlation, group, count, events, ...}, at most
%%   three levels of chaining); Attempts: [{Kind, Event}], the attack attempts
%%   for detect_campaign (ssh | web | vpn | scan).
-module(detect_engine).

-export([load/1, new_state/0, match/3, attempt_kind/1]).

-spec new_state() -> term().
new_state() -> detect_correlate:new_state().

%% Every *.json file of Dirs: rules first, then correlations in passes (one
%% may name base rules and correlations already compiled).
-spec load([file:filename()]) -> {map(), [map()]}.
load(Dirs) ->
    Files = lists:sort(lists:append([filelib:wildcard(filename:join(D, "*.json")) || D <- Dirs])),
    {Rules, Corrs0, Refused0} = lists:foldl(fun load_file/2, {[], [], []}, Files),
    Bases = names(Rules),
    {Corrs, Refused} = correlations(lists:reverse(Corrs0), Bases, [], Refused0),
    BaseIds = [Id || #{id := Id} <- Rules],
    Quiet = maps:from_list([{B, true} || #{generate := false, rules := Bs} <- Corrs, B <- Bs,
                                          lists:member(B, BaseIds)]),
    {#{rules => lists:reverse(Rules), correlations => lists:reverse(Corrs), quiet => Quiet, files => Files},
     lists:reverse(Refused)}.

%% -- matching -----------------------------------------------------------------------

-spec match(map(), map(), term()) -> {[binary()], [{map(), map()}], [{atom(), map()}], term()}.
match(#{rules := Rs, correlations := Cs, quiet := Quiet}, E, CS0) ->
    {Matched, Hits, CS} =
        lists:foldl(fun(#{id := Id} = R, {M, H, CS1}) ->
                        case catch detect_sigma:match(R, E) of
                            true ->
                                H1 = case maps:is_key(Id, Quiet) of
                                    true -> H;
                                    false -> [{R, #{kind => match, event => E}} | H]
                                end,
                                {H2, CS2} = feed(Id, E, Cs, H1, CS1, 0),
                                {[Id | M], H2, CS2};
                            _ -> {M, H, CS1}
                        end
                    end, {[], [], CS0}, Rs),
    Attempts = [{K, E} || Id <- Matched, K <- [attempt_kind(Id)], K =/= none],
    {lists:reverse(Matched), lists:reverse(Hits), Attempts, CS}.

%% A rule or correlation fired: every correlation that names it takes the
%% step; one that fires feeds the correlations naming it in turn.
feed(_Id, _E, _Cs, H, CS, Depth) when Depth >= 3 -> {H, CS};
feed(Id, E, Cs, H0, CS0, Depth) ->
    lists:foldl(fun(#{rules := Bs, id := CId} = C, {H, CS}) ->
                    case lists:member(Id, Bs) of
                        true ->
                            case detect_correlate:hit(C, Id, E, CS) of
                                {none, CS1} -> {H, CS1};
                                {#{events := Evs} = F, CS1} ->
                                    Last = case Evs of [] -> E; _ -> lists:last(Evs) end,
                                    feed(CId, Last, Cs, [{C, F#{kind => correlation}} | H], CS1, Depth + 1)
                            end;
                        false -> {H, CS}
                    end
                end, {H0, CS0}, Cs).

%% The base rules whose matches are attack attempts, for detect_campaign.
-spec attempt_kind(binary()) -> ssh | web | vpn | scan | mail | weblogin | none.
attempt_kind(<<"antodon-r0-ssh-failed-logon">>) -> ssh;
attempt_kind(<<"antodon-perimeter-web-probe">>) -> web;
attempt_kind(<<"antodon-perimeter-vpn-bad-handshake">>) -> vpn;
attempt_kind(<<"antodon-perimeter-firewall-drop">>) -> scan;
attempt_kind(<<"antodon-perimeter-mail-auth-failure">>) -> mail;
attempt_kind(<<"antodon-perimeter-web-login-failure">>) -> weblogin;
attempt_kind(_) -> none.

%% -- loading ------------------------------------------------------------------------

names(Rules) ->
    maps:from_list(lists:append([[{Id, Id} | [{N, Id} || N <- [maps:get(name, R, null)], is_binary(N)]]
                                 || #{id := Id} = R <- Rules])).

correlations(Pending, Known, Done, Refused) ->
    {Compiled, Left} = lists:foldl(
        fun({F, Raw} = P, {Cs, L}) ->
            case lists:all(fun(R) -> maps:is_key(R, Known) end, refs(Raw)) of
                true ->
                    case detect_correlate:compile(Raw, Known, detect_sigma:mapping()) of
                        {ok, C} -> {[C#{file => F} | Cs], L};
                        {error, Why} -> {Cs, [{error, F, Raw, Why} | L]}
                    end;
                false -> {Cs, [P | L]}
            end
        end, {[], []}, Pending),
    Errors = [#{file => F, id => raw_id(Raw), reason => Why} || {error, F, Raw, Why} <- Left],
    Waiting = lists:reverse([P || {_, _} = P <- Left]),
    case Compiled of
        [] ->
            %% nothing more resolves: what still waits names a missing rule
            Missing = [begin
                           {error, Why} = detect_correlate:compile(Raw, Known, detect_sigma:mapping()),
                           #{file => F, id => raw_id(Raw), reason => Why}
                       end || {F, Raw} <- Waiting],
            {lists:reverse(Done), lists:reverse(Missing ++ Errors) ++ Refused};
        _ ->
            Known1 = maps:merge(Known, names(Compiled)),
            correlations(Waiting, Known1, Compiled ++ Done, lists:reverse(Errors) ++ Refused)
    end.

refs(#{<<"correlation">> := #{<<"rules">> := Rs}}) when is_list(Rs) -> [R || R <- Rs, is_binary(R)];
refs(_) -> [].

raw_id(#{<<"id">> := I}) when is_binary(I) -> I;
raw_id(_) -> null.

load_file(File, {Rules, Corrs, Refused}) ->
    F = list_to_binary(File),
    case file:read_file(File) of
        {ok, Bin} ->
            try json:decode(Bin) of
                L when is_list(L) -> lists:foldl(fun(R, Acc) -> add(F, R, Acc) end, {Rules, Corrs, Refused}, L);
                M -> add(F, M, {Rules, Corrs, Refused})
            catch _:_ ->
                {Rules, Corrs, [#{file => F, id => null, reason => <<"not valid JSON">>} | Refused]}
            end;
        {error, Why} ->
            {Rules, Corrs, [#{file => F, id => null, reason => iolist_to_binary(io_lib:format("~0p", [Why]))} | Refused]}
    end.

add(F, #{<<"correlation">> := _} = Raw, {Rules, Corrs, Refused}) ->
    {Rules, [{F, Raw} | Corrs], Refused};
add(F, Raw, {Rules, Corrs, Refused}) ->
    {R1, Ref1} = add_rule(F, Raw, {Rules, Refused}),
    {R1, Corrs, Ref1}.

add_rule(F, Raw, {Rules, Refused}) ->
    Id = case Raw of #{<<"id">> := I} when is_binary(I) -> I; _ -> null end,
    case detect_sigma:compile(Raw) of
        {ok, #{id := RId} = R} ->
            case lists:any(fun(#{id := X}) -> X =:= RId end, Rules) of
                true -> {Rules, [#{file => F, id => RId, reason => <<"duplicate id">>} | Refused]};
                false -> {[R#{file => F} | Rules], Refused}
            end;
        {error, Why} ->
            {Rules, [#{file => F, id => Id, reason => Why} | Refused]}
    end.

