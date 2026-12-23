%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% respond_verify.erl — did the action work? (spec FR-RE-10; R0 W7.3)
%%
%% verify_after_ms (10 minutes) after a block_ip, the event store is asked
%% for failed logons from the blocked address since the block took effect
%% (plus a few seconds for connections already open; up to a minute ahead
%% of the clock for sources whose time runs a little fast). None: the outcome is
%% "effective". Some: "not effective", with the count; the address reaches
%% the host some other way (another interface, a NAT in front, IPv6). The
%% outcome is an event (action.verified) and is kept here (recent/0) for
%% the dashboard. Without the event store the outcome is "unknown".
-module(respond_verify).
-behaviour(gen_server).

-export([start_link/0, start_link/1, watch/3, recent/0, check/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(GRACE_MS, 5000).
-define(KEEP, 200).

start_link() -> start_link(#{}).
start_link(Opts) -> gen_server:start_link({local, ?MODULE}, ?MODULE, Opts, []).

%% An action ran: check its effect later.
-spec watch(binary(), binary(), map()) -> ok.
watch(Inst, <<"block_ip">>, #{<<"ip">> := Ip, <<"direction">> := Dir}) when Dir =/= <<"out">> ->
    %% a range: its effect is not one address's failed logons (not checked)
    case binary:match(Ip, <<"/">>) =:= nomatch andalso whereis(?MODULE) of
        false -> ok;
        undefined -> ok;
        _ -> gen_server:cast(?MODULE, {watch, Inst, Ip, erlang:system_time(millisecond)})
    end;
watch(_, _, _) -> ok.

-spec recent() -> [map()].
recent() -> gen_server:call(?MODULE, recent).

%% Failed logons from Ip since Since (pure on the store; for tests too).
-spec check(binary(), integer()) -> {effective | not_effective, non_neg_integer()} | {unknown, binary()}.
check(Ip, Since) ->
    case whereis(evstore_writer) of
        undefined -> {unknown, <<"the event store is not running">>};
        _ ->
            Filter = #{from => Since + ?GRACE_MS, to => erlang:system_time(millisecond) + 60_000, ip => Ip,
                       class_uid => 3002, fields => [{[<<"status_id">>], 2}]},
            case catch evstore:query(Filter, #{limit => 1000}) of
                {ok, #{events := Es}} ->
                    N = length([E || #{event := E} <- Es, src_ip(E) =:= Ip]),
                    {case N of 0 -> effective; _ -> not_effective end, N};
                Other -> {unknown, iolist_to_binary(io_lib:format("~0p", [Other]))}
            end
    end.

%% -- gen_server ---------------------------------------------------------------

init(Opts) ->
    {ok, #{after_ms => maps:get(verify_after_ms, Opts, application:get_env(respond, verify_after_ms, 600_000)),
           recent => []}}.

handle_call(recent, _From, #{recent := R} = S) -> {reply, R, S}.

handle_cast({watch, Inst, Ip, At}, #{after_ms := After} = S) ->
    erlang:send_after(After, self(), {check, Inst, Ip, At}),
    {noreply, S}.

handle_info({check, Inst, Ip, At}, #{recent := R} = S) ->
    {Outcome, Detail} = check(Ip, At),
    O = #{instance => Inst, action => <<"block_ip">>, ip => Ip, blocked_at => At,
          checked_at => erlang:system_time(millisecond), outcome => Outcome,
          failed_attempts_after => case Detail of N when is_integer(N) -> N; _ -> null end,
          detail => case Detail of B when is_binary(B) -> B; _ -> null end},
    case Outcome of
        not_effective -> logger:warning("[respond_verify] block of ~s on ~s not effective: ~b failed logons since",
                                        [Ip, Inst, Detail]);
        _ -> logger:notice("[respond_verify] block of ~s on ~s: ~s", [Ip, Inst, Outcome])
    end,
    case whereis(eagent_events) of
        undefined -> ok;
        _ -> catch eagent_events:emit(<<"action.verified">>, Inst, O)
    end,
    {noreply, S#{recent := lists:sublist([O | R], ?KEEP)}};
handle_info(_Msg, S) ->
    {noreply, S}.

terminate(_Reason, _S) -> ok.
code_change(_Old, S, _Extra) -> {ok, S}.

src_ip(#{<<"src_endpoint">> := #{<<"ip">> := Ip}}) -> Ip;
src_ip(_) -> undefined.
