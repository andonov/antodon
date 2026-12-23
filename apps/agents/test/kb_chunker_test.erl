%%% kb_chunker_test.erl
-module(kb_chunker_test).
-include_lib("eunit/include/eunit.hrl").

-define(DOC, <<"# X200 Pump\n\nIntro.\n\n## Maintenance\n\n### Pressure\n\n"
               "Above 6 bar close the bypass valve.\n\n```\n# not a heading\n```\n\n"
               "## Errors\n\nE12: probe disconnected.\n">>).

heading_paths_test() ->
    Chunks = kb_chunker:chunk(?DOC, markdown, #{}),
    ?assertEqual([<<"X200 Pump">>, <<"X200 Pump > Maintenance > Pressure">>, <<"X200 Pump > Errors">>],
                 [H || #{heading := H} <- Chunks]),
    ?assertEqual([0, 1, 2], [I || #{index := I} <- Chunks]).

text_starts_with_heading_test() ->
    [_, #{text := T} | _] = kb_chunker:chunk(?DOC, markdown, #{}),
    ?assertMatch(<<"X200 Pump > Maintenance > Pressure\n\nAbove 6 bar", _/binary>>, T).

fenced_hash_is_not_a_heading_test() ->
    [_, #{text := T} | _] = kb_chunker:chunk(?DOC, markdown, #{}),
    ?assertNotEqual(nomatch, binary:match(T, <<"# not a heading">>)).

text_format_has_no_sections_test() ->
    [#{heading := H, text := T}] = kb_chunker:chunk(<<"# Not special\n\nbody">>, text, #{}),
    ?assertEqual(<<>>, H),
    ?assertEqual(<<"# Not special\n\nbody">>, T).

chunks_respect_size_test() ->
    Para = iolist_to_binary(lists:join(<<" ">>, lists:duplicate(60, <<"word">>))),  %% 299 chars
    Doc = iolist_to_binary(lists:join(<<"\n\n">>, lists:duplicate(10, Para))),
    Chunks = kb_chunker:chunk(Doc, text, #{chunk_size => 700, overlap => 100}),
    ?assert(length(Chunks) > 1),
    [?assert(string:length(T) =< 700) || #{text := T} <- Chunks].

overlap_carries_tail_words_test() ->
    Paras = [<<"alpha one two three">>, <<"beta four five six">>, <<"gamma seven eight nine">>],
    Doc = iolist_to_binary(lists:join(<<"\n\n">>, Paras)),
    [#{text := A}, #{text := B} | _] = kb_chunker:chunk(Doc, text, #{chunk_size => 200, overlap => 0}) ++
                                         [#{text => <<>>}, #{text => <<>>}],
    ?assertEqual(Doc, A),          %% fits in one chunk
    ?assertEqual(<<>>, B),
    Long = binary:copy(<<"abc ">>, 100),                                        %% 400 chars
    [#{text := C1}, #{text := C2} | _] = kb_chunker:chunk(<<Long/binary, "\n\nTAIL">>, text,
                                                           #{chunk_size => 400, overlap => 20}),
    ?assertEqual(<<"abc">>, binary:part(C2, 0, 3)),                             %% overlap from C1
    ?assertNotEqual(nomatch, binary:match(C2, <<"TAIL">>)),
    ?assert(string:length(C1) =< 400).

long_paragraph_split_at_words_test() ->
    Para = binary:copy(<<"lorem ">>, 200),
    Chunks = kb_chunker:chunk(Para, text, #{chunk_size => 250, overlap => 0}),
    [begin
         ?assert(string:length(T) =< 250),
         ?assertEqual(nomatch, binary:match(T, <<"lore ">>))
     end || #{text := T} <- Chunks].

crlf_and_blank_line_variants_test() ->
    Doc = <<"# T\r\n\r\nfirst\r\n   \r\nsecond\r\n">>,
    [#{text := T}] = kb_chunker:chunk(Doc, markdown, #{}),
    ?assertEqual(<<"T\n\nfirst\n\nsecond">>, T).

format_for_test() ->
    ?assertEqual(markdown, kb_chunker:format_for(<<"docs/Manual.MD">>)),
    ?assertEqual(text, kb_chunker:format_for(<<"notes.txt">>)),
    ?assertEqual(text, kb_chunker:format_for(<<"README">>)).
