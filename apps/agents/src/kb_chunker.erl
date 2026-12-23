%% kb_chunker.erl
%% Splits a document into chunks for the vector knowledge store.
%%
%% markdown: split into sections at ATX headings (# ... ######, ignoring
%%           headings inside ``` / ~~~ fences); each chunk's text starts with
%%           its heading path ("Maintenance > Pressure") so a chunk read on its
%%           own still says where it came from.
%% text:     no sections.
%% Then each section's paragraphs (blank-line separated) are packed into
%% chunks of at most chunk_size characters; consecutive chunks of a section
%% share about `overlap` characters. A paragraph longer than chunk_size is
%% split at word boundaries.
-module(kb_chunker).

-export([chunk/3, format_for/1]).

-define(DEFAULT_SIZE,    1500).
-define(DEFAULT_OVERLAP, 200).
-define(MIN_SIZE,        200).

-type chunk() :: #{text := binary(), heading := binary(), index := non_neg_integer()}.

-spec chunk(binary(), markdown | text, map()) -> [chunk()].
chunk(Text, Format, Opts) ->
    Size    = max(?MIN_SIZE, maps:get(chunk_size, Opts, ?DEFAULT_SIZE)),
    Overlap = max(0, min(maps:get(overlap, Opts, ?DEFAULT_OVERLAP), Size div 2)),
    Lines = binary:split(normalize(Text), <<"\n">>, [global]),
    Sections = case Format of
        markdown -> sections(Lines);
        text     -> [{[], Lines}]
    end,
    Raw = lists:append([[{Path, Body} || Body <- pack(paragraphs(SecLines), Size, Overlap)]
                        || {Path, SecLines} <- Sections]),
    [#{text => with_heading(Heading, Body), heading => Heading, index => I}
     || {I, {Path, Body}} <- lists:zip(lists:seq(0, length(Raw) - 1), Raw),
        Heading <- [heading_path(Path)]].

%% Pick a format from a file name or explicit hint.
-spec format_for(binary()) -> markdown | text.
format_for(Source) ->
    case string:lowercase(filename:extension(Source)) of
        Ext when Ext =:= <<".md">>; Ext =:= <<".markdown">> -> markdown;
        _ -> text
    end.

%% -- Sections ---------------------------------------------------------------

%% [{HeadingPath :: [binary()], Lines}] in document order.
sections(Lines) ->
    sections(Lines, [], false, [], [], []).

sections([], Path, _InFence, Cur, Acc, _) ->
    lists:reverse(add_section(Path, Cur, Acc));
sections([Line | Rest], Path, InFence, Cur, Acc, Stack) ->
    case {is_fence(Line), InFence} of
        {true, _} ->
            sections(Rest, Path, not InFence, [Line | Cur], Acc, Stack);
        {false, true} ->
            sections(Rest, Path, true, [Line | Cur], Acc, Stack);
        {false, false} ->
            case heading(Line) of
                {Level, Title} ->
                    Stack1 = [{L, T} || {L, T} <- Stack, L < Level] ++ [{Level, Title}],
                    sections(Rest, [T || {_, T} <- Stack1], false, [],
                             add_section(Path, Cur, Acc), Stack1);
                none ->
                    sections(Rest, Path, false, [Line | Cur], Acc, Stack)
            end
    end.

add_section(Path, CurRev, Acc) ->
    Lines = lists:reverse(CurRev),
    case lists:all(fun(L) -> string:trim(L) =:= <<>> end, Lines) of
        true  -> Acc;
        false -> [{Path, Lines} | Acc]
    end.

heading(Line) ->
    case re:run(Line, <<"^ {0,3}(#{1,6})[ \\t]+(.*?)[ \\t#]*$">>, [{capture, all_but_first, binary}, unicode]) of
        {match, [Hashes, Title]} when Title =/= <<>> -> {byte_size(Hashes), Title};
        _ -> none
    end.

is_fence(Line) ->
    re:run(Line, <<"^ {0,3}(```|~~~)">>) =/= nomatch.

