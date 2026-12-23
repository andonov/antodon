%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% detect_rules.erl — the loaded Sigma rules, run against every stored
%% event (spec FR-DE-03).
%%
%% Rules: every *.json file in the app's priv/rules (shipped with the
%% package in R0; signed bundles from R1) and in the directories of the
%% detect app env rule_dirs. A file holds one rule or a list of rules. A
%% rule detect_sigma cannot compile is refused, with its file and reason
%% (status/0), never half-loaded; a duplicate id keeps the first.
%%
%% Correlation rules (detect_correlate) load in a second pass, once the
%% base rules they name are known; base rules a correlation uses (and does
%% not let generate) raise nothing alone, their hits only feed it.
%%
%% Each hit is counted per rule, the last max_hits (1000) kept
%% (recent_hits/1), and handed to the app env on_hit {M, F} (findings, R0
%% W5.5) as M:F(Rule, Hit), Hit = #{kind := match, event} for a rule, or
%% #{kind := correlation, group, count, first, last, events} for a
%% correlation.
-module(detect_rules).
-behaviour(gen_server).

-export([start_link/0, start_link/1, events/1, reload/0, status/0, rules/0, recent_hits/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

start_link() -> start_link(#{}).
start_link(Opts) -> gen_server:start_link({local, ?MODULE}, ?MODULE, Opts, []).

-spec events([map()]) -> ok.
events(Events) -> gen_server:cast(?MODULE, {events, Events}).

-spec reload() -> map().
reload() -> gen_server:call(?MODULE, reload, 60_000).

-spec status() -> map().
status() -> gen_server:call(?MODULE, status).

-spec rules() -> [map()].
rules() -> gen_server:call(?MODULE, rules).

-spec recent_hits(pos_integer()) -> [map()].
recent_hits(N) -> gen_server:call(?MODULE, {recent_hits, N}).

%% -- gen_server -------------------------------------------------------------------

init(Opts) ->
    %% the shipped rules, the owner's own (/etc/antodon/rules.d), and the app env's
    Dirs = maps:get(dirs, Opts, [filename:join(code:priv_dir(detect), "rules"),
                                 application:get_env(detect, owner_rule_dir, "/etc/antodon/rules.d")
                                 | application:get_env(detect, rule_dirs, [])]),
    erlang:send_after(60_000, self(), prune),
    S0 = #{dirs => Dirs, rules => [], correlations => [], quiet => #{}, corr_state => detect_correlate:new_state(),
           refused => [], hits => #{}, recent => queue:new(), recent_n => 0,
           max_hits => maps:get(max_hits, Opts, application:get_env(detect, max_hits, 1000)),
           on_hit => maps:get(on_hit, Opts, application:get_env(detect, on_hit, none)), replay => false},
    %% after a restart: the correlations' state again, from the stored events
    case maps:get(warm, Opts, true) of
        true -> self() ! warm;
        false -> ok
    end,
    {ok, load(S0)}.

handle_call(reload, _From, S) ->
    S1 = load(S),
    {reply, summary(S1), S1};
handle_call(status, _From, S) ->
    {reply, summary(S), S};
handle_call(rules, _From, #{rules := Rs, correlations := Cs, quiet := Q} = S) ->
    {reply, [(maps:with([id, title, level, tags, description, stage], R))#{kind => rule, quiet => maps:is_key(Id, Q)}
             || #{id := Id} = R <- Rs]
            ++ [(maps:with([id, title, level, tags, description, type, rules, stage], C))#{kind => correlation} || C <- Cs], S};
handle_call({recent_hits, N}, _From, #{recent := Q} = S) ->
    L = queue:to_list(Q),
    {reply, lists:nthtail(max(0, length(L) - N), L), S}.

handle_cast({events, Events}, S) ->
    {noreply, lists:foldl(fun match_event/2, S, Events)};
handle_cast(_Msg, S) ->
    {noreply, S}.

%% Correlations count in memory: after a restart they would start empty, and
%% an attacker would get a fresh count each time (found in the lab). So the
%% events of the longest correlation span are read back from the store, oldest
%% first, and fed through the rules with no hit raised (those findings were
%% raised before); live events go on from there. The collector resumes after
%% the last delivered entry (journald cursor), so nothing is counted twice.
handle_info(warm, #{correlations := Cs} = S) ->
    Span = lists:max([0 | [Sp || #{span := Sp} <- Cs]]),
    Now = erlang:system_time(millisecond),
    Events = case Span > 0 andalso whereis(evstore_writer) =/= undefined andalso
                  catch evstore:query(#{from => Now - Span, to => Now + 60_000}, #{limit => 10_000, order => asc}) of
        {ok, #{events := Es}} -> [E || #{event := E} <- Es];
        _ -> []
    end,
    S1 = lists:foldl(fun match_event/2, S#{replay := true}, Events),
    Events =:= [] orelse logger:notice("[detect_rules] ~b stored event(s) of the last ~b min replayed into the correlations",
                                       [length(Events), Span div 60_000]),
    {noreply, S1#{replay := false}};
handle_info(prune, #{corr_state := CS} = S) ->
    erlang:send_after(60_000, self(), prune),
    {noreply, S#{corr_state := detect_correlate:prune(CS, erlang:system_time(millisecond))}};
handle_info(_Msg, S) -> {noreply, S}.
terminate(_Reason, _S) -> ok.
code_change(_Old, S, _Extra) -> {ok, S}.

%% -- Loading ------------------------------------------------------------------

load(#{dirs := Dirs} = S) ->
    {#{rules := Rules, correlations := Corrs, quiet := Quiet, files := Files}, Refused} = detect_engine:load(Dirs),
    [logger:warning("[detect_rules] refused ~s (~s): ~s", [Id, F, Why]) || #{file := F, id := Id, reason := Why} <- Refused],
    logger:info("[detect_rules] ~b rule(s), ~b correlation(s) loaded, ~b refused",
                [length(Rules), length(Corrs), length(Refused)]),
    _ = audit_log:append(<<"antodon">>, <<"detection.rules_loaded">>, null,
                         #{files => detect:file_hashes(Files), rules => length(Rules),
                           correlations => length(Corrs), refused => length(Refused)}),
    S#{rules := Rules, correlations := Corrs, quiet := Quiet,
       corr_state := detect_correlate:new_state(), refused := Refused}.

summary(#{rules := Rs, correlations := Cs, refused := Ref, hits := H, dirs := D}) ->
    #{rules => length(Rs), correlations => length(Cs), refused => Ref, hits => H,
      dirs => [list_to_binary(X) || X <- D]}.

%% -- Matching -----------------------------------------------------------------

%% One event through the engine (detect_engine:match/3): the base rules it
%% matched counted, the hits raised (none in a replay), its attack attempts
%% to the coordinated-attack detector (a replay's too: they fill its windows).
match_event(E, #{rules := Rs, correlations := Cs, quiet := Q, corr_state := CS} = S) ->
    {Matched, Hits, Attempts, CS1} = detect_engine:match(#{rules => Rs, correlations => Cs, quiet => Q}, E, CS),
    S1 = lists:foldl(fun(Id, Acc) -> case maps:is_key(Id, Q) of true -> count(Id, Acc); false -> Acc end end,
                     S#{corr_state := CS1}, Matched),
    [detect_campaign:observe(K, Ev, maps:get(replay, S, false)) || {K, Ev} <- Attempts],
    [detect_actors:observe(K, Ev, maps:get(replay, S, false)) || {K, Ev} <- Attempts],
    ok = detect_flows:observe(E),
    lists:foldl(fun({R, H}, Acc) -> hit(R, H, Acc) end, S1, Hits).

count(Id, #{hits := H} = S) ->
    S#{hits := maps:update_with(Id, fun(X) -> X + 1 end, 1, H)}.

hit(_R, _Hit, #{replay := true} = S) ->
    S;                                                  %% replaying stored events: no hit
hit(#{id := Id} = R, Hit0, #{hits := H, recent := Q, recent_n := N, max_hits := Max, on_hit := On} = S) ->
    Hit = Hit0#{rule => Id, title => maps:get(title, R), level => maps:get(level, R),
                at => erlang:system_time(millisecond)},
    {Q1, N1} = case N >= Max of
        true -> {queue:in(Hit, queue:drop(Q)), N};
        false -> {queue:in(Hit, Q), N + 1}
    end,
    case On of
        {M, F} -> catch M:F(R, Hit);
        none -> ok
    end,
    S#{hits := maps:update_with(Id, fun(X) -> X + 1 end, 1, H), recent := Q1, recent_n := N1}.
