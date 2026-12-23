%% eagent_doc_extract.erl — the text of an uploaded file, for eagent_docs:
%% Markdown kept as it is, plain text, Word (.docx) and PDF, in Erlang.
%%
%%   docx  word/document.xml from the zip (OTP's zip): paragraphs, tabs and
%%         line breaks; Heading1..6 and Title styles become Markdown headings,
%%         list paragraphs "- " items, a table's cells one per line.
%%   pdf   eagent_pdf: the pages in order, each string through its font's
%%         ToUnicode map. When that gives no readable text (a scan, fonts that
%%         map codes to glyphs only), pdftotext is used when the host has it,
%%         else {error, ...} says so.
%%
%% A PDF or Word file is not kept: its text is (Word's as Markdown, a PDF's as text).
-module(eagent_doc_extract).

-export([extract/2, kind/2]).

-type kind() :: markdown | text | docx | pdf.

%% The kind of a file, from its content type, then its name, then its bytes.
-spec kind(binary() | undefined, binary()) -> kind().
kind(ContentType, Name) ->
    CT = case ContentType of B when is_binary(B) -> string:lowercase(B); _ -> <<>> end,
    Ext = string:lowercase(filename:extension(Name)),
    if
        Ext =:= <<".pdf">> -> pdf;
        Ext =:= <<".docx">> -> docx;
        Ext =:= <<".md">>; Ext =:= <<".markdown">> -> markdown;
        true ->
            case {binary:match(CT, <<"pdf">>), binary:match(CT, <<"wordprocessingml">>),
                  binary:match(CT, <<"markdown">>)} of
                {{_, _}, _, _} -> pdf;
                {_, {_, _}, _} -> docx;
                {_, _, {_, _}} -> markdown;
                _ -> text
            end
    end.

%% {ok, Text, Format}: the text, and the format it is kept in.
-spec extract(kind(), binary()) -> {ok, binary(), markdown | text} | {error, binary()}.
extract(markdown, Bin) -> utf8(Bin, markdown);
extract(text, Bin) -> utf8(Bin, text);
extract(docx, Bin) ->
    case catch zip:unzip(Bin, [memory, {file_list, ["word/document.xml"]}]) of
        {ok, [{_, Xml}]} -> {ok, docx_text(Xml), markdown};
        _ -> {error, <<"not a Word document (.docx): word/document.xml not found">>}
    end;
extract(pdf, <<"%PDF", _/binary>> = Bin) ->
    Text = try eagent_pdf:text(Bin) catch _:_ -> <<>> end,
    case readable(Text) of
        true -> {ok, Text, text};
        false -> pdftotext(Bin)
    end;
extract(pdf, _) ->
    {error, <<"not a PDF">>}.

utf8(Bin, Format) ->
    case unicode:characters_to_binary(Bin) of
        B when is_binary(B) -> {ok, B, Format};
        _ ->
            %% Latin-1 text, as older files often are
            case unicode:characters_to_binary(Bin, latin1) of
                B when is_binary(B) -> {ok, B, Format};
                _ -> {error, <<"the file is not text">>}
            end
    end.

%% -- docx ---------------------------------------------------------------------

docx_text(Xml) ->
    Body = case binary:split(Xml, <<"<w:body>">>) of [_, B] -> B; [B] -> B end,
    Paras = re:split(Body, <<"</w:p>">>, [{return, binary}]),
    Lines = [P || P <- [docx_para(X) || X <- Paras], P =/= skip],
    collapse_blank(iolist_to_binary(lists:join(<<"\n">>, Lines))).

docx_para(X) ->
    %% a table row's cells, joined: each cell's paragraphs end the cell here
    InRow = binary:match(X, <<"<w:tc>">>) =/= nomatch orelse binary:match(X, <<"<w:tc ">>) =/= nomatch,
    Text = docx_runs(X),
    Style = case re:run(X, <<"<w:pStyle w:val=\"([^\"]+)\"">>, [{capture, all_but_first, binary}]) of
        {match, [S]} -> string:lowercase(S);
        _ -> <<>>
    end,
    IsList = binary:match(X, <<"<w:numPr>">>) =/= nomatch,
    case {string:trim(Text), heading_level(Style)} of
        {<<>>, _} -> case InRow of true -> skip; false -> <<>> end;
        {T, N} when N > 0 -> [<<>>, lists:duplicate(N, $#), $\s, T, <<"\n">>];
        {T, _} when IsList -> [<<"- ">>, T];
        {T, _} when InRow -> T;
        {_, _} -> [Text, <<"\n">>]
    end.

heading_level(<<"title">>) -> 1;
heading_level(<<"heading", N/binary>>) ->
    case catch binary_to_integer(N) of I when is_integer(I), I >= 1, I =< 6 -> I; _ -> 0 end;
heading_level(_) -> 0.

%% the text of w:t elements, with w:tab and w:br in their places
docx_runs(X) ->
    case re:run(X, <<"<w:t(?:\\s[^>]*)?>([^<]*)</w:t>|<w:tab/>|<w:br/>|<w:cr/>">>,
                [global, {capture, all, binary}]) of
        {match, Ms} ->
            iolist_to_binary([case M of
                                  [<<"<w:tab/>">>] -> <<"\t">>;
                                  [<<"<w:br/>">>] -> <<"\n">>;
                                  [<<"<w:cr/>">>] -> <<"\n">>;
                                  [_, T] -> unescape(T)
                              end || M <- Ms]);
        nomatch -> <<>>
    end.

unescape(T) ->
    lists:foldl(fun({From, To}, Acc) -> binary:replace(Acc, From, To, [global]) end, T,
                [{<<"&lt;">>, <<"<">>}, {<<"&gt;">>, <<">">>}, {<<"&quot;">>, <<"\"">>},
                 {<<"&apos;">>, <<"'">>}, {<<"&amp;">>, <<"&">>}]).

collapse_blank(T) ->
    string:trim(re:replace(T, <<"\n{3,}">>, <<"\n\n">>, [global, {return, binary}])).

%% -- pdf ----------------------------------------------------------------------

%% Mostly letters, digits, spaces and punctuation: text a person can read.
readable(Text) ->
    Chars = string:to_graphemes(Text),
    N = length(Chars),
    N >= 20 andalso
        length([C || C <- Chars, is_integer(C), C >= 32 orelse C =:= $\n orelse C =:= $\t,
                     C < 16#FFFD, not (C >= 127 andalso C < 160)]) >= N * 9 div 10
        andalso length([C || C <- Chars, is_integer(C), (C >= $a andalso C =< $z) orelse (C >= $A andalso C =< $Z)
                                                        orelse C > 191]) >= N div 3.

%% The host's pdftotext (poppler), when there is one, for what eagent can't read.
pdftotext(Bin) ->
    case os:find_executable("pdftotext") of
        false ->
            {error, <<"no readable text in this PDF (a scan, or fonts eagent can't decode); "
                      "install pdftotext (poppler-utils) to read it">>};
        Exe ->
            Tmp = filename:join(tmp_dir(), "eagent-pdf-" ++ integer_to_list(erlang:unique_integer([positive]))),
            ok = file:write_file(Tmp ++ ".pdf", Bin),
            try
                Port = open_port({spawn_executable, Exe},
                                 [{args, ["-layout", "-enc", "UTF-8", Tmp ++ ".pdf", "-"]}, binary, exit_status,
                                  stderr_to_stdout]),
                case collect(Port, [], 60_000) of
                    {0, Out} ->
                        case readable(Out) of
                            true -> {ok, collapse_blank(Out), text};
                            false -> {error, <<"no readable text in this PDF (a scan needs OCR first)">>}
                        end;
                    {_, Out} -> {error, <<"pdftotext failed: ", (binary:part(Out, 0, min(200, byte_size(Out))))/binary>>}
                end
            after
                file:delete(Tmp ++ ".pdf")
            end
    end.

collect(Port, Acc, Timeout) ->
    receive
        {Port, {data, D}} -> collect(Port, [Acc | D], Timeout);
        {Port, {exit_status, S}} -> {S, iolist_to_binary(Acc)}
    after Timeout ->
        catch port_close(Port),
        {timeout, <<"timed out">>}
    end.

tmp_dir() ->
    case os:getenv("TMPDIR") of D when is_list(D), D =/= "" -> D; _ -> "/tmp" end.
