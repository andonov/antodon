%% eagent_doc_edit.erl — the edits a document takes (eagent_docs), as pure
%% functions on its text, so a person's edit, an agent's and an approved one
%% all change a text the same way:
%%
%%   replace       the whole text
%%   section       a Markdown section's body (the lines under its heading, up
%%                 to the next heading of the same or a higher level); the
%%                 heading is matched without its #s, case and spaces
%%   find_replace  a passage, exactly as written; one that occurs more than
%%                 once needs all => true, so an edit never lands in the wrong
%%                 place
%%   append        text added at the end (under a heading when one is given)
%%
%% section/2 reads one section; sections/1 lists the headings.
-module(eagent_doc_edit).

-export([edit/2, section/2, sections/1, describe/1]).

-type edit() :: #{op := binary(), _ => _}.

%% Change Text by Edit; {error, Why} says what to fix (for a person or a model).
-spec edit(binary(), edit()) -> {ok, binary()} | {error, binary()}.
edit(_Text, #{op := <<"replace">>, text := New}) when is_binary(New) ->
    {ok, New};
edit(Text, #{op := <<"section">>, section := Heading, text := Body}) when is_binary(Heading), is_binary(Body) ->
    Lines = lines(Text),
    case find_section(Lines, Heading) of
        {ok, Start, End} ->
            {Before, Rest} = lists:split(Start + 1, Lines),
            {_Old, After} = lists:split(End - Start - 1, Rest),
            {ok, join(Before ++ [<<>>] ++ body_lines(Body) ++ spacer(After) ++ After)};
        {error, _} = E -> E
    end;
edit(Text, #{op := <<"find_replace">>, find := Find, replace := Repl} = E) when is_binary(Find), is_binary(Repl) ->
    All = maps:get(all, E, false) =:= true,
    case {Find, binary:matches(Text, Find)} of
        {<<>>, _} -> {error, <<"find is empty">>};
        {_, []} -> {error, <<"the text to find is not in the document (it must match exactly, spaces and line breaks too)">>};
        {_, [_]} -> {ok, binary:replace(Text, Find, Repl)};
        {_, Ms} when All -> _ = Ms, {ok, binary:replace(Text, Find, Repl, [global])};
        {_, Ms} -> {error, iolist_to_binary(io_lib:format("the text to find occurs ~b times: give more of it so it "
                                                          "occurs once, or set all to replace every one", [length(Ms)]))}
    end;
edit(Text, #{op := <<"append">>, text := Add} = E) when is_binary(Add) ->
    case maps:get(section, E, undefined) of
        H when is_binary(H), H =/= <<>> ->
            Lines = lines(Text),
            case find_section(Lines, H) of
                {ok, _Start, End} ->
                    {Before, After} = lists:split(End, Lines),
                    {ok, join(trim_blank_end(Before) ++ [<<>>] ++ body_lines(Add) ++ spacer(After) ++ After)};
                {error, _} = Err -> Err
            end;
        _ ->
            Base = string:trim(Text, trailing, "\n"),
            {ok, case Base of <<>> -> Add; _ -> <<Base/binary, "\n\n", Add/binary>> end}
    end;
edit(_, #{op := Op}) ->
    {error, <<"unknown edit: ", (to_bin(Op))/binary, " (replace, section, find_replace or append)">>};
edit(_, _) ->
    {error, <<"an edit needs op and its fields">>}.

%% One section: its heading line and its body.
-spec section(binary(), binary()) -> {ok, binary()} | {error, binary()}.
section(Text, Heading) ->
    Lines = lines(Text),
    case find_section(Lines, Heading) of
        {ok, Start, End} -> {ok, join(lists:sublist(Lines, Start + 1, End - Start))};
        {error, _} = E -> E
    end.

%% The document's headings, in order: [#{level, heading}].
-spec sections(binary()) -> [#{level := 1..6, heading := binary()}].
sections(Text) ->
    [#{level => L, heading => H} || {_, {L, H}} <- headings(lines(Text))].

%% A short description of an edit, for an approval request or a version note.
-spec describe(edit()) -> binary().
describe(#{op := <<"replace">>, text := T}) ->
    iolist_to_binary(io_lib:format("replace the whole text (~b characters)", [string:length(T)]));
describe(#{op := <<"section">>, section := H}) -> <<"rewrite the section \"", H/binary, "\"">>;
describe(#{op := <<"find_replace">>, find := F, replace := R}) ->
    <<"replace \"", (clip(F))/binary, "\" with \"", (clip(R))/binary, "\"">>;
describe(#{op := <<"append">>, section := H}) when is_binary(H), H =/= <<>> -> <<"add to the section \"", H/binary, "\"">>;
describe(#{op := <<"append">>}) -> <<"add text at the end">>;
describe(_) -> <<"edit">>.

%% -- internal ---------------------------------------------------------------

lines(Text) -> binary:split(binary:replace(Text, <<"\r\n">>, <<"\n">>, [global]), <<"\n">>, [global]).

join(Lines) -> iolist_to_binary(lists:join(<<"\n">>, Lines)).

body_lines(Body) -> lines(string:trim(Body, both, "\n")).

%% a blank line before the next heading, if the body doesn't end with one
spacer([]) -> [];
spacer(_) -> [<<>>].

trim_blank_end(Lines) ->
    lists:reverse(lists:dropwhile(fun(L) -> string:trim(L) =:= <<>> end, lists:reverse(Lines))).

%% {Start, End}: the heading's line index (0-based), and the index of the
%% first line after its section.
find_section(Lines, Heading) ->
    Want = norm(Heading),
    Hs = headings(Lines),
    case [{I, L} || {I, {L, H}} <- Hs, norm(H) =:= Want] of
        [{Start, Level}] ->
            End = case [I || {I, {L, _}} <- Hs, I > Start, L =< Level] of
                [Next | _] -> Next;
                [] -> length(Lines)
            end,
            {ok, Start, End};
        [] ->
            {error, iolist_to_binary(["no section \"", Heading, "\"; the document's sections: ",
                                      lists:join(<<", ">>, [H || {_, {_, H}} <- Hs])])};
        _ ->
            {error, <<"more than one section is called \"", Heading/binary, "\"">>}
    end.

%% [{LineIndex, {Level, Heading}}], outside ``` and ~~~ fences.
headings(Lines) ->
    {_, _, Acc} = lists:foldl(
        fun(Line, {I, InFence, Acc}) ->
            T = string:trim(Line, leading),
            case is_fence(T) of
                true -> {I + 1, not InFence, Acc};
                false when InFence -> {I + 1, InFence, Acc};
                false ->
                    case re:run(Line, <<"^(#{1,6})\\s+(.*?)\\s*#*\\s*$">>, [unicode, {capture, all_but_first, binary}]) of
                        {match, [Hashes, H]} when H =/= <<>> -> {I + 1, InFence, [{I, {byte_size(Hashes), H}} | Acc]};
                        _ -> {I + 1, InFence, Acc}
                    end
            end
        end, {0, false, []}, Lines),
    lists:reverse(Acc).

is_fence(<<"```", _/binary>>) -> true;
is_fence(<<"~~~", _/binary>>) -> true;
is_fence(_) -> false.

norm(H) ->
    S = string:lowercase(string:trim(H)),
    T = string:trim(re:replace(S, <<"^#+\\s*">>, <<>>, [unicode, {return, binary}])),
    re:replace(T, <<"\\s+">>, <<" ">>, [global, unicode, {return, binary}]).

clip(B) ->
    case string:length(B) > 60 of
        true -> <<(string:slice(B, 0, 60))/binary, "…"/utf8>>;
        false -> B
    end.

to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A) -> atom_to_binary(A);
to_bin(T) -> iolist_to_binary(io_lib:format("~0p", [T])).
