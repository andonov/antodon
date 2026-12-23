%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% fleet_owner.erl — an eAgent owner for each critical asset
%% (docs/design/ese-system-protection.md, step 5; docs/fleet.md).
%%
%% An asset marked "critical": true in the graph gets an instance on the
%% controller, asset-<name>: the owner's (the node's own os-linux owner),
%% depending on the critical assets it depends on. Every round (fleet_ctl):
%%
%%   signals   what concerns the asset (signals/4, pure): its host's high
%%             and critical findings and its configuration's drift (its
%%             report), unexpected connections to or from it, its being
%%             weaker than its tier, and a dependency in an incident (a
%%             critical finding or an unexpected connection on an asset it
%%             depends on: the dependents' alert level raised)
%%   raised    each new signal once on the asset's instance, cleared when it
%%             is gone (the owner's Messenger chat hears of it: notify_for)
%%   judged    the asset's agent gets the new signals and its place in the
%%             graph, says what it makes of them, and may propose an action
%%             with the asset_action tool: an approval of kind fleet that
%%             waits for the owner
%%   acted     approved, the controller carries it out (approved/2): hold or
%%             release an asset or a tier, block or unblock an address on
%%             every member (each member's own policy and guard decide)
-module(fleet_owner).

-export([instance/1, asset_of_instance/1, signals/4, ensure/2, prompt/3, propose/3]).
-export([approved/1, approved/2, rejected/1]).

-define(ACTIONS, [<<"hold">>, <<"release">>, <<"block_everywhere">>, <<"unblock_everywhere">>]).

instance(Name) -> <<"asset-", Name/binary>>.

asset_of_instance(<<"asset-", Name/binary>>) -> Name;
asset_of_instance(_) -> undefined.

%% -- the signals (pure) ------------------------------------------------------------------------

%% Reports: #{Member => JSON report}; Lateral: [#{from, to, port, ...}] (the
%% unexpected connections); Outliers: [#{host, key, ...}]. -> #{Asset => #{Key => Signal}},
%% Signal = #{key, severity, title, detail}, for each critical asset.
-spec signals(map(), map(), list(), list()) -> map().
signals(#{assets := As} = G, Reports, Lateral, Outliers) ->
    Own = maps:from_list([{N, own(N, Reports, Lateral, Outliers)} || #{name := N} <- As]),
    maps:from_list([{N, maps:merge(maps:get(N, Own), dependency(N, G, Own))}
                    || #{name := N, critical := true} <- As]).

own(N, Reports, Lateral, Outliers) ->
    Rep = maps:get(N, Reports, #{}),
    Fs = [sig(<<"finding:", K/binary>>, S, T, iolist_to_binary([<<"On ">>, N, <<" (">>, I, <<"): ">>, T]))
          || #{<<"key">> := K, <<"severity_id">> := S, <<"title">> := T} = F <- list(<<"findings">>, Rep),
             I <- [maps:get(<<"instance">>, F, <<"?">>)], is_integer(S), S >= 4],
    Ds = [sig(<<"drift:", K/binary>>, S, T, iolist_to_binary([N, <<"'s configuration: ">>, T]))
          || #{<<"key">> := K, <<"severity">> := S, <<"title">> := T} <- list(<<"drift">>, Rep), S >= 3],
    Ls = [sig(iolist_to_binary([<<"lateral:">>, F, $>, To, $:, port(P)]), 4,
              iolist_to_binary([<<"Unexpected connection: ">>, F, <<" to ">>, To, <<" port ">>, port(P)]),
              iolist_to_binary([<<"The graph does not let ">>, F, <<" connect to ">>, To, <<" on port ">>, port(P),
                                <<": lateral movement from a compromised host looks like this.">>]))
          || #{from := F, to := To, port := P} <- Lateral, F =:= N orelse To =:= N],
    Os = [sig(<<"weaker:", K/binary>>, S, T, T) || #{host := H, key := K, severity := S, title := T} <- Outliers, H =:= N],
    maps:from_list([{K, X} || #{key := K} = X <- Fs ++ Ds ++ Ls ++ Os]).

%% an asset it depends on in an incident (a signal of severity 5, or an
%% unexpected connection): its own alert level is raised
dependency(N, G, Own) ->
    Deps = [D || #{name := D} <- maps:get(assets, G), D =/= N, fleet_graph:allowed_any_dep(N, D, G)],
    maps:from_list(
      [{K, sig(K, 3, iolist_to_binary([N, <<" depends on ">>, D, <<", which is in an incident">>]),
               iolist_to_binary([D, <<": ">>, lists:join(<<"; ">>, [T || #{title := T} <- Hot]),
                                 <<". What reaches ">>, D, <<" may reach ">>, N, <<" next.">>]))}
       || D <- Deps, Hot <- [[X || X = #{key := K0, severity := S} <- maps:values(maps:get(D, Own, #{})),
                                   S >= 5 orelse binary:longest_common_prefix([K0, <<"lateral:">>]) =:= 8]],
          Hot =/= [], K <- [<<"dependency:", D/binary>>]]).

sig(K, S, T, D) -> #{key => K, severity => S, title => T, detail => D}.

list(K, M) when is_map(M) -> case maps:get(K, M, []) of L when is_list(L) -> L; _ -> [] end;
list(_, _) -> [].

port(P) when is_integer(P) -> integer_to_binary(P);
port(_) -> <<"?">>.

%% -- the instances ------------------------------------------------------------------------------

%% Each critical asset's instance exists (made, or its dependencies updated).
%% Owner: the node's os-linux owner. Returns the critical asset names.
-spec ensure(map(), fun((map()) -> term())) -> [binary()].
ensure(#{assets := As} = G, Put) ->
    Owner = case catch device_profiles:get_profile(<<"os-linux">>) of
        {ok, #{<<"owner">> := O}} -> O;
        _ -> #{<<"name">> => <<"owner">>}
    end,
    Critical = [N || #{name := N, critical := true} <- As],
    [Put(#{<<"id">> => instance(N), <<"name">> => <<N/binary, " (critical asset)">>, <<"kind">> => <<"asset">>,
           <<"owner">> => Owner,
           <<"description">> => iolist_to_binary(
               [<<"The owner of the critical asset ">>, N,
                case T of null -> <<>>; _ -> [<<" (tier ">>, T, <<")">>] end,
                <<" in Antodon's fleet. It judges what concerns it (findings and configuration drift on its host, "
                  "unexpected connections, a dependency in an incident) and may propose an action with asset_action "
                  "(hold or release an asset or a tier, block or unblock an address everywhere); every action waits for "
                  "the owner's approval.">>]),
           <<"depends_on">> => [instance(D) || D <- Critical, D =/= N, fleet_graph:allowed_any_dep(N, D, G)]})
     || #{name := N, critical := true} = A <- As, T <- [maps:get(tier, A, null)]],
    Critical.

%% What the asset's agent is asked: the new signals, its place in the graph.
-spec prompt(binary(), [map()], map()) -> binary().
prompt(N, New, G) ->
    Deps = [D || #{name := D} <- maps:get(assets, G), D =/= N, fleet_graph:allowed_any_dep(N, D, G)],
    iolist_to_binary(
      [<<"You own the critical asset ">>, N, <<". New since the last look:\n">>,
       [[<<"- ">>, T, <<" (severity ">>, integer_to_binary(S), <<"): ">>, D, <<"\n">>]
        || #{title := T, severity := S, detail := D} <- New],
       <<"\nIt depends on: ">>, join(Deps), <<". Depending on it: ">>, join(fleet_graph:dependents(N, G)), <<".\n\n">>,
       <<"Say in a few sentences, for the owner, what this means for ">>, N,
       <<" and what to do. If an action is needed now, propose it with asset_action (hold or release an asset or a "
         "tier, block_everywhere or unblock_everywhere an address); it waits for the owner's approval. Do not propose "
         "anything the signals do not support.">>]).

join([]) -> <<"nothing">>;
join(L) -> lists:join(<<", ">>, L).

%% -- the asset agent's proposals ------------------------------------------------------------------

%% From the asset_action tool: an approval of kind fleet, waiting for the owner.
-spec propose(binary(), map(), fun((map()) -> term())) -> {ok, map()} | {error, binary()}.
propose(Inst, Args, Request) ->
    case {asset_of_instance(Inst), maps:get(<<"action">>, Args, null)} of
        {undefined, _} -> {error, <<"asset_action is for a critical asset's owner">>};
        {_, A} when not is_binary(A) -> {error, <<"action: hold, release, block_everywhere or unblock_everywhere">>};
        {Name, A} ->
            case lists:member(A, ?ACTIONS) andalso params(A, Name, Args) of
                false -> {error, <<"action: hold, release, block_everywhere or unblock_everywhere">>};
                {error, _} = E -> E;
                {ok, P} ->
                    Reason = case maps:get(<<"reason">>, Args, null) of R when is_binary(R) -> R; _ -> null end,
                    Summary = iolist_to_binary([summary(A, P), case Reason of null -> <<>>; _ -> [<<" — "/utf8>>, Reason] end]),
                    case Request(#{instance => Inst, kind => fleet, summary => Summary,
                                   action => #{<<"name">> => A, <<"params">> => P, <<"instance">> => Inst,
                                               <<"reason">> => Reason}}) of
                        {ok, #{id := Id}} -> {ok, #{<<"status">> => <<"waiting for the owner's approval">>, <<"approval">> => Id}};
                        {error, E} -> {error, iolist_to_binary(io_lib:format("cannot queue the approval: ~0p", [E]))}
                    end
            end
    end.

params(A, Name, Args) when A =:= <<"hold">>; A =:= <<"release">> ->
    {ok, #{<<"target">> => case maps:get(<<"target">>, Args, null) of T when is_binary(T), T =/= <<>> -> T; _ -> Name end}};
params(A, _, Args) ->
    case maps:get(<<"ip">>, Args, null) of
        Ip when is_binary(Ip) ->
            case inet:parse_address(binary_to_list(Ip)) of
                {ok, _} ->
                    H = case maps:get(<<"hours">>, Args, 24) of X when is_integer(X), X >= 1, X =< 720 -> X; _ -> 24 end,
                    {ok, case A of <<"block_everywhere">> -> #{<<"ip">> => Ip, <<"hours">> => H}; _ -> #{<<"ip">> => Ip} end};
                _ -> {error, <<"not an address: ", Ip/binary>>}
            end;
        _ -> {error, <<"ip: the address to block or unblock">>}
    end.

summary(<<"hold">>, #{<<"target">> := T}) -> <<"Hold ", T/binary, " (its automatic actions wait for you)">>;
summary(<<"release">>, #{<<"target">> := T}) -> <<"Release ", T/binary>>;
summary(<<"block_everywhere">>, #{<<"ip">> := Ip, <<"hours">> := H}) ->
    iolist_to_binary([<<"Block ">>, Ip, <<" on every host for ">>, integer_to_binary(H), <<" h">>]);
summary(<<"unblock_everywhere">>, #{<<"ip">> := Ip}) -> <<"Unblock ", Ip/binary, " on every host">>.

%% -- the owner approved (eagent_approvals, kind fleet) -----------------------------------------------

approved(Action) -> approved(Action, #{}).

approved(#{<<"name">> := A, <<"params">> := P} = Action, Approval) ->
    By = case maps:get(decided_by, Approval, null) of B when is_binary(B) -> B; _ -> <<"owner">> end,
    Reason = maps:get(<<"reason">>, Action, null),
    case whereis(fleet_ctl) of
        undefined -> {error, <<"no fleet controller on this node">>};
        _ ->
            R = case A of
                <<"hold">> -> fleet_ctl:hold(maps:get(<<"target">>, P), true, By, Reason);
                <<"release">> -> fleet_ctl:hold(maps:get(<<"target">>, P), false, By, Reason);
                <<"block_everywhere">> -> fleet_ctl:everywhere(block, maps:get(<<"ip">>, P), maps:get(<<"hours">>, P, 24), Reason);
                <<"unblock_everywhere">> -> fleet_ctl:everywhere(unblock, maps:get(<<"ip">>, P), 0, Reason)
            end,
            _ = catch audit_log:append(By, <<"fleet.owner_action">>, maps:get(<<"instance">>, Action, null),
                                       #{action => A, params => P, result => element(1, R)}),
            R
    end;
approved(_, _) -> {error, <<"not a fleet action">>}.

rejected(_) -> ok.
