%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% audit_log.erl — what was done, by whom, in a hash chain (spec FR-SP-05,
%% §10.2; R0 W7.4).
%%
%% One record per term in an OTP disk_log halt log (<dir>/audit.LOG),
%% synced (disk_log:sync/1) before append/4 returns, so an acknowledged
%% record survives a crash or power loss (NFR-08):
%%
%%   #{seq, ts, actor, action, object, data, data_hash, prev_hash, hash}
%%
%% hash = SHA-256 over a canonical encoding of seq, ts, actor, action,
%% object, data_hash and prev_hash (length-prefixed fields; never
%% term_to_binary of a map, whose encoding may change between OTP
%% releases); data_hash = SHA-256 of the data as canonical JSON-like
%% bytes. The first record's prev_hash is 32 zero bytes. Editing,
%% removing or reordering a record breaks the chain at that point
%% (audit_verify). Against root a local chain is not proof by itself: the
%% head (seq, hash) is meant to leave the node (sys-guard, R1).
%%
%% A damaged log (bytes that are not records, e.g. written by hand or cut
%% by a crash outside disk_log) is not continued blindly: at start the file
%% is kept as audit.LOG.damaged-<ms>, its readable records go unchanged into
%% a new audit.LOG, and an audit.repaired record says what happened, so
%% the chain continues and the repair is itself in the log.
%%
%% Recorded (R0): approvals requested and decided, actions run or failed,
%% the kill switch and the rate guard, profile changes, detection content
%% loaded; owner logins and settings join with the web UI (W9).
-module(audit_log).
-behaviour(gen_server).

-export([start_link/0, start_link/1, append/4, head/0, list/1, dir/0, file/1, current_file/0]).
-export([record_hash/1, data_hash/1, canonical/1, fold/3]).   %% for audit_verify and tests
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(LOG, antodon_audit).
-define(ZERO, <<0:256>>).

