%% eagent_pdf.erl — the text of a PDF, in Erlang, for eagent_doc_extract.
%%
%% The objects are read in file order (N G obj ... endobj), and those packed
%% in object streams (/ObjStm); streams are FlateDecode'd with zlib. Then the
%% pages, in the page tree's order (Catalog, /Pages, /Kids), each with its
%% resources (inherited from /Parent): every content stream is read for its
%% text operators (Tj, TJ, ', "), with the font each string is shown in
%% (Tf): a font's /ToUnicode CMap (bfchar, bfrange; 1- or 2-byte codes)
%% turns its codes into Unicode, as it must for embedded (CID) fonts; a
%% font without one is read as Latin-1. A line break on T*, Td, TD, Tm and
%% ET; a gap in TJ wider than a fifth of an em is a space. Form XObjects
%% (Do) are read where they are drawn, a few levels deep.
%%
%% Not read: encrypted PDFs, scans (no text: OCR first), and fonts whose
%% codes map to glyphs only (no /ToUnicode, a custom /Encoding): what comes
%% out then is not readable, and eagent_doc_extract says so.
-module(eagent_pdf).

-export([text/1, parse/1]).

-define(MAX_INFLATED, 64 * 1024 * 1024).
-define(MAX_DEPTH, 5).

%% -- the text ---------------------------------------------------------------------

-spec text(binary()) -> binary().
text(Bin) ->
    Objs = objects(Bin),
    case pages(Objs) of
        [] ->
            %% no page tree found: every stream that looks like content, in file order
            tidy(iolist_to_binary(lists:join(<<"\n">>, [content(S, #{}, Objs, #{}, 0)
                                                   || {_, {_, S}} <- lists:keysort(1, maps:to_list(Objs)),
                                                      is_binary(S)])));
        Pages ->
            Cache = #{},
            {Texts, _} = lists:mapfoldl(fun(P, C) -> page_text(P, Objs, C) end, Cache, Pages),
            iolist_to_binary(lists:join(<<"\n\n">>, [T || T <- Texts, T =/= <<>>]))
    end.

page_text(Page, Objs, Cache) ->
    Res = resources(Page, Objs, 0),
    {Fonts, Cache1} = fonts(Res, Objs, Cache),
    Streams = [S || R <- as_list(get(<<"Contents">>, Page)), {_, S} <- [deref_obj(R, Objs)], is_binary(S)],
    Text = content(iolist_to_binary(lists:join(<<"\n">>, Streams)), Fonts, Objs, Res, 0),
    {tidy(Text), Cache1}.

%% the page's resources, its own or its parents'
resources(_, _, Depth) when Depth > 20 -> #{};
resources(Page, Objs, Depth) ->
    case deref(get(<<"Resources">>, Page), Objs) of
        #{} = R -> R;
        _ -> case deref(get(<<"Parent">>, Page), Objs) of
                 #{} = Parent -> resources(Parent, Objs, Depth + 1);
                 _ -> #{}
             end
    end.

%% font name => CMap | latin1, for these resources
fonts(Res, Objs, Cache) ->
    case deref(get(<<"Font">>, Res), Objs) of
        #{} = Fs ->
            maps:fold(fun(Name, Ref, {Acc, C}) ->
                          {M, C1} = font_map(Ref, Objs, C),
                          {Acc#{Name => M}, C1}
                      end, {#{}, Cache}, Fs);
        _ -> {#{}, Cache}
    end.

font_map({ref, N} = Ref, Objs, Cache) ->
    case maps:find(N, Cache) of
        {ok, M} -> {M, Cache};
        error -> M = font_map1(deref(Ref, Objs), Objs), {M, Cache#{N => M}}
    end;
font_map(Font, Objs, Cache) -> {font_map1(Font, Objs), Cache}.

font_map1(#{} = Font, Objs) ->
    case deref_obj(get(<<"ToUnicode">>, Font), Objs) of
        {_, S} when is_binary(S) ->
            C = cmap(S),
            %% a simple font's codes are one byte, whatever its CMap says; a
            %% composite (Type0) font's are as wide as its CMap's
            case get(<<"Subtype">>, Font) of
                {name, <<"Type0">>} -> C;
                _ -> C#{bytes := 1}
            end;
        _ -> latin1
    end;
font_map1(_, _) -> latin1.

%% -- pages -------------------------------------------------------------------------

pages(Objs) ->
    Catalogs = [D || {D, _} <- maps:values(Objs), get(<<"Type">>, D) =:= {name, <<"Catalog">>}],
    Tree = case Catalogs of
        [C | _] -> kids(deref(get(<<"Pages">>, C), Objs), Objs, 0);
        [] -> []
    end,
    case Tree of
        [] -> [D || {_, {D, _}} <- lists:keysort(1, maps:to_list(Objs)), get(<<"Type">>, D) =:= {name, <<"Page">>}];
        _ -> Tree
    end.

kids(_, _, Depth) when Depth > 32 -> [];
kids(#{} = Node, Objs, Depth) ->
    case get(<<"Type">>, Node) of
        {name, <<"Page">>} -> [Node];
        _ -> lists:append([kids(deref(K, Objs), Objs, Depth + 1) || K <- as_list(get(<<"Kids">>, Node))])
    end;
kids(_, _, _) -> [].

%% -- content streams ------------------------------------------------------------------

%% The text a content stream shows, in the order it is drawn.
content(S, Fonts, Objs, Res, Depth) ->
    case binary:match(S, [<<"BT">>, <<"Do">>]) of
        nomatch -> <<>>;
        _ ->
            St = #{fonts => Fonts, font => latin1, objs => Objs, res => Res, depth => Depth, y => undefined, scale => 1},
            iolist_to_binary(lists:reverse(ops(S, [], [], St)))
    end.

ops(<<>>, _Stack, Out, _St) -> Out;
ops(<<$(, Rest/binary>>, Stack, Out, St) ->
    {Str, Rest1} = literal(Rest, 0, []),
    ops(Rest1, [{str, Str} | Stack], Out, St);
ops(<<"<<", Rest/binary>>, Stack, Out, St) -> ops(Rest, Stack, Out, St);
ops(<<">>", Rest/binary>>, Stack, Out, St) -> ops(Rest, Stack, Out, St);
ops(<<$<, Rest/binary>>, Stack, Out, St) ->
    case binary:split(Rest, <<">">>) of
        [Hex, Rest1] -> ops(Rest1, [{str, hex(Hex)} | Stack], Out, St);
        [_] -> Out
    end;
ops(<<$[, Rest/binary>>, Stack, Out, St) -> ops(Rest, ['[' | Stack], Out, St);
ops(<<$], Rest/binary>>, Stack, Out, St) ->
    {Items, Stack1} = lists:splitwith(fun(X) -> X =/= '[' end, Stack),
    ops(Rest, [{arr, lists:reverse(Items)} | tl_or_empty(Stack1)], Out, St);
ops(<<$%, Rest/binary>>, Stack, Out, St) ->
    case binary:split(Rest, [<<"\n">>, <<"\r">>]) of [_, R] -> ops(R, Stack, Out, St); [_] -> Out end;
ops(<<$/, Rest/binary>>, Stack, Out, St) ->
    {Name, Rest1} = token(Rest, <<>>),
    ops(Rest1, [{name, Name} | Stack], Out, St);
ops(<<C, Rest/binary>>, Stack, Out, St) when C =:= $\s; C =:= $\n; C =:= $\r; C =:= $\t; C =:= $\f; C =:= 0 ->
    ops(Rest, Stack, Out, St);
ops(Bin, Stack, Out, St) ->
    case token(Bin, <<>>) of
        {<<>>, <<_, Rest/binary>>} -> ops(Rest, Stack, Out, St);           %% a stray delimiter
        {<<>>, <<>>} -> Out;
        {Tok, Rest} -> op(Tok, Stack, Rest, Out, St)
    end.

op(<<"Tj">>, [{str, S} | _], Rest, Out, St) -> ops(Rest, [], [show(S, St) | Out], St);
op(<<"TJ">>, [{arr, Items} | _], Rest, Out, St) ->
    Parts = [case X of
                 {str, S} -> show(S, St);
                 {num, N} when N < -200 -> <<" ">>;
                 _ -> <<>>
             end || X <- Items],
    ops(Rest, [], [Parts | Out], St);
op(<<"'">>, [{str, S} | _], Rest, Out, St) -> ops(Rest, [], [show(S, St), <<"\n">> | Out], St);
op(<<"\"">>, [{str, S} | _], Rest, Out, St) -> ops(Rest, [], [show(S, St), <<"\n">> | Out], St);
op(<<"Tf">>, [_Size, {name, F} | _], Rest, Out, #{fonts := Fonts} = St) ->
    ops(Rest, [], Out, St#{font => maps:get(F, Fonts, latin1)});
%% a new line only where the text moves up or down: a run placed further
%% along the same line (Td 0, a Tm at the same height) is the same word
op(<<"Tm">>, [{num, F}, {num, _E}, {num, Dm} | _], Rest, Out, #{y := Y} = St) ->
    ops(Rest, [], [<<"\n">> || not same_line(F, Y)] ++ Out, St#{y => F, scale => Dm});
op(T, [{num, Ty}, {num, _Tx} | _], Rest, Out, #{y := Y, scale := Sc} = St) when T =:= <<"Td">>; T =:= <<"TD">> ->
    case Ty == 0 of
        true -> ops(Rest, [], Out, St);
        false -> ops(Rest, [], [<<"\n">> | Out], St#{y => case Y of undefined -> undefined; _ -> Y + Ty * Sc end})
    end;
op(T, _, Rest, Out, St) when T =:= <<"T*">>; T =:= <<"Td">>; T =:= <<"TD">>; T =:= <<"Tm">>; T =:= <<"ET">> ->
    ops(Rest, [], [<<"\n">> | Out], St#{y => undefined});
op(<<"Do">>, [{name, X} | _], Rest, Out, #{depth := D, objs := Objs, res := Res} = St) when D < ?MAX_DEPTH ->
    Text = case deref(get(<<"XObject">>, Res), Objs) of
        #{} = Xs ->
            case deref_obj(maps:get(X, Xs, null), Objs) of
                {#{} = XD, S} when is_binary(S) ->
                    case get(<<"Subtype">>, XD) of
                        {name, <<"Form">>} ->
                            XRes = case deref(get(<<"Resources">>, XD), Objs) of #{} = R -> R; _ -> Res end,
                            {XFonts, _} = fonts(XRes, Objs, #{}),
                            content(S, XFonts, Objs, XRes, D + 1);
                        _ -> <<>>
                    end;
                _ -> <<>>
            end;
        _ -> <<>>
    end,
    ops(Rest, [], [[<<"\n">>, Text, <<"\n">>] | Out], St);
op(T, Stack, Rest, Out, St) ->
    case number(T) of
        {ok, N} -> ops(Rest, [{num, N} | Stack], Out, St);
        error -> ops(Rest, [], Out, St)
    end.

show(S, #{font := latin1}) -> latin1(S);
show(S, #{font := #{bytes := N, map := M}}) -> decode(S, N, M, []).

decode(<<>>, _, _, Acc) -> lists:reverse(Acc);
decode(Bin, N, M, Acc) when byte_size(Bin) >= N ->
    <<Code:N/unit:8, Rest/binary>> = Bin,
    Missing = case N of 1 -> latin1(<<Code>>); _ -> <<>> end,
    decode(Rest, N, M, [maps:get(Code, M, Missing) | Acc]);
decode(_, _, _, Acc) -> lists:reverse(Acc).

same_line(_, undefined) -> false;
same_line(A, B) -> abs(A - B) < 0.5.

tl_or_empty([_ | T]) -> T;
tl_or_empty([]) -> [].

token(<<C, _/binary>> = Rest, Acc) when C =:= $\s; C =:= $\n; C =:= $\r; C =:= $\t; C =:= $\f; C =:= 0; C =:= $(;
                                        C =:= $); C =:= $[; C =:= $]; C =:= $<; C =:= $>; C =:= ${; C =:= $};
                                        C =:= $/; C =:= $% ->
    {Acc, Rest};
token(<<C, Rest/binary>>, Acc) -> token(Rest, <<Acc/binary, C>>);
token(<<>>, Acc) -> {Acc, <<>>}.

number(T) ->
    try {ok, binary_to_integer(T)}
    catch _:_ ->
        try {ok, binary_to_float(case T of <<$., _/binary>> -> <<"0", T/binary>>;
                                            <<$-, $., R/binary>> -> <<"-0.", R/binary>>;
                                            _ -> T end)}
        catch _:_ -> error
        end
    end.

%% a literal string's bytes: nested parentheses and backslash escapes
literal(<<>>, _, Acc) -> {list_to_binary(lists:reverse(Acc)), <<>>};
literal(<<$), Rest/binary>>, 0, Acc) -> {list_to_binary(lists:reverse(Acc)), Rest};
literal(<<$), Rest/binary>>, D, Acc) -> literal(Rest, D - 1, [$) | Acc]);
literal(<<$(, Rest/binary>>, D, Acc) -> literal(Rest, D + 1, [$( | Acc]);
literal(<<$\\, C, Rest/binary>>, D, Acc) ->
    case C of
        $n -> literal(Rest, D, [$\n | Acc]);
        $r -> literal(Rest, D, [$\r | Acc]);
        $t -> literal(Rest, D, [$\t | Acc]);
        $b -> literal(Rest, D, [$\b | Acc]);
        $f -> literal(Rest, D, [$\f | Acc]);
        $\n -> literal(Rest, D, Acc);
        $\r -> literal(case Rest of <<$\n, R/binary>> -> R; R -> R end, D, Acc);
        _ when C >= $0, C =< $7 ->
            {Oct, Rest1} = octal(<<C, Rest/binary>>, 0, 0),
            literal(Rest1, D, [Oct band 255 | Acc]);
        _ -> literal(Rest, D, [C | Acc])
    end;
literal(<<C, Rest/binary>>, D, Acc) -> literal(Rest, D, [C | Acc]).

octal(<<C, Rest/binary>>, N, V) when N < 3, C >= $0, C =< $7 -> octal(Rest, N + 1, V * 8 + C - $0);
octal(Rest, _, V) -> {V, Rest}.

hex(Hex0) ->
    Hex = << <<C>> || <<C>> <= Hex0, (C >= $0 andalso C =< $9) orelse (C >= $a andalso C =< $f)
                                      orelse (C >= $A andalso C =< $F) >>,
    binary:decode_hex(case byte_size(Hex) rem 2 of 0 -> Hex; 1 -> <<Hex/binary, "0">> end).

latin1(<<16#FE, 16#FF, U/binary>>) -> utf16(U);
latin1(B) -> unicode:characters_to_binary(B, latin1).

utf16(U) ->
    case unicode:characters_to_binary(U, {utf16, big}) of B when is_binary(B) -> B; _ -> <<>> end.

%% one line per line of text, no spaces at their ends (a blank line is
%% between pages)
tidy(T) ->
    T1 = re:replace(T, <<"[ \\t]*\\n[\\s]*">>, <<"\n">>, [global, unicode, {return, binary}]),
    string:trim(T1).

%% -- ToUnicode CMaps ----------------------------------------------------------------------

%% #{bytes := 1 | 2, map := #{Code => Utf8}}
cmap(S) ->
    Bytes = case re:run(S, <<"begincodespacerange\\s*<([0-9A-Fa-f]+)>">>, [{capture, all_but_first, binary}]) of
        {match, [H]} -> max(1, byte_size(H) div 2);
        nomatch -> 2
    end,
    Chars = blocks(S, <<"beginbfchar">>, <<"endbfchar">>),
    Ranges = blocks(S, <<"beginbfrange">>, <<"endbfrange">>),
    M1 = lists:foldl(fun(B, M) -> bfchar(B, M) end, #{}, Chars),
    M2 = lists:foldl(fun(B, M) -> bfrange(B, M) end, M1, Ranges),
    #{bytes => Bytes, map => M2}.

blocks(S, Begin, End) ->
    case binary:split(S, Begin) of
        [_, Rest] ->
            case binary:split(Rest, End) of
                [Block, Rest1] -> [Block | blocks(Rest1, Begin, End)];
                [_] -> []
            end;
        [_] -> []
    end.

bfchar(Block, M) ->
    case re:run(Block, <<"<([0-9A-Fa-f]+)>\\s*<([0-9A-Fa-f]*)>">>, [global, {capture, all_but_first, binary}]) of
        {match, Pairs} -> lists:foldl(fun([Src, Dst], A) -> A#{binary_to_integer(Src, 16) => utf16(hex(Dst))} end, M, Pairs);
        nomatch -> M
    end.

bfrange(Block, M) ->
    case re:run(Block, <<"<([0-9A-Fa-f]+)>\\s*<([0-9A-Fa-f]+)>\\s*(<[0-9A-Fa-f]*>|\\[[^\\]]*\\])">>,
                [global, {capture, all_but_first, binary}]) of
        {match, Rs} ->
            lists:foldl(fun([Lo0, Hi0, Dst], A) ->
                            Lo = binary_to_integer(Lo0, 16),
                            Hi = min(binary_to_integer(Hi0, 16), Lo + 65535),
                            case Dst of
                                <<"[", _/binary>> ->
                                    {match, Ds} = re:run(Dst, <<"<([0-9A-Fa-f]*)>">>, [global, {capture, all_but_first, binary}]),
                                    lists:foldl(fun({I, [D]}, A1) -> A1#{Lo + I => utf16(hex(D))} end, A,
                                                lists:zip(lists:seq(0, min(length(Ds), Hi - Lo + 1) - 1),
                                                          lists:sublist(Ds, Hi - Lo + 1)));
                                _ ->
                                    Start = hex(binary:part(Dst, 1, byte_size(Dst) - 2)),
                                    Len = byte_size(Start),
                                    <<Base:Len/unit:8>> = Start,
                                    lists:foldl(fun(I, A1) -> A1#{Lo + I => utf16(<<(Base + I):Len/unit:8>>)} end, A,
                                                lists:seq(0, Hi - Lo))
                            end
                        end, M, Rs);
        nomatch -> M
    end.

%% -- objects ---------------------------------------------------------------------------------

%% #{Num => {Dict | Value, Stream :: binary() | none}}: every object, those in
%% object streams too, streams decoded (none when they can't be).
-spec objects(binary()) -> map().
objects(Bin) ->
    Top = scan(Bin, 0, #{}),
    maps:fold(fun(_, {D, S}, Acc) when is_binary(S) ->
                      case get(<<"Type">>, D) of
                          {name, <<"ObjStm">>} -> maps:merge(objstm(D, S), Acc);
                          _ -> Acc
                      end;
                 (_, _, Acc) -> Acc
              end, Top, Top).

scan(Bin, From, Acc) ->
    case re:run(Bin, <<"(\\d+)\\s+\\d+\\s+obj\\b">>, [{offset, From}, {capture, [0, 1], index}]) of
        nomatch -> Acc;
        {match, [{P, L}, {NP, NL}]} ->
            Num = binary_to_integer(binary:part(Bin, NP, NL)),
            Start = P + L,
            {Value, After} = parse_at(Bin, Start),
            case stream_start(Bin, After) of
                {ok, DataStart} ->
                    Len = case get(<<"Length">>, Value) of N when is_integer(N), N >= 0 -> N; _ -> undefined end,
                    {Data, Next} = stream_data(Bin, DataStart, Len),
                    scan(Bin, Next, Acc#{Num => {Value, decode_stream(Value, Data)}});
                none ->
                    scan(Bin, max(After, Start), Acc#{Num => {Value, none}})
            end
    end.

stream_start(Bin, Pos) ->
    case skip_ws(Bin, Pos) of
        P when byte_size(Bin) >= P + 6 ->
            case binary:part(Bin, P, 6) of
                <<"stream">> ->
                    S = P + 6,
                    case Bin of
                        <<_:S/binary, "\r\n", _/binary>> -> {ok, S + 2};
                        <<_:S/binary, "\n", _/binary>> -> {ok, S + 1};
                        <<_:S/binary, "\r", _/binary>> -> {ok, S + 1};
                        _ -> {ok, S}
                    end;
                _ -> none
            end;
        _ -> none
    end.

stream_data(Bin, Start, Len) when is_integer(Len), Start + Len =< byte_size(Bin) ->
    case binary:match(Bin, <<"endstream">>, [{scope, {Start + Len, min(32, byte_size(Bin) - Start - Len)}}]) of
        {_, _} -> {binary:part(Bin, Start, Len), Start + Len};
        nomatch -> stream_data(Bin, Start, undefined)
    end;
stream_data(Bin, Start, _) ->
    case binary:match(Bin, <<"endstream">>, [{scope, {Start, byte_size(Bin) - Start}}]) of
        {E, _} -> {binary:part(Bin, Start, E - Start), E};
        nomatch -> {binary:part(Bin, Start, byte_size(Bin) - Start), byte_size(Bin)}
    end.

decode_stream(Dict, Data) ->
    Filters = [F || {name, F} <- as_list(get(<<"Filter">>, Dict))],
    case Filters of
        [] -> Data;
        [<<"FlateDecode">>] ->
            case inflate(Data) of
                {ok, D} -> unpredict(get(<<"DecodeParms">>, Dict), D);
                error -> none
            end;
        _ -> none
    end.

%% PNG predictors (xref and object streams use them)
unpredict(#{} = P, D) ->
    case {maps:get(<<"Predictor">>, P, 1), maps:get(<<"Columns">>, P, 1)} of
        {Pr, Cols} when is_integer(Pr), Pr >= 10, is_integer(Cols), Cols > 0 -> png(D, Cols, binary:copy(<<0>>, Cols), []);
        _ -> D
    end;
unpredict(_, D) -> D.

png(<<Type, Rest/binary>>, Cols, Prev, Acc) when byte_size(Rest) >= Cols ->
    <<Row:Cols/binary, Rest1/binary>> = Rest,
    Out = case Type of
        2 -> << <<((A + B) band 255)>> || {A, B} <- lists:zip(binary_to_list(Row), binary_to_list(Prev)) >>;
        _ -> Row                                                           %% 0 (none); others are rare here
    end,
    png(Rest1, Cols, Out, [Out | Acc]);
png(_, _, _, Acc) -> iolist_to_binary(lists:reverse(Acc)).

inflate(Data) ->
    Z = zlib:open(),
    try
        ok = zlib:inflateInit(Z),
        {ok, iolist_to_binary(inflate_loop(Z, zlib:safeInflate(Z, Data), [], 0))}
    catch _:_ -> error
    after zlib:close(Z)
    end.

inflate_loop(_Z, _, _Acc, Size) when Size > ?MAX_INFLATED -> throw(too_large);
inflate_loop(Z, {continue, Out}, Acc, Size) ->
    inflate_loop(Z, zlib:safeInflate(Z, []), [Acc | Out], Size + iolist_size(Out));
inflate_loop(_Z, {finished, Out}, Acc, _) -> [Acc | Out];
inflate_loop(_Z, {need_dictionary, _, _}, _, _) -> throw(dictionary).

%% the objects packed in an object stream: /N of them, their offsets first
objstm(D, S) ->
    try objstm1(D, S) catch _:_ -> #{} end.

objstm1(D, S) ->
    case {get(<<"N">>, D), get(<<"First">>, D)} of
        {N, First} when is_integer(N), is_integer(First), First =< byte_size(S) ->
            Head = binary:part(S, 0, First),
            Nums = [binary_to_integer(X) || X <- binary:split(Head, [<<" ">>, <<"\n">>, <<"\r">>], [global, trim_all])],
            Pairs = pairs(Nums),
            maps:from_list([{Num, {element(1, parse_at(S, First + Off)), none}} || {Num, Off} <- lists:sublist(Pairs, N),
                                                                                   First + Off < byte_size(S)]);
        _ -> #{}
    end.

pairs([A, B | T]) -> [{A, B} | pairs(T)];
pairs(_) -> [].

%% -- a PDF value ---------------------------------------------------------------------------

%% Value: #{Name => Value} | [Value] | {name, B} | {ref, N} | {str, B} | number | true | false | null
-spec parse(binary()) -> term().
parse(Bin) -> element(1, parse_at(Bin, 0)).

parse_at(Bin, Pos0) ->
    Pos = skip_ws(Bin, Pos0),
    case Bin of
        <<_:Pos/binary, "<<", _/binary>> -> dict(Bin, Pos + 2, #{});
        <<_:Pos/binary, "<", _/binary>> ->
            case binary:match(Bin, <<">">>, [{scope, {Pos, byte_size(Bin) - Pos}}]) of
                {E, _} -> {{str, hex(binary:part(Bin, Pos + 1, E - Pos - 1))}, E + 1};
                nomatch -> {null, byte_size(Bin)}
            end;
        <<_:Pos/binary, "[", _/binary>> -> array(Bin, Pos + 1, []);
        <<_:Pos/binary, "(", Rest/binary>> ->
            {S, Rest1} = literal(Rest, 0, []),
            {{str, S}, byte_size(Bin) - byte_size(Rest1)};
        <<_:Pos/binary, "/", Rest/binary>> ->
            {Name, Rest1} = token(Rest, <<>>),
            {{name, Name}, byte_size(Bin) - byte_size(Rest1)};
        <<_:Pos/binary, Rest/binary>> ->
            {Tok, Rest1} = token(Rest, <<>>),
            End = byte_size(Bin) - byte_size(Rest1),
            case {Tok, number(Tok)} of
                {<<>>, _} -> {null, min(byte_size(Bin), End + 1)};
                {<<"true">>, _} -> {true, End};
                {<<"false">>, _} -> {false, End};
                {_, {ok, N}} when is_integer(N) ->
                    %% "N G R" is a reference
                    case re:run(Rest1, <<"^\\s+\\d+\\s+R\\b">>, [{capture, first, index}]) of
                        {match, [{0, L}]} -> {{ref, N}, End + L};
                        _ -> {N, End}
                    end;
                {_, {ok, N}} -> {N, End};
                _ -> {null, End}
            end
    end.

dict(Bin, Pos0, Acc) ->
    Pos = skip_ws(Bin, Pos0),
    case Bin of
        <<_:Pos/binary, ">>", _/binary>> -> {Acc, Pos + 2};
        <<_:Pos/binary, "/", Rest/binary>> ->
            {Key, Rest1} = token(Rest, <<>>),
            {V, Next} = parse_at(Bin, byte_size(Bin) - byte_size(Rest1)),
            dict(Bin, Next, Acc#{Key => V});
        _ when Pos >= byte_size(Bin) -> {Acc, Pos};
        _ -> {_, Next} = parse_at(Bin, Pos), dict(Bin, max(Next, Pos + 1), Acc)
    end.

array(Bin, Pos0, Acc) ->
    Pos = skip_ws(Bin, Pos0),
    case Bin of
        <<_:Pos/binary, "]", _/binary>> -> {lists:reverse(Acc), Pos + 1};
        _ when Pos >= byte_size(Bin) -> {lists:reverse(Acc), Pos};
        _ -> {V, Next} = parse_at(Bin, Pos), array(Bin, max(Next, Pos + 1), [V | Acc])
    end.

skip_ws(Bin, Pos) when Pos >= byte_size(Bin) -> Pos;
skip_ws(Bin, Pos) ->
    case binary:at(Bin, Pos) of
        C when C =:= $\s; C =:= $\n; C =:= $\r; C =:= $\t; C =:= $\f; C =:= 0 -> skip_ws(Bin, Pos + 1);
        $% -> case binary:match(Bin, [<<"\n">>, <<"\r">>], [{scope, {Pos, byte_size(Bin) - Pos}}]) of
                  {E, _} -> skip_ws(Bin, E);
                  nomatch -> byte_size(Bin)
              end;
        _ -> Pos
    end.

%% -- helpers ---------------------------------------------------------------------------------

get(K, #{} = D) -> maps:get(K, D, null);
get(_, _) -> null.

deref({ref, _} = R, Objs) -> element(1, deref_obj(R, Objs));
deref(V, _) -> V.

deref_obj({ref, N}, Objs) ->
    case maps:find(N, Objs) of
        {ok, {V, S}} -> {V, S};
        error -> {null, none}
    end;
deref_obj(V, _) -> {V, none}.

as_list(L) when is_list(L) -> L;
as_list(null) -> [];
as_list(V) -> [V].
