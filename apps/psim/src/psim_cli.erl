%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% psim_cli.erl — the simulation from the command line (tools/sim.sh):
%%
%%   run   [key=value ...]   one run, its summary; json=FILE keeps the report
%%   sweep [key=value ...]   the same scenario at scales=1,2,4,...: what the
%%                           protection costs and achieves as the system grows
%%
%% keys: profile (smb | enterprise), scale, seed, duration_s, step_s,
%% partitions, kill_switch, perimeter, perimeter_at, scales (a,b,c), json.
-module(psim_cli).

-export([main/1, summary/1]).

main(["run" | Args]) ->
    Opts = with_dir(opts(Args)),
    R = psim_run:run(maps:without([json, scales], Opts)),
    io:format("~s", [summary(R)]),
    keep(R, Opts);
main(["sweep" | Args]) ->
    Opts = with_dir(opts(Args)),
    Scales = maps:get(scales, Opts, [1, 2, 4, 8]),
    io:format("~-6s ~-11s ~8s ~9s ~10s ~10s ~9s ~9s ~9s ~11s ~8s~n",
              ["scale", "components", "wall_s", "rt_factor", "step_p95", "step_max", "mem_MB", "kB/comp",
               "comprom.", "perim.blk", "false"]),
    Rs = [begin
              R = psim_run:run(maps:without([json, scales], Opts#{scale => S})),
              #{system := #{components := N}, outcome := O, performance := P} = R,
              #{step_ms := #{p95 := P95, max := Max}} = P,
              #{false_blocks := #{local := FL, perimeter := FP}} = O,
              io:format("~-6w ~-11w ~8w ~9w ~10w ~10w ~9w ~9w ~9w ~11w ~8w~n",
                        [S, N, maps:get(wall_s, P), maps:get(realtime_factor, P), P95, Max,
                         maps:get(memory_mb, P), maps:get(per_component_end_kb, P),
                         maps:get(compromised, O), maps:get(perimeter_blocks, O), length(FL) + length(FP)]),
              R
          end || S <- Scales],
    keep(Rs, Opts);
main(_) ->
    io:format("usage: tools/sim.sh run|sweep [profile=smb|enterprise] [scale=N] [scales=1,2,4] "
              "[duration_s=7200] [kill_switch=true] [perimeter=false] [detection=antodon|model] [json=FILE]~n"),
    halt(2).

%% eagent's data for full owners: PSIM_DATA_DIR (tools/sim.sh makes one)
with_dir(#{data_dir := _} = O) -> O;
with_dir(O) -> O#{data_dir => case os:getenv("PSIM_DATA_DIR") of false -> "/tmp/psim-eagent"; D -> D end}.

keep(R, #{json := F}) ->
    ok = file:write_file(F, [json_of(R), "\n"]),
    io:format("report: ~s~n", [F]);
keep(_, _) -> ok.

json_of(L) when is_list(L) -> ["[", lists:join(",", [psim_run:report_json(R) || R <- L]), "]"];
json_of(R) -> psim_run:report_json(R).

opts(Args) ->
    maps:from_list([opt(string:split(A, "=")) || A <- Args]).

opt(["profile", "smb"]) -> {profile, smb};
opt(["profile", "enterprise"]) -> {profile, enterprise};
opt(["scales", V]) -> {scales, [list_to_integer(X) || X <- string:split(V, ",", all)]};
opt(["json", V]) -> {json, V};
opt(["full_owners", V]) when V =:= "none"; V =:= "critical"; V =:= "all" -> {full_owners, list_to_atom(V)};
opt(["full_owners", V]) -> {full_owners, list_to_integer(V)};
opt(["speed", V]) -> {speed, float(list_to_number(V))};
opt(["data_dir", V]) -> {data_dir, V};
opt(["detection", V]) when V =:= "antodon"; V =:= "model" -> {detection, list_to_atom(V)};
opt([K, V]) when V =:= "true"; V =:= "false" -> {key(K), V =:= "true"};
opt([K, V]) -> {key(K), list_to_integer(V)}.

list_to_number(V) ->
    try list_to_float(V) catch error:badarg -> list_to_integer(V) end.

key(K) ->
    Known = [scale, seed, duration_s, step_s, partitions, kill_switch, perimeter, perimeter_at],
    case [A || A <- Known, atom_to_list(A) =:= K] of
        [A] -> A;
        [] -> io:format("unknown option ~s~n", [K]), halt(2)
    end.

refusals(M) when map_size(M) =:= 0 -> "none";
refusals(M) -> lists:join(", ", [io_lib:format("~s ~p", [K, V]) || {K, V} <- lists:sort(maps:to_list(M))]).

%% A run's report in a few lines
summary(#{eagent := E} = R) ->
    [summary(maps:remove(eagent, R)),
     io_lib:format("full eagent owners ~p (+~p site groups), attached in ~p ms; node ~p MB; alerts ~p on ~p components, "
                   "first alert ~p s (p50) / ~p s (p95) after the attack reached it; compromised with an owner ~p, "
                   "their critical alert ~p; analyses ~p~n",
                   [maps:get(owners, E), maps:get(groups, E), maps:get(attach_ms, E),
                    maps:get(node_memory_after_attach_mb, E), maps:get(alerts, E), maps:get(components_alerted, E),
                    maps:get(p50, maps:get(time_to_alert_s, E)), maps:get(p95, maps:get(time_to_alert_s, E)),
                    maps:get(compromised_with_owner, E), maps:get(compromised_alerted, E), maps:get(analyses, E)])];
summary(#{system := Sys, outcome := O, campaigns := Cs, performance := P, run := Run}) ->
    #{false_blocks := #{local := FL, perimeter := FP}} = O,
    [io_lib:format("~p x~p: ~p components; ~p s simulated, ~p s of work (x~p), step p95 ~p ms, ~p MB, ~p kB/component, "
                   "CPU ~p% of one core~n",
                   [maps:get(profile, Run), maps:get(scale, Run), maps:get(components, Sys), maps:get(sim_s, P),
                    maps:get(wall_s, P), maps:get(realtime_factor, P), maps:get(p95, maps:get(step_ms, P)),
                    maps:get(memory_mb, P), maps:get(per_component_end_kb, P),
                    maps:get(cpu_percent_of_one_core, P, null)]),
     io_lib:format("compromised ~p, web outage ~p s, C2 contacts ~p, perimeter blocks ~p, "
                   "false blocks ~p local + ~p perimeter, guard refusals ~s~n",
                   [maps:get(compromised, O), maps:get(outage_s, O), maps:get(c2_contacts, O),
                    maps:get(perimeter_blocks, O), length(FL), length(FP), refusals(maps:get(refusals, O))]),
     io_lib:format("~-11s ~7s ~7s ~8s ~9s ~8s ~9s ~9s ~9s~n",
                   ["campaign", "reached", "blocked", "at_perim", "comprom.", "stopped", "detect50", "block50", "block95"]),
     [io_lib:format("~-11s ~7w ~7w ~8w ~9w ~8w ~9w ~9w ~9w~n",
                    [maps:get(id, C), maps:get(reached, C), maps:get(blocked, C), maps:get(blocked_at_perimeter, C),
                     maps:get(compromised, C), maps:get(stopped, C),
                     maps:get(p50, maps:get(time_to_detect_s, C)), maps:get(p50, maps:get(time_to_block_s, C)),
                     maps:get(p95, maps:get(time_to_block_s, C))]) || C <- Cs]].