heading_path(Path) ->
    iolist_to_binary(lists:join(<<" > ">>, Path)).

with_heading(<<>>, Body) -> Body;
with_heading(Heading, Body) -> <<Heading/binary, "\n\n", Body/binary>>.

%% -- Packing ----------------------------------------------------------------

paragraphs(Lines) ->
    Paras = re:split(iolist_to_binary(lists:join(<<"\n">>, Lines)), <<"\\n[ \\t]*\\n">>,
                     [{return, binary}, unicode]),
    [P || P0 <- Paras, P <- [string:trim(P0)], P =/= <<>>].

%% Greedy packing of paragraphs into chunks of =< Size characters.
pack(Paras, Size, Overlap) ->
    Pieces = lists:append([split_long(P, Size) || P <- Paras]),
    pack(Pieces, Size, Overlap, <<>>, []).

pack([], _Size, _Overlap, <<>>, Acc) ->
    lists:reverse(Acc);
pack([], _Size, _Overlap, Cur, Acc) ->
    lists:reverse([Cur | Acc]);
pack([P | Rest], Size, Overlap, <<>>, Acc) ->
    pack(Rest, Size, Overlap, P, Acc);
pack([P | Rest] = All, Size, Overlap, Cur, Acc) ->
    Joined = <<Cur/binary, "\n\n", P/binary>>,
    case string:length(Joined) =< Size of
        true  -> pack(Rest, Size, Overlap, Joined, Acc);
        false ->
            Tail = tail_words(Cur, Overlap),
            Fits = string:length(Tail) + 2 + string:length(P) =< Size,
            Next = case Tail of
                <<>>          -> <<>>;
                _ when Fits   -> Tail;
                _             -> <<>>
            end,
            case Next of
                <<>> -> pack(All, Size, Overlap, <<>>, [Cur | Acc]);
                _    -> pack(Rest, Size, Overlap, <<Next/binary, "\n\n", P/binary>>, [Cur | Acc])
            end
    end.

%% Split a paragraph longer than Size at word boundaries.
split_long(P, Size) ->
    case string:length(P) =< Size of
        true  -> [P];
        false -> words_into(string:lexemes(P, " \t\n"), Size, <<>>, [])
    end.

words_into([], _Size, <<>>, Acc) -> lists:reverse(Acc);
words_into([], _Size, Cur, Acc)  -> lists:reverse([Cur | Acc]);
words_into([W | Rest], Size, <<>>, Acc) ->
    case string:length(W) > Size of
        true  -> words_into(Rest, Size, <<>>, lists:reverse(hard_split(W, Size)) ++ Acc);
        false -> words_into(Rest, Size, W, Acc)
    end;
words_into([W | Rest] = All, Size, Cur, Acc) ->
    Joined = <<Cur/binary, " ", W/binary>>,
    case string:length(Joined) =< Size of
        true  -> words_into(Rest, Size, Joined, Acc);
        false -> words_into(All, Size, <<>>, [Cur | Acc])
    end.

hard_split(W, Size) ->
    case string:length(W) =< Size of
        true  -> [W];
        false -> [string:slice(W, 0, Size) | hard_split(string:slice(W, Size), Size)]
    end.

%% The last whole words of Bin, at most N characters.
tail_words(_Bin, 0) -> <<>>;
tail_words(Bin, N) ->
    Len = string:length(Bin),
    case Len =< N of
        true -> Bin;
        false ->
            Tail = string:slice(Bin, Len - N),
            case string:split(Tail, <<" ">>) of
                [_, Rest] -> string:trim(Rest);
                _         -> <<>>
            end
    end.

normalize(Text) ->
    binary:replace(unicode:characters_to_binary(Text), <<"\r\n">>, <<"\n">>, [global]).
