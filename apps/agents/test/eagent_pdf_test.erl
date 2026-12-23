%%% eagent_pdf_test.erl — PDFs as their makers write them: pages in the page
%%% tree's order, an embedded (Type0) font read through its 2-byte ToUnicode
%%% CMap, a simple font's 1-byte one, a word placed in pieces on one line,
%%% objects packed in an object stream, and text in a form XObject.
-module(eagent_pdf_test).
-include_lib("eunit/include/eunit.hrl").

-define(CMAP2, <<"/CIDInit /ProcSet findresource begin 12 dict begin begincmap\n"
                 "1 begincodespacerange <0000> <FFFF> endcodespacerange\n"
                 "2 beginbfchar <0003> <0020> <0011> <0412> endbfchar\n"
                 "1 beginbfrange <0024> <0026> <0061> endbfrange\n"
                 "1 beginbfrange <0030> <0031> [<00660069> <006C>] endbfrange\n"
                 "endcmap end end">>).
%% a simple font: its CMap says 2 bytes, its codes are one
-define(CMAP1, <<"1 begincodespacerange <0000> <FFFF> endcodespacerange\n"
                 "1 beginbfrange <0041> <005A> <0041> endbfrange\n1 beginbfchar <0020> <0020> endbfchar">>).

pages_fonts_test() ->
    %% page 2 is listed first in the file; the tree puts it second
    Page2 = <<"BT /F2 12 Tf 72 700 Td (SECOND PAGE) Tj ET">>,
    %% "abc fi l В" through the CMap; then "Grea" and "se" placed apart on one line
    Page1 = <<"BT /F1 12 Tf 1 0 0 1 72 720 Tm <00240025002600030030003100030011> Tj ET\n"
              "BT /F2 12 Tf 1 0 0 1 72 700 Tm (GREA) Tj 1 0 0 1 101 700 Tm (SE) Tj ET">>,
    Pdf = pdf([{1, <<"<< /Type /Catalog /Pages 2 0 R >>">>},
               {2, <<"<< /Type /Pages /Kids [4 0 R 3 0 R] /Count 2 /Resources << /Font << /F1 5 0 R /F2 7 0 R >> >> >>">>},
               {3, <<"<< /Type /Page /Parent 2 0 R /Contents 9 0 R >>">>},
               {4, <<"<< /Type /Page /Parent 2 0 R /Contents [8 0 R] >>">>},
               {5, <<"<< /Type /Font /Subtype /Type0 /ToUnicode 6 0 R >>">>},
               {6, {stream, ?CMAP2, true}},
               {7, <<"<< /Type /Font /Subtype /TrueType /ToUnicode 10 0 R >>">>},
               {8, {stream, Page1, true}},
               {9, {stream, Page2, false}},
               {10, {stream, ?CMAP1, false}}]),
    ?assertEqual(<<"abc fil В\nGREASE\n\nSECOND PAGE"/utf8>>, eagent_pdf:text(Pdf)).

object_stream_and_form_test() ->
    %% the catalog, pages and font in an object stream; the text in a form XObject
    Packed = [<<"<< /Type /Catalog /Pages 2 0 R >>">>,
              <<"<< /Type /Pages /Kids [3 0 R] /Count 1 >>">>,
              <<"<< /Type /Page /Parent 2 0 R /Contents 6 0 R /Resources << /XObject << /X1 7 0 R >> >> >>">>],
    {Head, Body, _} = lists:foldl(fun(O, {H, B, N}) ->
                                      {[H, integer_to_binary(N), " ", integer_to_binary(iolist_size(B)), " "],
                                       [B, O, "\n"], N + 1}
                                  end, {[], [], 1}, Packed),
    HeadBin = iolist_to_binary(Head),
    ObjStm = iolist_to_binary([HeadBin, Body]),
    Pdf = pdf([{5, {stream, ObjStm, true, <<"/Type /ObjStm /N 3 /First ", (integer_to_binary(byte_size(HeadBin)))/binary>>}},
               {6, {stream, <<"q /X1 Do Q">>, false}},
               {7, {stream, <<"BT /F1 9 Tf 0 0 Td (Seal kit SK-3.) Tj ET">>, true,
                    <<"/Type /XObject /Subtype /Form /Resources << /Font << /F1 8 0 R >> >>">>}},
               {8, <<"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>">>}]),
    ?assertEqual(<<"Seal kit SK-3.">>, eagent_pdf:text(Pdf)).

parse_test() ->
    ?assertEqual(#{<<"Type">> => {name, <<"Page">>}, <<"Kids">> => [{ref, 4}, {ref, 12}], <<"N">> => -1.5,
                   <<"S">> => {str, <<"a(b)">>}, <<"H">> => {str, <<"AB">>}, <<"B">> => true, <<"Z">> => null},
                 eagent_pdf:parse(<<"<</Type/Page/Kids[4 0 R 12 0 R]/N -1.5/S (a\\(b\\))/H <4142>/B true/Z null>>">>)).

%% A PDF of these objects: {Num, Dict} or {Num, {stream, Data, Compress[, DictEntries]}}.
pdf(Objs) ->
    iolist_to_binary([<<"%PDF-1.7\n">>,
                      [[integer_to_binary(N), <<" 0 obj\n">>, obj(O), <<"\nendobj\n">>] || {N, O} <- Objs],
                      <<"trailer\n<< /Root 1 0 R >>\n%%EOF\n">>]).

obj({stream, Data, Compress}) -> obj({stream, Data, Compress, <<>>});
obj({stream, Data0, Compress, Extra}) ->
    {Data, Filter} = case Compress of
        true -> {zlib:compress(Data0), <<" /Filter /FlateDecode">>};
        false -> {Data0, <<>>}
    end,
    [<<"<< ">>, Extra, <<" /Length ">>, integer_to_binary(byte_size(Data)), Filter, <<" >>\nstream\n">>, Data,
     <<"\nendstream">>];
obj(Dict) -> Dict.
