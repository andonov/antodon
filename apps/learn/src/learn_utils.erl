%% learn_utils.erl — Shared utilities
%%
%% UUID v4 generation, binary helpers, iso8601 timestamps.

-module(learn_utils).

-export([check_outbound/1, 
    new_id/0,
    ms_to_iso8601/1,
    now_iso8601/0,
    short_id/1,
    truncate/2,
    atom_to_binary/1,
    binary_to_atom/1
]).

%% ---------------------------------------------------------------------------
%% UUID v4
%% ---------------------------------------------------------------------------

-spec new_id() -> binary().
new_id() ->
    <<A:32, B:16, C:16, D:16, E:48>> = crypto:strong_rand_bytes(16),
    %% Set version (4) and variant (10xx) bits
    C1 = (C band 16#0fff) bor 16#4000,
    D1 = (D band 16#3fff) bor 16#8000,
    iolist_to_binary(io_lib:format(
        "~8.16.0b-~4.16.0b-~4.16.0b-~4.16.0b-~12.16.0b",
        [A, B, C1, D1, E])).

%% ---------------------------------------------------------------------------
%% short_id/1 — first 8 chars of a UUID for display
%% ---------------------------------------------------------------------------

%% ---------------------------------------------------------------------------
%% check_outbound/1 — local-only mode when running in one node with
%% with the agents app: its outbound_policy decides; standalone agentlearn allows all.
%% ---------------------------------------------------------------------------

-spec check_outbound(string() | binary()) -> ok | {error, term()}.
check_outbound(Url) ->
    case code:ensure_loaded(outbound_policy) of
        {module, outbound_policy} -> outbound_policy:check_url(Url);
        _                         -> ok
    end.

-spec short_id(binary()) -> binary().
short_id(Id) when byte_size(Id) >= 8 ->
    binary:part(Id, 0, 8);
short_id(Id) -> Id.

%% ---------------------------------------------------------------------------
%% Timestamps
%% ---------------------------------------------------------------------------

-spec ms_to_iso8601(integer()) -> binary().
ms_to_iso8601(Ms) ->
    Secs     = Ms div 1000,
    {{Y,Mo,D},{H,Mi,S}} = calendar:gregorian_seconds_to_datetime(
        Secs + calendar:datetime_to_gregorian_seconds({{1970,1,1},{0,0,0}})),
    Frac = Ms rem 1000,
    iolist_to_binary(io_lib:format(
        "~4..0w-~2..0w-~2..0wT~2..0w:~2..0w:~2..0w.~3..0wZ",
        [Y,Mo,D,H,Mi,S,Frac])).

-spec now_iso8601() -> binary().
now_iso8601() ->
    ms_to_iso8601(erlang:system_time(millisecond)).

%% ---------------------------------------------------------------------------
%% truncate/2 — truncate a binary to at most N bytes, appending "..."
%% ---------------------------------------------------------------------------

-spec truncate(binary(), non_neg_integer()) -> binary().
truncate(B, N) when byte_size(B) =< N -> B;
truncate(B, N) ->
    <<(binary:part(B, 0, N - 3))/binary, "...">>.

%% ---------------------------------------------------------------------------
%% atom_to_binary / binary_to_atom  (delegators for OTP version compat)
%% ---------------------------------------------------------------------------

atom_to_binary(A) when is_atom(A)   -> erlang:atom_to_binary(A, utf8);
atom_to_binary(B) when is_binary(B) -> B.

binary_to_atom(B) when is_binary(B) -> erlang:binary_to_atom(B, utf8);
binary_to_atom(A) when is_atom(A)   -> A.
