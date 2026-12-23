-module(agent_instance_tool_text_test).
-include_lib("eunit/include/eunit.hrl").

%% A tool's plain-text result reaches the model as text (not JSON: a
%% directory listing, grep output); JSON results are still sanitized.

msg(Result) ->
    maps:get(<<"content">>, agent_instance:tool_message(#{<<"id">> => <<"c1">>}, {<<"c1">>, Result})).

plain_text_long_test() ->
    Text = iolist_to_binary(lists:duplicate(40, <<"frontend/src/components/X.tsx:12: case 'valve':\n">>)),
    ?assertEqual(Text, msg(Text)).

plain_text_short_test() ->
    ?assertEqual(<<"no match">>, msg(<<"no match">>)).

json_still_sanitized_test() ->
    J = jsx:encode(#{<<"id">> => <<"t_1">>, <<"body">> => binary:copy(<<"x">>, 200)}),
    ?assertMatch(#{<<"id">> := <<"t_1">>}, jsx:decode(msg(J), [return_maps])).

long_text_cut_at_its_own_limit_test() ->
    Text = binary:copy(<<"0123456789">>, 3000),
    Out = msg(Text),
    ?assert(byte_size(Out) > 24000 andalso byte_size(Out) < 24100),
    ?assertMatch({_, _}, binary:match(Out, <<"[... cut">>)).

mcp_content_text_test() ->
    Text = iolist_to_binary(lists:duplicate(20, <<"a line of text, not JSON\n">>)),
    ?assertEqual(Text, msg({ok, #{<<"content">> => [#{<<"type">> => <<"text">>, <<"text">> => Text}]}})).

max_tool_rounds_test() ->
    os:unsetenv("EAGENT_MAX_TOOL_ROUNDS"),
    ?assertEqual(5, agent_instance:max_tool_rounds()),
    os:putenv("EAGENT_MAX_TOOL_ROUNDS", "12"), ?assertEqual(12, agent_instance:max_tool_rounds()),
    os:putenv("EAGENT_MAX_TOOL_ROUNDS", "99"), ?assertEqual(5, agent_instance:max_tool_rounds()),
    os:putenv("EAGENT_MAX_TOOL_ROUNDS", "x"), ?assertEqual(5, agent_instance:max_tool_rounds()),
    os:unsetenv("EAGENT_MAX_TOOL_ROUNDS").