start_link() -> start_link(#{}).
start_link(Opts) -> gen_server:start_link({local, ?MODULE}, ?MODULE, Opts, []).

%% Actor: who (the owner's name, "antodon", an agent's id). Action: what
%% (e.g. <<"action.executed">>). Object: what it was done to. Data: details.
-spec append(binary() | null, binary(), binary() | null, map()) -> {ok, pos_integer()} | {error, term()}.
append(Actor, Action, Object, Data) ->
    case whereis(?MODULE) of
        undefined -> {error, not_running};
        _ -> gen_server:call(?MODULE, {append, bin(Actor), bin(Action), bin(Object), Data}, 30_000)
    end.

-spec head() -> {non_neg_integer(), binary()}.
head() -> gen_server:call(?MODULE, head).

%% Records, oldest first. Opts: from_seq (1), limit (100).
-spec list(map()) -> [map()].
list(Opts) -> gen_server:call(?MODULE, {list, maps:get(from_seq, Opts, 1), maps:get(limit, Opts, 100)}, 60_000).

%% The file the running log writes (what verification must read), else
%% the configured one, else undefined.
-spec current_file() -> string() | undefined.
current_file() ->
    case whereis(?MODULE) of
        undefined -> case dir() of undefined -> undefined; D -> file(D) end;
        _ -> gen_server:call(?MODULE, current_file)
    end.

-spec dir() -> string() | undefined.
dir() ->
    case application:get_env(audit, dir) of
        {ok, D} -> D;
        undefined ->
            case os:getenv("ANTODON_AUDIT_DIR") of
                D when is_list(D), D =/= "" -> D;
                _ -> undefined
            end
    end.

-spec file(string()) -> string().
file(Dir) -> filename:join(Dir, "audit.LOG").

%% -- the chain ----------------------------------------------------------------

-spec record_hash(map()) -> binary().
record_hash(#{seq := Seq, ts := Ts, actor := A, action := Ac, object := O, data_hash := DH, prev_hash := P}) ->
    crypto:hash(sha256, [<<"antodon-audit-v1">>, <<Seq:64, Ts:64>>, field(A), field(Ac), field(O), DH, P]).

-spec data_hash(term()) -> binary().
data_hash(Data) -> crypto:hash(sha256, canonical(Data)).

%% Canonical bytes of a term: maps by sorted keys, every value tagged.
-spec canonical(term()) -> iodata().
canonical(M) when is_map(M) ->
    [<<"{">>, [[canonical(K), canonical(V)] || {K, V} <- lists:sort(maps:to_list(M))], <<"}">>];
canonical(L) when is_list(L) -> [<<"[">>, [canonical(X) || X <- L], <<"]">>];
canonical(T) when is_tuple(T) -> [<<"(">>, [canonical(X) || X <- tuple_to_list(T)], <<")">>];
canonical(B) when is_binary(B) -> [<<"b">>, field(B)];
canonical(A) when is_atom(A) -> [<<"a">>, field(atom_to_binary(A))];
canonical(I) when is_integer(I) -> [<<"i">>, field(integer_to_binary(I))];
canonical(F) when is_float(F) -> [<<"f">>, field(float_to_binary(F, [short]))];
canonical(Other) -> [<<"?">>, field(iolist_to_binary(io_lib:format("~0p", [Other])))].

field(null) -> <<0:32>>;
field(B) when is_binary(B) -> [<<(byte_size(B)):32>>, B].

%% -- gen_server ---------------------------------------------------------------

init(Opts) ->
    process_flag(trap_exit, true),
    Dir = maps:get(dir, Opts, dir()),
    ok = filelib:ensure_path(Dir),
    File = file(Dir),
    ok = open(File),
    S0 = #{file => File, seq => 0, hash => ?ZERO},
    S = case fold(?LOG, fun lastof/2, {0, ?ZERO}) of
        {ok, {Seq, Hash}} -> S0#{seq := Seq, hash := Hash};
        {damaged, Why, {Seq, Hash}} -> salvage(S0#{seq := Seq, hash := Hash}, Why)
    end,
    logger:notice("[audit_log] ~s: ~b records", [File, maps:get(seq, S)]),
    {ok, S}.

handle_call({append, Actor, Action, Object, Data}, _From, #{seq := Seq0, hash := Prev} = S) ->
    Seq = Seq0 + 1,
    R0 = #{seq => Seq, ts => erlang:system_time(millisecond), actor => Actor, action => Action,
           object => Object, data => Data, data_hash => data_hash(Data), prev_hash => Prev},
    R = R0#{hash => record_hash(R0)},
    case disk_log:log(?LOG, R) of
        ok ->
            case disk_log:sync(?LOG) of
                ok -> {reply, {ok, Seq}, S#{seq := Seq, hash := maps:get(hash, R)}};
                {error, _} = E -> logger:error("[audit_log] sync failed: ~0p", [E]), {reply, E, S}
            end;
        {error, _} = E ->
            logger:error("[audit_log] cannot record ~s: ~0p", [Action, E]),
            {reply, E, S}
    end;
handle_call(current_file, _From, #{file := F} = S) ->
    {reply, F, S};
handle_call(head, _From, #{seq := Seq, hash := H} = S) ->
    {reply, {Seq, H}, S};
handle_call({list, From, Limit}, _From, S) ->
    {reply, take(?LOG, start, From, Limit, []), S}.

handle_cast(_Msg, S) -> {noreply, S}.
handle_info(_Msg, S) -> {noreply, S}.

terminate(_Reason, _S) ->
    _ = disk_log:sync(?LOG),
    _ = disk_log:close(?LOG),
    ok.

code_change(_Old, S, _Extra) -> {ok, S}.

%% -- Internal -----------------------------------------------------------------

open(File) ->
    case disk_log:open([{name, ?LOG}, {file, File}, {type, halt}, {format, internal}, {repair, true}]) of
        {ok, ?LOG} -> ok;
        {repaired, ?LOG, {recovered, R}, {badbytes, B}} ->
            logger:error("[audit_log] ~s was not closed cleanly: ~b records kept, ~b bad bytes dropped",
                         [File, R, B]),
            ok
    end.

%% Fold Fun(Terms, Acc) over the log's records in chunks, oldest first.
%% A chunk that cannot be read is read again one term at a time, so every
%% record before the damage is seen. {damaged, Why, Acc}: what follows the
%% records seen is not readable.
-spec fold(term(), fun(([term()], A) -> A), A) -> {ok, A} | {damaged, binary(), A}.
fold(Log, Fun, Acc) -> fold(Log, start, Fun, Acc, infinity).

fold(Log, Cont, Fun, Acc, N) ->
    case disk_log:chunk(Log, Cont, N) of
        eof -> {ok, Acc};
        {error, _} when N =:= infinity -> fold(Log, Cont, Fun, Acc, 1);
        {error, Why} -> {damaged, iolist_to_binary(io_lib:format("unreadable: ~0p", [Why])), Acc};
        {_Cont1, Terms, Bad} ->
            {damaged, iolist_to_binary(io_lib:format("~b unreadable bytes", [Bad])), Fun(Terms, Acc)};
        {Cont1, Terms} -> fold(Log, Cont1, Fun, Fun(Terms, Acc), N)
    end.

lastof(Terms, Acc) ->
    case [T || #{seq := _, hash := _} = T <- Terms] of
        [] -> Acc;
        Rs -> #{seq := Sq, hash := H} = lists:last(Rs), {Sq, H}
    end.

%% Keep the damaged file, carry its readable records into a new log, and
%% record the repair.
salvage(#{file := File, seq := Seq, hash := Hash} = S, Why) ->
    Good = case fold(?LOG, fun(Ts, Acc) -> lists:reverse(Ts, Acc) end, []) of
        {ok, Acc} -> lists:reverse(Acc);
        {damaged, _, Acc} -> lists:reverse(Acc)
    end,
    ok = disk_log:close(?LOG),
    Kept = File ++ ".damaged-" ++ integer_to_list(erlang:system_time(millisecond)),
    ok = file:rename(File, Kept),
    ok = open(File),
    ok = disk_log:log_terms(?LOG, Good),
    ok = disk_log:sync(?LOG),
    logger:error("[audit_log] ~s was damaged after record ~b (~s): kept as ~s, its ~b readable records carried over",
                 [File, Seq, Why, Kept, length(Good)]),
    Data = #{damaged_file => list_to_binary(filename:basename(Kept)), records_kept => length(Good),
             damaged_after_seq => Seq, reason => Why},
    {reply, {ok, _}, S1} = handle_call({append, <<"antodon">>, <<"audit.repaired">>, null, Data}, self(),
                                        S#{seq := Seq, hash := Hash}),
    S1.

take(_Log, _Cont, _From, 0, Acc) -> lists:reverse(Acc);
take(Log, Cont, From, Limit, Acc) ->
    case disk_log:chunk(Log, Cont) of
        eof -> lists:reverse(Acc);
        {error, _} -> lists:reverse(Acc);
        Chunk ->
            {Cont1, Terms} = case Chunk of {C, Ts} -> {C, Ts}; {C, Ts, _} -> {C, Ts} end,
            Keep = [T || #{seq := Sq} = T <- Terms, Sq >= From],
            {Now, Left} = case length(Keep) >= Limit of
                true -> {lists:sublist(Keep, Limit), 0};
                false -> {Keep, Limit - length(Keep)}
            end,
            take(Log, Cont1, From, Left, lists:reverse(Now, Acc))
    end.

bin(null) -> null;
bin(undefined) -> null;
bin(B) when is_binary(B) -> B;
bin(A) when is_atom(A) -> atom_to_binary(A);
bin(L) when is_list(L) -> unicode:characters_to_binary(L);
bin(T) -> iolist_to_binary(io_lib:format("~0p", [T])).
