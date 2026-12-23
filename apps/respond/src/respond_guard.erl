%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% respond_guard.erl — what may stop automation (spec FR-RE-08, FR-RE-09;
%% R0 W7.3).
%%
%% Kill switch: on, no action runs automatically; what would have run waits
%% for approval instead, and approvals still work. Turned on with rollback,
%% every active block in Antodon's table is removed as well.
%% Rate guard: at most max_automatic_per_hour (30) automatic actions in any
%% hour. The one past that waits for approval, automation pauses, and a
%% finding is raised on the component that hit the limit; it stays paused
%% until the owner resumes it (or turns the kill switch off).
%% Holds: a component (an instance), or the whole host ("*"), held by the
%% owner or the fleet controller (docs/design/ese-system-protection.md:
%% lifecycle, safe hold): its automatic actions wait for approval, the
%% owner's own run, nothing else pauses. The kill switch for one part:
%% while an incident on it is looked into, or for a tier from the fleet.
%% Kept across restarts; audited (hold.on, hold.off).
%% Volume budget: short blocks (an hour or less, a flood's) count apart, at
%% most max_volume_per_hour (600); past it they wait for approval but
%% automation does not pause. A distributed flood from hundreds of addresses
%% would otherwise use up the main budget and pause everything: an attacker
%% could flood first, then brute-force unanswered (found in the protection
%% simulation).
%%
%% Checking and counting are one call (claim/1), so two automatic actions
%% cannot both slip under the limit. The switch, the pause and the times of
%% the last hour's automatic actions survive restarts (respond_guard.term in
%% the respond state directory): a restart does not reset the count.
-module(respond_guard).
-behaviour(gen_server).

