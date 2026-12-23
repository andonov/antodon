%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% fleet_ctl.erl — the fleet controller: every every_s (30) it asks each
%% member host for its report (GET /api/v1/system/report: its attackers of
%% the last hour, what it blocked), puts them together and decides (fleet:
%% decide/2). Off without members (fleet app env members).
%%
%%   mode shadow (default)  it only records what it would do (status/0, GET
%%                          /api/v1/fleet): to see it on real traffic first
%%   mode act               it sends each goal to the hosts that have not
%%                          blocked the address yet (POST /api/v1/system/goal):
%%                          each host decides with its own policy, guard,
%%                          never-block list, proxies and lock-out protection
%%
%% Rolling a detection rule out (rollout/4, POST /api/v1/fleet/rollout; the
%% owner's call is the approval of each step, audited):
%%
%%   shadow   on every member: it only records what it would have done
%%   canary   active on the members named, shadow on the others
%%   active   on every member
%%
%% Each member's stage is set through its own API (POST /api/v1/rules/stage);
%% the members' reports carry each rule's shadow evidence (hits, addresses,
%% how many of them blocked by the other rules anyway), shown per rollout in
%% status/0 for deciding the next step.
%%
%% The system's graph (fleet_graph; graph_file, /etc/antodon/fleet/graph.json,
%% read every round; none: these checks are off):
%%
%%   lateral movement  a connection the members saw (an internal login, a new
%%                     outbound connection) between two assets the graph does
%%                     not allow: a finding on the controller's firewall
%%                     component, once per (from, to, port)
%%   blast radius      a goal on an address of an asset others depend on is
%%                     not sent: it waits for the owner (the decision says who
%%                     depends on it)
%%   suggest           GET /api/v1/fleet/graph: the dependencies seen, for the
%%                     owner to review and save
%%   weakest member    each tier's members compared on what should be alike
%%                     (SSH's settings, automatic updates, the kernel's network
%%                     settings: the members' posture, fleet:outliers/2): one
%%                     weaker than its tier's majority is a finding
%%                     (fleet:posture:<host>:<fact>), cleared once it is not
%%
%% Holding an asset or a tier (hold/4, POST /api/v1/fleet/hold, release):
%% each member that is that asset, or of that tier, is held whole (its
%% guard's "*": automatic actions wait for its owner; theirs run). The
%% answer names the assets that depend on them (the graph): their automation
%% is unchanged, but they are what an incident on the held ones reaches.
%%
%% A member: #{name, url (its API, e.g. "https://10.0.1.1:9440"), token_file
%% (its operator token, readable by this node's user)}. A member that does
%% not answer is marked down; its last report counts until it is an hour old.
%% Each goal is sent once per host; a refusal (never-block, a proxy, a live
%% session) is recorded and not repeated.
-module(fleet_ctl).
-behaviour(gen_server).

-export([start_link/0, start_link/1, status/0, poll/0, rollout/4, graph/0, hold/4, everywhere/4]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(KEEP, 200).
-define(STALE_MS, 3_600_000).
-define(GOAL_TTL_S, 86_400).

start_link() -> start_link(#{}).
start_link(Opts) -> gen_server:start_link({local, ?MODULE}, ?MODULE, Opts, []).

-spec status() -> map().
status() -> gen_server:call(?MODULE, status, 30_000).

%% A rollout step for a rule over the members (Canary: member names, for canary).
-spec rollout(binary(), shadow | canary | active, [binary()], binary() | null) -> {ok, map()} | {error, binary()}.
rollout(Rule, Step, Canary, By) -> gen_server:call(?MODULE, {rollout, Rule, Step, Canary, By}, 120_000).

%% Hold (true) or release (false) Target: an asset (a member's name) or a tier.
-spec hold(binary(), boolean(), binary() | null, binary() | null) -> {ok, map()} | {error, binary()}.
hold(Target, On, By, Reason) -> gen_server:call(?MODULE, {hold, Target, On, By, Reason}, 120_000).

%% Block (for Hours) or unblock Ip on every member (an approved owner's
%% action: each member's own policy and guard decide a block, as a goal).
-spec everywhere(block | unblock, binary(), integer(), binary() | null) -> {ok, map()}.
everywhere(What, Ip, Hours, Reason) -> gen_server:call(?MODULE, {everywhere, What, Ip, Hours, Reason}, 120_000).

%% The graph in use, its problems, and the dependencies the members' flows suggest.
-spec graph() -> map().
graph() -> gen_server:call(?MODULE, graph, 30_000).

%% Poll now (tests, the API): the decisions.
-spec poll() -> map().
poll() -> gen_server:call(?MODULE, poll, 120_000).

init(Opts) ->
    Get = fun(K, D) -> maps:get(K, Opts, application:get_env(fleet, K, D)) end,
    S = #{members => Get(members, []), mode => Get(mode, shadow), every_s => Get(every_s, 30),
          fetch => maps:get(fetch, Opts, fun fetch/3), send => maps:get(send, Opts, fun send/4),
          set_stage => maps:get(set_stage, Opts, fun set_stage/3),
          set_hold => maps:get(set_hold, Opts, fun set_hold/4), holds => #{},
          unblock => maps:get(unblock, Opts, fun unblock/2),
          put_profile => maps:get(put_profile, Opts, fun put_profile/1),
          analyse => maps:get(analyse, Opts, fun analyse/3),
          owners => #{}, critical => [],
          graph_src => maps:get(graph, Opts, {file, Get(graph_file, "/etc/antodon/fleet/graph.json")}),
          graph => none, graph_error => null, lateral => #{}, unmapped => [], outliers => #{},
          raise => maps:get(raise, Opts, fun raise/3), clear => maps:get(clear, Opts, fun clear/2),
          reports => #{}, state => #{}, sent => #{}, log => [], last => null, rollouts => #{}},
    _ = S =/= #{} andalso maps:get(members, S) =/= [] andalso erlang:send_after(5_000, self(), tick),
    {ok, S}.

handle_call(status, _From, S) -> {reply, public(S), S};
handle_call({everywhere, What, Ip, Hours, Reason}, _From, #{members := Ms, send := Send, unblock := Unblock} = S) ->
    Results = maps:from_list(
        [{N, result(case What of
                        block -> Send(M, Ip, Hours * 3600, case Reason of null -> <<"fleet: the owner's approval">>; R -> R end);
                        unblock -> Unblock(M, Ip)
                    end)} || #{name := N} = M <- Ms]),
    logger:notice("[fleet_ctl] ~s ~s everywhere: ~0p", [What, Ip, Results]),
    {reply, {ok, #{ip => Ip, action => What, results => Results}}, S};
handle_call({hold, Target, On, By, Reason}, _From, S0) ->
    S = load_graph(S0),
    #{members := Ms, set_hold := Set, holds := Hs} = S,
    Names = [N || #{name := N} <- Ms],
    Tiered = case maps:get(graph, S) of
        none -> [];
        #{assets := As} -> [N || #{name := N, tier := T} <- As, T =:= Target]
    end,
    case lists:usort([N || N <- Names, N =:= Target orelse lists:member(N, Tiered)]) of
        [] -> {reply, {error, <<"no member is that asset, nor of that tier: ", Target/binary>>}, S};
        Hosts ->
            Results = maps:from_list([{H, result(Set(member(H, Ms), On, By, Reason))} || H <- Hosts]),
            Deps = case maps:get(graph, S) of
                none -> [];
                G -> lists:usort([D || H <- Hosts, D <- fleet_graph:dependents(H, G), not lists:member(D, Hosts)])
            end,
            _ = catch audit_log:append(By, case On of true -> <<"fleet.hold">>; false -> <<"fleet.release">> end, Target,
                                       #{hosts => Hosts, results => Results}),
            logger:notice("[fleet_ctl] ~s ~s: ~0p", [case On of true -> "hold"; false -> "release" end, Target, Results]),
            R = #{target => Target, held => On, hosts => Hosts, results => Results, reason => Reason, by => By,
                  at => erlang:system_time(millisecond), dependents => Deps},
            {reply, {ok, R}, S#{holds := case On of true -> Hs#{Target => R}; false -> maps:remove(Target, Hs) end}}
    end;
handle_call(graph, _From, #{graph := G} = S) ->
    Flows = flows(S),
    {reply, #{graph => case G of none -> null; _ -> graph_public(G) end, error => maps:get(graph_error, S),
              suggest => case G of none -> []; _ -> fleet_graph:suggest(Flows, G) end,
              unmapped => maps:get(unmapped, S)}, S};
handle_call({rollout, Rule, Step, Canary, By}, _From, #{members := Ms, set_stage := Set, rollouts := Ro} = S) ->
    Names = [N || #{name := N} <- Ms],
    case {Step, Canary -- Names} of
        {canary, _} when Canary =:= [] -> {reply, {error, <<"a canary step names at least one member">>}, S};
        {canary, _} when length(Canary) >= length(Names) -> {reply, {error, <<"a canary leaves some members in shadow">>}, S};
        {_, [_ | _] = Unknown} -> {reply, {error, iolist_to_binary([<<"not members: ">>, lists:join(<<", ">>, Unknown)])}, S};
        _ ->
            Results = maps:from_list([{N, result(Set(M, Rule, member_stage(Step, N, Canary)))} || #{name := N} = M <- Ms]),
            _ = catch audit_log:append(By, <<"rule.rollout">>, Rule, #{step => Step, canary => Canary, results => Results}),
            logger:notice("[fleet_ctl] rollout ~s: ~s ~0p", [Rule, Step, Results]),
            R = #{rule => Rule, step => Step, canary => Canary, at => erlang:system_time(millisecond), by => By,
                  results => Results},
            {reply, {ok, R}, S#{rollouts := Ro#{Rule => R}}}
    end;
handle_call(poll, _From, S) ->
    S1 = round_(S),
    {reply, public(S1), S1}.

%% an asset's agent has judged its new signals
handle_cast({analysis, Name, Text}, #{owners := Os} = S) ->
    O = maps:get(Name, Os, #{signals => #{}, analyses => []}),
    A = #{at => erlang:system_time(millisecond), text => Text},
    {noreply, S#{owners := Os#{Name => O#{analyses := lists:sublist([A | maps:get(analyses, O)], 20)}}}};
handle_cast(_Msg, S) -> {noreply, S}.

handle_info(tick, #{every_s := E} = S) ->
    erlang:send_after(E * 1000, self(), tick),
    {noreply, try round_(S) catch C:Er:St -> logger:error("[fleet_ctl] ~0p:~0p ~0p", [C, Er, St]), S end};
handle_info(_Msg, S) -> {noreply, S}.

terminate(_Reason, _S) -> ok.
code_change(_Old, S, _Extra) -> {ok, S}.

%% -- a round ------------------------------------------------------------------------

round_(#{members := Ms, fetch := Fetch, reports := R0, state := St0} = S) ->
    Now = erlang:system_time(millisecond),
    {Reports, State} = lists:foldl(
        fun(#{name := N} = M, {R, St}) ->
            case Fetch(maps:get(url, M), token(M), "/api/v1/system/report") of
                {ok, Rep} -> {R#{N => {Now, Rep}}, St#{N => #{state => up, at => Now}}};
                {error, Why} -> {R, St#{N => (maps:get(N, St, #{}))#{state => down, error => reason(Why), at => Now}}}
            end
        end, {R0, St0}, Ms),
    Fresh = maps:filter(fun(_, {At, _}) -> At > Now - ?STALE_MS end, Reports),
    Agg = maps:fold(fun(N, {_, Rep}, A) -> fleet:merge(A, N, report(Rep)) end, fleet:new(), Fresh),
    Names = [N || #{name := N} <- Ms],
    Goals = fleet:decide(Agg, Names, Now),
    S1 = owners(weakest(lateral(load_graph(S#{reports := Fresh, state := State,
                                              last => #{at => Now, goals => length(Goals), addresses => map_size(Agg)}}), Now))),
    lists:foldl(fun(G, Acc) -> act(G, Now, Acc) end, S1, Goals).

%% -- the graph --------------------------------------------------------------------------

load_graph(#{graph_src := {file, F}} = S) ->
    case file:read_file(F) of
        {error, enoent} -> S#{graph := none, graph_error := null};
        {error, Why} -> S#{graph := none, graph_error := reason(Why)};
        {ok, B} ->
            case catch json:decode(B) of
                #{} = M -> graph_parsed(fleet_graph:parse(M), S);
                _ -> S#{graph := none, graph_error := <<"not JSON">>}
            end
    end;
load_graph(#{graph_src := M} = S) when is_map(M) -> graph_parsed(fleet_graph:parse(M), S).

graph_parsed({ok, G}, S) -> S#{graph := G, graph_error := null};
graph_parsed({error, Why}, S) ->
    logger:warning("[fleet_ctl] the graph is not used: ~s", [Why]),
    S#{graph := none, graph_error := Why}.

graph_public(#{assets := As, depends := Ds}) ->
    #{assets => [maps:with([name, tier, addresses, critical], A) || A <- As], depends => Ds}.

%% Every member's flows: [{Member, #{dir, peer, port, ...}}]
flows(#{reports := Reports}) ->
    [{N, #{dir => binary_to_atom(D), peer => P, port => maps:get(<<"port">>, F, null),
           user => maps:get(<<"user">>, F, null), last => maps:get(<<"last">>, F, 0)}}
     || {N, {_, Rep}} <- maps:to_list(Reports), is_map(Rep),
        #{<<"dir">> := D, <<"peer">> := P} = F <- maps:get(<<"flows">>, Rep, []), D =:= <<"in">> orelse D =:= <<"out">>].

lateral(#{graph := none} = S, _Now) -> S;
lateral(#{graph := G, lateral := Seen, raise := Raise} = S, Now) ->
    #{unexpected := Un, unmapped := Um} = fleet_graph:check(flows(S), G),
    New = maps:from_list([{{Fr, To, P}, E} || #{from := Fr, to := To, port := P} = E <- Un,
                                               not maps:is_key({Fr, To, P}, Seen)]),
    maps:foreach(fun({Fr, To, P}, #{peer := Peer, host := H, flow := F}) ->
                     Raise(<<"firewall">>, iolist_to_binary([<<"fleet:lateral:">>, Fr, $>, To, $:, port(P)]),
                           #{kind => finding, severity_id => 4, confidence => 70,
                             title => iolist_to_binary([<<"Unexpected connection: ">>, Fr, <<" to ">>, To, <<" port ">>, port(P)]),
                             description => iolist_to_binary(
                                 [<<"The system's graph does not let ">>, Fr, <<" connect to ">>, To, <<" on port ">>, port(P),
                                  <<", and ">>, H, <<" saw it (">>, atom_to_binary(maps:get(dir, F)), <<", peer ">>, Peer,
                                  case maps:get(user, F) of null -> <<>>; U -> [<<", user ">>, U] end,
                                  <<"). Lateral movement from a compromised host looks like this; so does a dependency ">>,
                                  <<"missing from the graph (/etc/antodon/fleet/graph.json).">>])})
                 end, New),
    S#{lateral := maps:merge(Seen, maps:map(fun(_, _) -> Now end, New)),
       lateral_seen => maps:merge(maps:get(lateral_seen, S, #{}), New),
       unmapped := lists:sublist([maps:with([host, peer, port], E) || E <- Um], 100)}.

%% The critical assets' owners (fleet_owner): their instances, their
%% signals raised once and cleared when gone, the new ones judged by the
%% asset's agent.
owners(#{graph := none} = S) -> S;
owners(#{graph := G, reports := Reports, owners := Os0, raise := Raise, clear := Clear, analyse := Analyse,
         put_profile := Put} = S) ->
    Critical = case maps:get(critical, S) =:= [N || #{name := N, critical := true} <- maps:get(assets, G)] of
        true -> maps:get(critical, S);
        false -> fleet_owner:ensure(G, Put)
    end,
    Rep = maps:map(fun(_, {_, R}) -> R end, Reports),
    Lateral = maps:values(maps:get(lateral_seen, S, #{})),
    Outliers = maps:values(maps:get(outliers, S, #{})),
    Sigs = fleet_owner:signals(G, Rep, Lateral, Outliers),
    Self = self(),
    Os = maps:map(
           fun(N, Now) ->
                   O = maps:get(N, Os0, #{signals => #{}, analyses => []}),
                   Old = maps:get(signals, O),
                   Inst = fleet_owner:instance(N),
                   New = [X || {K, X} <- maps:to_list(Now), not maps:is_key(K, Old)],
                   [Raise(Inst, <<"asset:", K/binary>>, #{kind => finding, severity_id => Sv, confidence => 80, title => T,
                                                          description => D})
                    || #{key := K, severity := Sv, title := T, detail := D} <- New],
                   [Clear(Inst, <<"asset:", K/binary>>) || K <- maps:keys(Old), not maps:is_key(K, Now)],
                   _ = New =/= [] andalso Analyse(Self, N, fleet_owner:prompt(N, New, G)),
                   O#{signals := Now}
           end, Sigs),
    S#{owners := Os, critical := Critical}.

put_profile(P) -> catch device_profiles:put_profile(P).

%% the asset's agent judges (its pipeline: the model, or a prepared answer)
analyse(Ctl, Name, Prompt) ->
    spawn(fun() ->
              Text = case catch eagent_chat:chat(fleet_owner:instance(Name), Prompt, #{requester => <<"fleet">>}) of
                  {ok, #{reply := R}} when is_binary(R) -> R;
                  Other -> iolist_to_binary(io_lib:format("no judgement: ~0p", [Other]))
              end,
              gen_server:cast(Ctl, {analysis, Name, Text})
          end).

%% Each tier's weakest members: raised once, cleared when they are not.
weakest(#{graph := none} = S) -> S;
weakest(#{graph := #{assets := As}, reports := Reports, outliers := Old, raise := Raise, clear := Clear} = S) ->
    Facts = maps:from_list([{N, P} || {N, {_, #{<<"posture">> := P}}} <- maps:to_list(Reports), is_map(P), map_size(P) > 0]),
    Tiers = maps:from_list([{N, T} || #{name := N, tier := T} <- As]),
    New = maps:from_list([{iolist_to_binary([<<"fleet:posture:">>, H, $:, K]), O}
                          || #{host := H, key := K} = O <- fleet:outliers(Facts, Tiers)]),
    maps:foreach(fun(Key, #{component := C, title := T, severity := Sev, host := H, key := K, value := V, usual := U, tier := Tier}) ->
                     case maps:is_key(Key, Old) of
                         true -> ok;
                         false ->
                             Raise(C, Key, #{kind => finding, severity_id => Sev, confidence => 80, title => T,
                                             description => iolist_to_binary(
                                                 [H, <<" has ">>, K, <<" = ">>, show(V), <<"; most ">>, Tier, <<" hosts have ">>,
                                                  U, <<". A host weaker than its peers is where an attacker starts. If it is meant, ">>,
                                                  <<"move it to another tier in /etc/antodon/fleet/graph.json.">>])})
                     end
                 end, New),
    [Clear(C, Key) || {Key, #{component := C}} <- maps:to_list(Old), not maps:is_key(Key, New)],
    S#{outliers := New}.

show(null) -> <<"none">>;
show(V) -> V.

clear(Inst, Key) ->
    case whereis(eagent_monitor) of
        undefined -> ok;
        _ -> eagent_monitor:clear(Inst, Key)
    end.

port(P) when is_integer(P) -> integer_to_binary(P);
port(_) -> <<"?">>.

raise(Inst, Key, Fields) ->
    case whereis(eagent_monitor) of
        undefined -> ok;
        _ -> eagent_monitor:raise(Inst, Key, Fields)
    end.

%% A goal on an asset others depend on waits for the owner (blast radius).
blast(_Ip, #{graph := none}) -> [];
blast(Ip, #{graph := G}) ->
    case fleet_graph:asset_of(Ip, G) of
        undefined -> [];
        A -> fleet_graph:dependents(A, G)
    end.

%% A report as the node's API gives it (JSON): attackers with atom kinds.
report(#{<<"attackers">> := As} = R) ->
    #{attackers => [#{ip => maps:get(<<"ip">>, A), last => maps:get(<<"last">>, A, 0),
                      first => maps:get(<<"first">>, A, maps:get(<<"last">>, A, 0)),
                      users => maps:get(<<"users">>, A, []),
                      features => maps:from_list([{kind(K), F} || {K, F} <- maps:to_list(maps:get(<<"features">>, A, #{})), is_list(F)]),
                      kinds => maps:from_list([{kind(K), N} || {K, N} <- maps:to_list(maps:get(<<"kinds">>, A, #{}))])}
                    || A <- As, is_map(A)],
      blocked => maps:get(<<"blocked">>, R, [])};
report(_) -> #{attackers => [], blocked => []}.

kind(<<"ssh">>) -> ssh;
kind(<<"web">>) -> web;
kind(<<"vpn">>) -> vpn;
kind(<<"scan">>) -> scan;
kind(<<"mail">>) -> mail;
kind(<<"weblogin">>) -> weblogin;
kind(_) -> other.

%% One goal: per host it still has to block on, once.
act(#{ip := Ip, why := Why, on := On} = G, Now, #{mode := Mode, sent := Sent, members := Ms, send := Send} = S) ->
    New = [H || H <- On, not maps:is_key({Ip, H}, Sent)],
    case New of
        [] -> S;
        _ ->
            Deps = blast(Ip, S),
            Results = [{H, case {Deps, Mode} of
                               {[_ | _], _} -> {owner, Deps};
                               {[], act} -> Send(member(H, Ms), Ip, ?GOAL_TTL_S, reason_text(G));
                               {[], shadow} -> would
                           end} || H <- New],
            Entry = #{at => Now, ip => Ip, why => Why, campaign => maps:get(campaign, G, null),
                      seen_on => maps:get(hosts, G), blocked_on => maps:get(blocked_on, G),
                      mode => Mode, results => maps:from_list([{H, result(R)} || {H, R} <- Results])},
            logger:notice("[fleet_ctl] ~s ~s (~s): ~0p", [Mode, Ip, Why, maps:get(results, Entry)]),
            S#{sent := maps:merge(Sent, maps:from_list([{{Ip, H}, Now} || H <- New])),
               log := lists:sublist([Entry | maps:get(log, S)], ?KEEP)}
    end.

member(Name, Ms) -> hd([M || #{name := N} = M <- Ms, N =:= Name]).

result(would) -> <<"would block">>;
result({owner, Deps}) -> iolist_to_binary([<<"waits for the owner: ">>, lists:join(<<", ">>, Deps), <<" depend on it">>]);
result({ok, St}) when is_binary(St) -> St;
result({ok, _}) -> <<"sent">>;
result({error, Why}) -> reason(Why).

reason_text(#{why := blocked_elsewhere, blocked_on := B}) ->
    iolist_to_binary([<<"fleet: blocked on ">>, lists:join(<<", ">>, B)]);
reason_text(#{why := evidence, hosts := Hs}) ->
    iolist_to_binary([<<"fleet: attacking ">>, integer_to_binary(length(Hs)), <<" hosts (">>, lists:join(<<", ">>, Hs), <<")">>]);
reason_text(#{why := campaign, campaign := T, hosts := Hs}) ->
    iolist_to_binary([<<"fleet: ">>, T, <<" (seen on ">>, integer_to_binary(length(Hs)), <<" hosts)">>]);
reason_text(#{why := spread_logins, hosts := Hs}) ->
    iolist_to_binary([<<"fleet: login attempts spread over ">>, integer_to_binary(length(Hs)), <<" hosts">>]).

public(#{members := Ms, mode := Mode, state := St, log := Log, last := Last} = S) ->
    #{mode => Mode, members => [#{name => N, url => list_to_binary(maps:get(url, M)), state => maps:get(N, St, #{state => unknown})}
                                || #{name := N} = M <- Ms],
      last_round => Last, decisions => Log,
      rollouts => [R#{evidence => evidence(Rule, S)} || {Rule, R} <- lists:sort(maps:to_list(maps:get(rollouts, S, #{})))],
      holds => [H || {_, H} <- lists:sort(maps:to_list(maps:get(holds, S, #{})))],
      graph => case maps:get(graph, S, none) of
                   none -> #{used => false, error => maps:get(graph_error, S, null)};
                   #{assets := As} -> #{used => true, assets => length(As), unexpected => map_size(maps:get(lateral, S)),
                                        unmapped => length(maps:get(unmapped, S)),
                                        weaker_than_their_tier => [maps:with([host, tier, key, value, usual, severity], O)
                                                                   || O <- maps:values(maps:get(outliers, S, #{}))]}
               end,
      owners => [#{asset => N, instance => fleet_owner:instance(N),
                   signals => [maps:with([key, severity, title], X) || X <- maps:values(maps:get(signals, O))],
                   analyses => maps:get(analyses, O)}
                 || {N, O} <- lists:sort(maps:to_list(maps:get(owners, S, #{})))]}.

member_stage(shadow, _, _) -> <<"shadow">>;
member_stage(active, _, _) -> <<"active">>;
member_stage(canary, N, Canary) ->
    case lists:member(N, Canary) of true -> <<"active">>; false -> <<"shadow">> end.

%% Each member's shadow evidence for the rule, from its last report.
evidence(Rule, #{reports := Reports}) ->
    maps:from_list([{N, maps:with([<<"stage">>, <<"hits">>, <<"addresses">>, <<"blocked_by_others">>], R)}
                    || {N, {_, Rep}} <- maps:to_list(Reports), is_map(Rep),
                       R <- [X || #{<<"id">> := Id} = X <- maps:get(<<"rules">>, Rep, []), Id =:= Rule]]).

reason(B) when is_binary(B) -> B;
reason(T) -> iolist_to_binary(io_lib:format("~0p", [T])).

%% -- talking to the members --------------------------------------------------------------

token(#{token_file := F}) ->
    case file:read_file(F) of
        {ok, B} -> string:trim(B);
        _ -> <<>>
    end;
token(_) -> <<>>.

fetch(Url, Token, Path) ->
    H = [{"authorization", "Bearer " ++ binary_to_list(Token)}, {"accept", "application/json"}],
    case httpc:request(get, {Url ++ Path, H}, [{timeout, 10_000}, {connect_timeout, 5_000}], [{body_format, binary}]) of
        {ok, {{_, 200, _}, _, Body}} -> {ok, json:decode(Body)};
        {ok, {{_, Code, _}, _, _}} -> {error, iolist_to_binary(["HTTP ", integer_to_binary(Code)])};
        {error, Why} -> {error, Why}
    end.

unblock(#{url := Url} = M, Ip) ->
    H = [{"authorization", "Bearer " ++ binary_to_list(token(M))}, {"accept", "application/json"}],
    case httpc:request(post, {Url ++ "/api/v1/firewall/unblock", H, "application/json", json:encode(#{ip => Ip})},
                       [{timeout, 10_000}, {connect_timeout, 5_000}], [{body_format, binary}]) of
        {ok, {{_, 200, _}, _, _}} -> {ok, <<"unblocked">>};
        {ok, {{_, Code, _}, _, RB}} ->
            {error, case catch json:decode(RB) of #{<<"error">> := E} -> E; _ -> integer_to_binary(Code) end};
        {error, Why} -> {error, Why}
    end.

set_hold(#{url := Url} = M, On, _By, Reason) ->
    H = [{"authorization", "Bearer " ++ binary_to_list(token(M))}, {"accept", "application/json"}],
    {Path, Body} = case On of
        true -> {"/api/v1/guard/hold", #{instance => <<"*">>, reason => Reason}};
        false -> {"/api/v1/guard/release", #{instance => <<"*">>}}
    end,
    case httpc:request(post, {Url ++ Path, H, "application/json", json:encode(Body)},
                       [{timeout, 10_000}, {connect_timeout, 5_000}], [{body_format, binary}]) of
        {ok, {{_, 200, _}, _, _}} -> {ok, case On of true -> <<"held">>; false -> <<"released">> end};
        {ok, {{_, Code, _}, _, RB}} ->
            {error, case catch json:decode(RB) of #{<<"error">> := E} -> E; _ -> integer_to_binary(Code) end};
        {error, Why} -> {error, Why}
    end.

set_stage(#{url := Url} = M, Rule, Stage) ->
    H = [{"authorization", "Bearer " ++ binary_to_list(token(M))}, {"accept", "application/json"}],
    Body = json:encode(#{rule => Rule, stage => Stage}),
    case httpc:request(post, {Url ++ "/api/v1/rules/stage", H, "application/json", Body},
                       [{timeout, 10_000}, {connect_timeout, 5_000}], [{body_format, binary}]) of
        {ok, {{_, 200, _}, _, _}} -> {ok, Stage};
        {ok, {{_, Code, _}, _, RB}} ->
            {error, case catch json:decode(RB) of #{<<"error">> := E} -> E; _ -> integer_to_binary(Code) end};
        {error, Why} -> {error, Why}
    end.

send(#{url := Url} = M, Ip, Ttl, Reason) ->
    H = [{"authorization", "Bearer " ++ binary_to_list(token(M))}, {"accept", "application/json"}],
    Body = json:encode(#{ip => Ip, ttl_s => Ttl, reason => Reason}),
    case httpc:request(post, {Url ++ "/api/v1/system/goal", H, "application/json", Body},
                       [{timeout, 10_000}, {connect_timeout, 5_000}], [{body_format, binary}]) of
        {ok, {{_, 200, _}, _, RB}} ->
            case catch json:decode(RB) of
                #{<<"status">> := St} -> {ok, St};
                _ -> {ok, sent}
            end;
        {ok, {{_, Code, _}, _, RB}} ->
            {error, case catch json:decode(RB) of #{<<"error">> := E} -> E; _ -> integer_to_binary(Code) end};
        {error, Why} -> {error, Why}
    end.
