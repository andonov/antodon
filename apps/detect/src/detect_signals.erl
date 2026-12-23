%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% detect_signals.erl — derived signals (spec FR-TC-05, R0 W5.1): numbers
%% computed from the events as they are stored, written each minute to the
%% component's metrics (device_metrics, the component id as device), so the
%% agents' range monitoring (eagent_monitor) watches security events too.
%%
%% Every signal is written at the end of each minute, zeros included: no
%% failed logins is a value, not a gap. Kinds:
%%   count     events in the minute that just ended
%%   rolling   events in the last N minutes
%%   distinct  distinct values of a field in the last N minutes
%%   gauge     a number read from elsewhere at the minute's end
%% The R0 set is signals/0 (plan §4.4). A gauge may answer skip: no value
%% this minute (ufw_enabled on a host without ufw), rather than a 0 that
%% would read as "switched off".
-module(detect_signals).
-behaviour(gen_server).

-export([start_link/0, start_link/1, events/1, tick/1, signals/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(MINUTE, 60_000).
-define(DISTINCT_CAP, 10_000).

start_link() -> start_link(#{}).
start_link(Opts) -> gen_server:start_link({local, ?MODULE}, ?MODULE, Opts, []).

%% Stored events, as the ingest stage hands them over.
-spec events([map()]) -> ok.
events(Events) -> gen_server:cast(?MODULE, {events, Events}).

%% End the minute that ends at MinuteEnd (ms) now: write every signal.
%% The timer does this each minute; tests call it.
-spec tick(integer()) -> #{{binary(), binary()} => number()}.
tick(MinuteEnd) -> gen_server:call(?MODULE, {tick, MinuteEnd}).

%% {Component, Metric, Kind, Match}: Kind count | {rolling, Min} |
%% {distinct, Min, Path} | {gauge, Fun}; Match a fun on an OCSF event.
signals() ->
    [{<<"ssh">>, <<"auth_failed_per_min">>, count, fun ssh_logon_failure/1},
     {<<"ssh">>, <<"auth_success_per_min">>, count, fun ssh_logon_success/1},
     {<<"ssh">>, <<"distinct_src_failed_10m">>, {distinct, 10, [<<"src_endpoint">>, <<"ip">>]}, fun ssh_logon_failure/1},
     %% failed privilege escalation, by sudo or su
     {<<"accounts">>, <<"sudo_failed_per_min">>, count, fun privilege_failure/1},
     {<<"accounts">>, <<"account_changes_per_h">>, {rolling, 60}, fun account_change/1},
     {<<"network">>, <<"new_outbound_dst_per_h">>, {rolling, 60}, record_type(<<"outbound_new">>)},
     {<<"network">>, <<"listening_ports">>, {gauge, fun listening_ports/0}, none},
     {<<"os-linux">>, <<"new_processes_per_min">>, count, record_type(<<"process_started">>)},
     {<<"os-linux">>, <<"new_root_processes_per_min">>, count, fun root_process/1},
     {<<"packages">>, <<"packages_changed_per_day">>, {rolling, 1440}, fun package_change/1},
     %% the firewall: ufw switched on (1) or off (0), from its config file,
     %% which any user may read; addresses in Antodon's own table
     {<<"firewall">>, <<"ufw_enabled">>, {gauge, fun ufw_enabled/0}, none},
     {<<"firewall">>, <<"antodon_blocks">>, {gauge, fun antodon_blocks/0}, none}].

%% -- gen_server -------------------------------------------------------------------

init(Opts) ->
    case maps:get(timer, Opts, true) of
        true -> schedule();
        false -> ok
    end,
    {ok, #{current => #{}, history => #{}}}.

handle_cast({events, Events}, #{current := Cur} = S) ->
    {noreply, S#{current := lists:foldl(fun add/2, Cur, Events)}};
handle_cast(_Msg, S) ->
    {noreply, S}.

handle_call({tick, End}, _From, S) ->
    {Values, S1} = close_minute(End, S),
    {reply, Values, S1}.

handle_info(minute, S) ->
    schedule(),
    End = (erlang:system_time(millisecond) div ?MINUTE) * ?MINUTE,
    {_, S1} = close_minute(End, S),
    {noreply, S1};
handle_info(_Msg, S) ->
    {noreply, S}.

terminate(_Reason, _S) -> ok.
code_change(_Old, S, _Extra) -> {ok, S}.

%% -- Counting -----------------------------------------------------------------

%% One event: +1 for every count/rolling signal it matches, and its value
%% for every distinct signal.
add(E, Cur) ->
    lists:foldl(fun({C, M, Kind, Match}, Acc) when is_function(Match, 1) ->
                        case catch Match(E) of
                            true -> bump({C, M}, Kind, E, Acc);
                            _ -> Acc
                        end;
                   (_, Acc) -> Acc
                end, Cur, signals()).

%% A distinct signal keeps at most DISTINCT_CAP values a minute: past that it
%% reads "at least that many", far outside any normal range, without holding
%% every address of a botnet in memory.
bump(Key, {distinct, _, Path}, E, Acc) ->
    case get_in(Path, E) of
        undefined -> Acc;
        V -> maps:update_with(Key, fun(Set) ->
                                       case sets:size(Set) >= ?DISTINCT_CAP of
                                           true -> Set;
                                           false -> sets:add_element(V, Set)
                                       end
                                   end, sets:from_list([V]), Acc)
    end;
bump(Key, _Kind, _E, Acc) ->
    maps:update_with(Key, fun(N) -> N + 1 end, 1, Acc).

%% The minute is over: each signal's value, into history and the metrics.
close_minute(End, #{current := Cur, history := Hist}) ->
    {Values, Hist1} = lists:foldl(
        fun({C, M, Kind, _}, {Vs, H}) ->
            Key = {C, M},
            case value(Kind, maps:get(Key, Cur, undefined), maps:get(Key, H, []), End) of
                {skip, H1} -> {Vs, H#{Key => H1}};
                {V, H1} -> {Vs#{Key => V}, H#{Key => H1}}
            end
        end, {#{}, Hist}, signals()),
    record(Values, End),
    {Values, #{current => #{}, history => Hist1}}.

value(count, N, _H, _End) ->
    {n(N), []};
value({rolling, Min}, N, H, End) ->
    H1 = keep([{End, n(N)} | H], Min, End),
    {lists:sum([X || {_, X} <- H1]), H1};
value({distinct, Min, _}, Set, H, End) ->
    H1 = keep([{End, case Set of undefined -> sets:new(); _ -> Set end} | H], Min, End),
    {sets:size(sets:union([X || {_, X} <- H1])), H1};
value({gauge, F}, _, _H, _End) ->
    {case catch F() of N when is_number(N) -> N; skip -> skip; _ -> 0 end, []}.

keep(H, Min, End) ->
    [{T, X} || {T, X} <- H, End - T < Min * ?MINUTE].

n(undefined) -> 0;
n(N) -> N.

%% Into device_metrics, one call per component.
record(Values, End) ->
    ByComp = maps:fold(fun({C, M}, V, Acc) -> maps:update_with(C, fun(Ms) -> Ms#{M => V} end, #{M => V}, Acc) end,
                       #{}, Values),
    case whereis(device_metrics) of
        undefined -> ok;
        _ -> [catch device_metrics:record(C, Ms, End) || {C, Ms} <- maps:to_list(ByComp)], ok
    end.

schedule() ->
    Now = erlang:system_time(millisecond),
    erlang:send_after(?MINUTE - Now rem ?MINUTE + 50, self(), minute).

%% -- Matches ------------------------------------------------------------------

%% one per attempt: sshd's "Failed <method> for ..." line, not its notices
%% about the same attempt (Invalid user, PAM's lines, Too many: disconnect)
ssh_logon_failure(E) -> component(E) =:= <<"ssh">> andalso logon(E) andalso status(E) =:= 2
    andalso attempt(maps:get(<<"message">>, E, <<>>)).

attempt(<<"Failed ", _/binary>>) -> true;
attempt(_) -> false.
ssh_logon_success(E) -> component(E) =:= <<"ssh">> andalso logon(E) andalso status(E) =:= 1.

privilege_failure(E) ->
    component(E) =:= <<"accounts">> andalso maps:get(<<"class_uid">>, E, 0) =:= 3002
        andalso maps:get(<<"activity_id">>, E, 0) =:= 7 andalso status(E) =:= 2.

account_change(E) ->
    lists:member(maps:get(<<"class_uid">>, E, 0), [3001, 3006]).

root_process(E) ->
    record_type_of(E) =:= <<"process_started">> andalso get_in([<<"process">>, <<"user">>, <<"uid_numeric">>], E) =:= 0.

package_change(E) ->
    component(E) =:= <<"packages">> andalso maps:get(<<"class_uid">>, E, 0) =:= 6002.

record_type(T) -> fun(E) -> record_type_of(E) =:= T end.

logon(E) -> maps:get(<<"class_uid">>, E, 0) =:= 3002 andalso maps:get(<<"activity_id">>, E, 0) =:= 1.
status(E) -> maps:get(<<"status_id">>, E, 0).
component(E) -> get_in([<<"unmapped">>, <<"antodon">>, <<"component">>], E).
record_type_of(E) -> get_in([<<"unmapped">>, <<"antodon">>, <<"record_type">>], E).

listening_ports() ->
    case whereis(collect_sockets) of
        undefined -> 0;
        _ -> maps:get(listening, collect_sockets:status(), 0)
    end.

%% ufw's own switch (ENABLED=yes in ufw.conf); skip without ufw.
ufw_enabled() ->
    case file:read_file(application:get_env(detect, ufw_conf, "/etc/ufw/ufw.conf")) of
        {ok, B} ->
            case re:run(B, <<"^\\s*ENABLED\\s*=\\s*\"?yes\"?\\s*$">>, [multiline, caseless, {capture, none}]) of
                match -> 1;
                nomatch -> 0
            end;
        {error, _} -> skip
    end.

%% Addresses Antodon blocks now; skip when the helper does not answer.
antodon_blocks() ->
    case whereis(respond_helper) =/= undefined andalso catch respond_helper:firewall_state() of
        {ok, #{<<"blocks">> := Bs}} -> length(lists:usort([Ip || #{<<"ip">> := Ip} <- Bs]));
        _ -> skip
    end.

get_in([], V) -> V;
get_in([K | Rest], M) when is_map(M) ->
    case maps:find(K, M) of {ok, V} -> get_in(Rest, V); error -> undefined end;
get_in(_, _) -> undefined.
