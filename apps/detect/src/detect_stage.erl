%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% detect_stage.erl — a detection rule's stage, for rolling a rule out
%% (docs/design/ese-system-protection.md, step 3: procedures):
%%
%%   shadow   the rule matches as usual, but raises no finding and asks for
%%            no block: it only records what it would have done (the
%%            addresses, how often, when), the evidence for promoting it
%%   active   as any rule: findings, and its response where the policy allows
%%
%% A rule's stage is its "x-antodon-stage" (default active), unless the owner
%% (or the fleet controller, rolling a rule out over hosts: canary first) set
%% one: kept in detect_stage.term next to respond's state, so it survives
%% restarts, and audited.
%%
%% The evidence per rule (status/0): hits, distinct addresses (the 200 most
%% recent kept), the addresses a proxy's, and at status time how many of its
%% addresses active detection blocked anyway (the helper's blocks): a shadow
%% rule whose addresses are blocked by the others finds attackers; one whose
%% addresses nobody else blocks is either earlier, or wrong, and the owner
%% looks at the list before promoting it.
-module(detect_stage).
-behaviour(gen_server).

-export([start_link/0, start_link/1, stage/1, set/3, record/2, status/0, stages/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(KEEP, 200).

start_link() -> start_link(#{}).
start_link(Opts) -> gen_server:start_link({local, ?MODULE}, ?MODULE, Opts, []).

%% The rule's stage now (Rule: the compiled rule, with raw or stage). Cheap:
%% the overrides are in a persistent_term.
-spec stage(map()) -> shadow | active.
stage(#{id := Id} = Rule) ->
    case maps:find(Id, persistent_term:get({?MODULE, overrides}, #{})) of
        {ok, S} -> S;
        error -> default(Rule)
    end.

default(#{stage := S}) -> S;
default(_) -> active.

%% Set a rule's stage (By: who; the audit log keeps it). A rule id that is not
%% loaded is refused.
-spec set(binary(), shadow | active | default, binary() | null) -> {ok, map()} | {error, binary()}.
set(Id, Stage, By) -> gen_server:call(?MODULE, {set, Id, Stage, By}).

%% A shadow rule's hit: what it would have done.
-spec record(map(), map()) -> ok.
record(#{id := Id}, Hit) ->
    case whereis(?MODULE) of
        undefined -> ok;
        _ -> gen_server:cast(?MODULE, {hit, Id, detect_findings:source_ip(Hit), erlang:system_time(millisecond)})
    end.

%% Every rule's stage and its shadow evidence.
-spec status() -> [map()].
status() -> gen_server:call(?MODULE, status, 30_000).

%% #{RuleId => Stage} for the rules not active (for the fleet's reports).
-spec stages() -> #{binary() => shadow}.
stages() ->
    maps:from_list([{Id, S} || #{id := Id} = R <- rules(), S <- [stage(R)], S =/= active]).

%% -- gen_server ----------------------------------------------------------------------

init(Opts) ->
    File = case maps:get(dir, Opts, respond:state_dir()) of
        undefined -> undefined;
        Dir -> filename:join(Dir, "detect_stage.term")
    end,
    Saved = case File =/= undefined andalso file:consult(File) of
        {ok, [#{} = M]} -> M;
        _ -> #{}
    end,
    Overrides = maps:filter(fun(K, V) -> is_binary(K) andalso (V =:= shadow orelse V =:= active) end,
                            maps:get(overrides, Saved, #{})),
    persistent_term:put({?MODULE, overrides}, Overrides),
    {ok, #{file => File, overrides => Overrides, evidence => maps:get(evidence, Saved, #{}),
           blocked => maps:get(blocked, Opts, fun blocked/0), rules => maps:get(rules, Opts, fun rules/0)}}.

handle_call({set, Id, Stage, By}, _From, #{overrides := O, rules := Rules} = S) ->
    case lists:member(Id, [RId || #{id := RId} <- Rules()]) of
        false -> {reply, {error, <<"no such rule: ", Id/binary>>}, S};
        true ->
            O1 = case Stage of default -> maps:remove(Id, O); _ -> O#{Id => Stage} end,
            persistent_term:put({?MODULE, overrides}, O1),
            _ = catch audit_log:append(By, <<"rule.stage">>, Id, #{stage => Stage}),
            logger:notice("[detect_stage] ~s: ~s (by ~s)", [Id, Stage, case By of null -> <<"-">>; _ -> By end]),
            S1 = save(S#{overrides := O1}),
            {reply, {ok, one(Id, S1, #{})}, S1}
    end;
handle_call(status, _From, #{evidence := Ev, blocked := Blocked, rules := Rules} = S) ->
    B = Blocked(),
    Ids = lists:usort([Id || #{id := Id} <- Rules()] ++ maps:keys(Ev)),
    {reply, [one(Id, S, B) || Id <- Ids], S}.

handle_cast({hit, Id, Ip, Now}, #{evidence := Ev} = S) ->
    E = maps:get(Id, Ev, #{hits => 0, first => Now, addresses => #{}}),
    As0 = maps:get(addresses, E),
    As = case Ip of
        undefined -> As0;
        _ -> {N0, _} = maps:get(Ip, As0, {0, Now}), cap(As0#{Ip => {N0 + 1, Now}})
    end,
    S1 = S#{evidence := Ev#{Id => E#{hits := maps:get(hits, E) + 1, last => Now, addresses := As}}},
    %% saved now and then, not on every hit
    {noreply, case maps:get(hits, E) rem 20 of 0 -> save(S1); _ -> S1 end}.

handle_info(_Msg, S) -> {noreply, S}.
terminate(_Reason, S) -> _ = save(S), ok.
code_change(_Old, S, _Extra) -> {ok, S}.

%% -- helpers ---------------------------------------------------------------------------

one(Id, #{overrides := O, evidence := Ev, rules := Rules}, Blocked) ->
    Rule = case [R || #{id := RId} = R <- Rules(), RId =:= Id] of [R | _] -> R; [] -> #{id => Id} end,
    E = maps:get(Id, Ev, #{hits => 0, addresses => #{}}),
    As = maps:get(addresses, E),
    Ips = maps:keys(As),
    #{id => Id, title => maps:get(title, Rule, null), stage => stage(Rule), default => default(Rule),
      set_by_owner => maps:is_key(Id, O),
      shadow => #{hits => maps:get(hits, E), first => maps:get(first, E, null), last => maps:get(last, E, null),
                  addresses => length(Ips),
                  blocked_by_others => length([Ip || Ip <- Ips, maps:is_key(Ip, Blocked)]),
                  proxies => length([Ip || Ip <- Ips, catch detect_proxies:is_proxy(Ip) =:= true]),
                  recent => [#{ip => Ip, hits => N, last => L, blocked_by_others => maps:is_key(Ip, Blocked)}
                             || {Ip, {N, L}} <- lists:sublist(newest(As), 50)]}}.

newest(As) -> lists:sort(fun({_, {_, A}}, {_, {_, B}}) -> A >= B end, maps:to_list(As)).

cap(As) when map_size(As) =< ?KEEP -> As;
cap(As) -> maps:from_list(lists:sublist(newest(As), ?KEEP)).

rules() ->
    case catch detect_rules:rules() of
        Rs when is_list(Rs) -> Rs;
        _ -> []
    end.

blocked() ->
    case catch respond_helper:firewall_state() of
        {ok, #{<<"blocks">> := Bs}} -> maps:from_list([{Ip, true} || #{<<"ip">> := Ip} <- Bs]);
        _ -> #{}
    end.

save(#{file := undefined} = S) -> S;
save(#{file := File, overrides := O, evidence := Ev} = S) ->
    Tmp = File ++ ".tmp",
    case filelib:ensure_dir(File) =:= ok andalso file:write_file(Tmp, unicode:characters_to_binary(
                                                  io_lib:format("%% -*- coding: utf-8 -*-~n~0tp.~n", [#{overrides => O, evidence => Ev}]))) =:= ok
             andalso file:rename(Tmp, File) of
        ok -> ok;
        Err -> logger:error("[detect_stage] cannot save ~s: ~0p", [File, Err])
    end,
    S.
