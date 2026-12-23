%% eagent_jcs: JSON canonicalization (JCS, RFC 8785), for the bodies the agent
%% network's statements hash (a grant's terms, a proposal): the same object
%% always gives the same bytes, so its SHA-256 can be signed.
%%
%% Values: maps with binary keys, lists, UTF-8 binaries, integers, true,
%% false, null. Keys are sorted by their UTF-16 code units; strings escape
%% only '"', '\' and control characters (as ECMAScript's JSON.stringify).
%% Floats are refused: the network's amounts are decimal strings.
-module(eagent_jcs).
-export([encode/1, sha256_hex/1]).

-spec encode(term()) -> binary().
encode(V) -> iolist_to_binary(enc(V)).

-spec sha256_hex(term()) -> binary().
sha256_hex(V) -> binary:encode_hex(crypto:hash(sha256, encode(V)), lowercase).

enc(null) -> <<"null">>;
enc(true) -> <<"true">>;
enc(false) -> <<"false">>;
enc(I) when is_integer(I) -> integer_to_binary(I);
enc(B) when is_binary(B) -> [$", esc(B), $"];
enc(L) when is_list(L) -> [$[, lists:join($,, [enc(X) || X <- L]), $]];
enc(M) when is_map(M) ->
    Keys = lists:sort(fun(A, B) -> utf16(A) =< utf16(B) end, [key(K) || K <- maps:keys(M)]),
    [${, lists:join($,, [[enc(K), $:, enc(val(M, K))] || K <- Keys]), $}];
enc(F) when is_float(F) -> error({jcs_float_refused, F});
enc(A) when is_atom(A) -> enc(atom_to_binary(A));
enc(Other) -> error({jcs_unsupported, Other}).

key(K) when is_binary(K) -> K;
key(K) when is_atom(K) -> atom_to_binary(K).

val(M, K) ->
    case maps:find(K, M) of
        {ok, V} -> V;
        error -> maps:get(binary_to_existing_atom(K), M)
    end.

utf16(B) -> unicode:characters_to_binary(B, utf8, {utf16, big}).

esc(B) -> [esc_c(C) || <<C/utf8>> <= B].

esc_c($") -> <<"\\\"">>;
esc_c($\\) -> <<"\\\\">>;
esc_c($\b) -> <<"\\b">>;
esc_c($\f) -> <<"\\f">>;
esc_c($\n) -> <<"\\n">>;
esc_c($\r) -> <<"\\r">>;
esc_c($\t) -> <<"\\t">>;
esc_c(C) when C < 16#20 -> io_lib:format("\\u~4.16.0b", [C]);
esc_c(C) -> <<C/utf8>>.