-export([start_link/0, start_link/1, claim/1, claim/2, kill_switch/2, resume/1, status/0, hold/3, release/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(HOUR_MS, 3_600_000).

start_link() -> start_link(#{}).
start_link(Opts) -> gen_server:start_link({local, ?MODULE}, ?MODULE, Opts, []).

%% May an automatic action run now for this component? ok counts it.
-spec claim(binary()) -> ok | {no, binary()}.
claim(Inst) -> claim(Inst, normal).

-spec claim(binary(), normal | volume) -> ok | {no, binary()}.
claim(Inst, Class) ->
    case whereis(?MODULE) of
        undefined -> {no, <<"the response guard is not running">>};
        _ -> gen_server:call(?MODULE, {claim, Inst, Class})
    end.

%% on | off; Opts: rollback (on only), by.
-spec kill_switch(on | off, map()) -> {ok, map()}.
kill_switch(OnOff, Opts) ->
    {ok, St} = gen_server:call(?MODULE, {kill_switch, OnOff, maps:get(by, Opts, null)}),
    case OnOff =:= on andalso maps:get(rollback, Opts, false) of
        true -> {ok, St#{rolled_back => rollback(maps:get(by, Opts, null))}};
        false -> {ok, St}
    end.

%% Hold Inst (an instance, or <<"*">>: every one) with a reason.
-spec hold(binary(), binary() | null, binary() | null) -> {ok, map()}.
hold(Inst, By, Reason) -> gen_server:call(?MODULE, {hold, Inst, By, Reason}).

-spec release(binary(), binary() | null) -> {ok, map()} | {error, not_held}.
release(Inst, By) -> gen_server:call(?MODULE, {release, Inst, By}).

-spec resume(binary() | null) -> {ok, map()}.
resume(By) -> gen_server:call(?MODULE, {resume, By}).

-spec status() -> map().
status() -> gen_server:call(?MODULE, status).

%% -- gen_server ---------------------------------------------------------------

init(Opts) ->
    File = case maps:get(dir, Opts, respond:state_dir()) of
        undefined -> undefined;
        Dir -> filename:join(Dir, "respond_guard.term")
    end,
    Saved = case File =/= undefined andalso file:consult(File) of
        {ok, [#{} = M]} -> M;
        _ -> #{}
    end,
    {ok, (maps:merge(#{kill_switch => false, kill_switch_by => null, kill_switch_at => null,
                      paused => false, paused_reason => null, paused_at => null},
                    maps:with([kill_switch, kill_switch_by, kill_switch_at, paused, paused_reason, paused_at], Saved)))
         #{file => File, times => recent(maps:get(times, Saved, []), erlang:system_time(millisecond)),
           holds => case maps:get(holds, Saved, #{}) of H when is_map(H) -> H; _ -> #{} end,
           vtimes => recent(maps:get(vtimes, Saved, []), erlang:system_time(millisecond)),
           vlimit => maps:get(max_volume_per_hour, Opts, application:get_env(respond, max_volume_per_hour, 600)),
           limit => maps:get(max_automatic_per_hour, Opts,
                             application:get_env(respond, max_automatic_per_hour, 30))}}.

handle_call({claim, Inst}, From, S) ->
    handle_call({claim, Inst, normal}, From, S);
handle_call({claim, _Inst, _}, _From, #{kill_switch := true} = S) ->
    {reply, {no, <<"the kill switch is on: automatic actions wait for the owner">>}, S};
handle_call({claim, Inst, _}, _From, #{holds := Hs} = S) when is_map_key(Inst, Hs); is_map_key(<<"*">>, Hs) ->
    H = case maps:find(Inst, Hs) of {ok, X} -> X; error -> maps:get(<<"*">>, Hs) end,
    {reply, {no, iolist_to_binary([<<"held">>, case Inst of _ when is_map_key(Inst, Hs) -> <<>>; _ -> <<" (the whole host)">> end,
                                   case maps:get(reason, H, null) of null -> <<>>; R -> [<<": ">>, R] end,
                                   <<"; automatic actions wait for the owner">>])}, S};
handle_call({claim, _Inst, _}, _From, #{paused := true, paused_reason := Why} = S) ->
    {reply, {no, <<"automation is paused: ", Why/binary>>}, S};
handle_call({claim, _Inst, volume}, _From, #{vtimes := Vs0, vlimit := VLimit} = S) ->
    Now = erlang:system_time(millisecond),
    Vs = [T || T <- Vs0, T > Now - ?HOUR_MS],
    case length(Vs) < VLimit of
        true -> {reply, ok, save(S#{vtimes := [Now | Vs]})};
        false ->
            {reply, {no, iolist_to_binary(io_lib:format("more than ~b short (flood) blocks in an hour: this one waits", [VLimit]))},
             S#{vtimes := Vs}}
    end;
handle_call({claim, Inst, normal}, _From, #{times := Ts0, limit := Limit} = S) ->
    Now = erlang:system_time(millisecond),
    Ts = [T || T <- Ts0, T > Now - ?HOUR_MS],
    case length(Ts) < Limit of
        true -> {reply, ok, save(S#{times := [Now | Ts]})};
        false ->
            Why = iolist_to_binary(io_lib:format("more than ~b automatic actions in an hour", [Limit])),
            logger:warning("[respond_guard] ~s: automation paused (~s hit the limit)", [Why, Inst]),
            raise(Inst, Limit),
            _ = audit_log:append(<<"antodon">>, <<"automation.paused">>, Inst, #{reason => Why}),
            S1 = save(S#{times := Ts, paused := true, paused_reason := Why, paused_at := Now}),
            {reply, {no, <<"automation is paused: ", Why/binary>>}, S1}
    end;
handle_call({kill_switch, on, By}, _From, S) ->
    logger:notice("[respond_guard] kill switch on (by ~0p)", [By]),
    _ = audit_log:append(By, <<"kill_switch.on">>, null, #{}),
    S1 = save(S#{kill_switch := true, kill_switch_by := By, kill_switch_at := erlang:system_time(millisecond)}),
    {reply, {ok, public(S1)}, S1};
handle_call({kill_switch, off, By}, _From, S) ->
    logger:notice("[respond_guard] kill switch off (by ~0p)", [By]),
    _ = audit_log:append(By, <<"kill_switch.off">>, null, #{}),
    S1 = save(S#{kill_switch := false, kill_switch_by := By, kill_switch_at := erlang:system_time(millisecond),
                 paused := false, paused_reason := null, paused_at := null, times := []}),
    {reply, {ok, public(S1)}, S1};
handle_call({hold, Inst, By, Reason}, _From, #{holds := Hs} = S) ->
    logger:notice("[respond_guard] ~s held (by ~0p): ~0p", [Inst, By, Reason]),
    _ = audit_log:append(By, <<"hold.on">>, Inst, #{reason => Reason}),
    S1 = save(S#{holds := Hs#{Inst => #{by => By, at => erlang:system_time(millisecond), reason => Reason}}}),
    {reply, {ok, public(S1)}, S1};
handle_call({release, Inst, By}, _From, #{holds := Hs} = S) ->
    case maps:is_key(Inst, Hs) of
        false -> {reply, {error, not_held}, S};
        true ->
            logger:notice("[respond_guard] ~s released (by ~0p)", [Inst, By]),
            _ = audit_log:append(By, <<"hold.off">>, Inst, #{}),
            S1 = save(S#{holds := maps:remove(Inst, Hs)}),
            {reply, {ok, public(S1)}, S1}
    end;
handle_call({resume, By}, _From, S) ->
    logger:notice("[respond_guard] automation resumed (by ~0p)", [By]),
    _ = audit_log:append(By, <<"automation.resumed">>, null, #{}),
    S1 = save(S#{paused := false, paused_reason := null, paused_at := null, times := []}),
    {reply, {ok, public(S1)}, S1};
handle_call(status, _From, S) ->
    {reply, public(S), S}.

handle_cast(_Msg, S) -> {noreply, S}.
handle_info(_Msg, S) -> {noreply, S}.
terminate(_Reason, _S) -> ok.
code_change(_Old, S, _Extra) -> {ok, S}.

%% -- Internal -----------------------------------------------------------------

public(#{times := Ts, limit := Limit} = S) ->
    Now = erlang:system_time(millisecond),
    (maps:with([kill_switch, kill_switch_by, kill_switch_at, paused, paused_reason, paused_at], S))#{
        automatic_last_hour => length([T || T <- Ts, T > Now - ?HOUR_MS]), limit_per_hour => Limit,
        short_blocks_last_hour => length([T || T <- maps:get(vtimes, S, []), T > Now - ?HOUR_MS]),
        short_blocks_limit_per_hour => maps:get(vlimit, S, 600),
        holds => [H#{instance => I} || {I, H} <- lists:sort(maps:to_list(maps:get(holds, S, #{})))]}.

save(#{file := undefined} = S) -> S;
save(#{file := File} = S) ->
    Keep0 = maps:with([kill_switch, kill_switch_by, kill_switch_at, paused, paused_reason, paused_at], S),
    Keep = Keep0#{holds => maps:get(holds, S, #{}),
                  times => recent(maps:get(times, S, []), erlang:system_time(millisecond)),
                  vtimes => recent(maps:get(vtimes, S, []), erlang:system_time(millisecond))},
    Tmp = File ++ ".tmp",
    case filelib:ensure_dir(File) =:= ok andalso file:write_file(Tmp, unicode:characters_to_binary(
                                                  io_lib:format("%% -*- coding: utf-8 -*-~n~0tp.~n", [Keep]))) =:= ok
             andalso file:rename(Tmp, File) of
        ok -> ok;
        Err -> logger:error("[respond_guard] cannot save ~s: ~0p", [File, Err])
    end,
    S.

%% The times (ms) within the last hour; anything else in the file is dropped.
recent(Ts, Now) when is_list(Ts) -> [T || T <- Ts, is_integer(T), T > Now - ?HOUR_MS, T =< Now + 60_000];
recent(_, _) -> [].

raise(Inst, Limit) ->
    case whereis(eagent_monitor) of
        undefined -> ok;
        _ ->
            catch eagent_monitor:raise(Inst, <<"respond:rate_guard">>,
                #{kind => finding, title => <<"Automatic actions paused">>, severity_id => 4, confidence => 100,
                  detail => iolist_to_binary(io_lib:format(
                      "More than ~b automatic actions in an hour: automation is paused and further actions wait "
                      "for approval. This can be a large attack, or detections firing on normal traffic. "
                      "Look at the recent actions, then resume automation or leave it paused.", [Limit])),
                  %% Antodon's fields in data (eagent_monitor keeps them as given)
                  data => #{entity => <<"automation">>, detection => #{id => <<"respond-rate-guard">>, kind => guard}}}),
            ok
    end.

%% Remove every active block (kill switch with rollback).
rollback(By) ->
    case respond_helper:firewall_state() of
        {ok, #{<<"blocks">> := Bs}} ->
            [begin
                 R = respond_helper:call(<<"unblock_ip">>, #{<<"ip">> => Ip, <<"direction">> => <<"both">>}),
                 logger:notice("[respond_guard] kill switch rollback: unblock ~s (by ~0p): ~0p", [Ip, By, R]),
                 _ = audit_log:append(By, <<"kill_switch.rollback">>, Ip, #{result => R}),
                 Ip
             end || #{<<"ip">> := Ip} <- lists:usort([maps:with([<<"ip">>], B) || B <- Bs])];
        Other ->
            logger:warning("[respond_guard] kill switch rollback: cannot read the firewall state: ~0p", [Other]),
            []
    end.
