%% vecstore_text.erl — the words of a text, and how well they match a query.
%%
%% Words are runs of letters and digits, lowercased. A word of letters
%% followed by a number is also kept joined, so a tag is found however it is
%% written: "PT-101", "pt_101", "pt 101" and "PT101" all give "pt101".
%%
%% Ranking is BM25 (k1 = 1.2, b = 0.75). In a store of 10 texts or more, a
%% word found in more than half of them says little and is left out.
-module(vecstore_text).

-export([terms/1, counts/1, bm25/5]).

-define(K1, 1.2).
-define(B, 0.75).

%% The words of Text, in order, with the joined tags after the word they
%% start.
-spec terms(binary() | string()) -> [binary()].
terms(Text) when is_list(Text) ->
    terms(unicode:characters_to_binary(Text));
terms(Text) when is_binary(Text) ->
    Lower = string:lowercase(Text),
    case re:run(Lower, "[\\p{L}\\p{N}]+", [global, unicode, ucp, {capture, all, binary}]) of
        {match, Ms} -> join([W || [W] <- Ms]);
        nomatch -> []
    end;
terms(_) ->
    [].

join([A, B | Rest]) ->
    case letters(A) andalso digits(B) of
        true -> [A, <<A/binary, B/binary>> | join([B | Rest])];
        false -> [A | join([B | Rest])]
    end;
join(L) ->
    L.

letters(W) -> re:run(W, "^\\p{L}+$", [unicode, ucp]) =/= nomatch.
digits(W) -> re:run(W, "^[0-9]+$") =/= nomatch.

%% Each distinct word of Text with how often it occurs, and the text's
%% length in words.
-spec counts(binary()) -> {#{binary() => pos_integer()}, non_neg_integer()}.
counts(Text) ->
    Ts = terms(Text),
    {lists:foldl(fun(T, M) -> maps:update_with(T, fun(C) -> C + 1 end, 1, M) end, #{}, Ts), length(Ts)}.

%% One word's share of a text's score: Tf its count in the text, Df the
%% texts it occurs in, N the texts, Len the text's length, Avg the mean length.
-spec bm25(pos_integer(), pos_integer(), pos_integer(), non_neg_integer(), float()) -> float().
bm25(Tf, Df, N, Len, Avg) ->
    Idf = math:log(1 + (N - Df + 0.5) / (Df + 0.5)),
    Norm = case Avg > 0 of true -> Len / Avg; false -> 1.0 end,
    Idf * Tf * (?K1 + 1) / (Tf + ?K1 * (1 - ?B + ?B * Norm)).
