-module(openai_chat_sanitize_test).
-include_lib("eunit/include/eunit.hrl").

%% Lists of strings stay JSON arrays (a schema's "required" and "enum").

list_of_binaries_stays_a_list_test() ->
    ?assertEqual([<<"small">>, <<"medium">>, <<"large">>],
                 openai_chat:sanitize_for_json([<<"small">>, <<"medium">>, <<"large">>])),
    S = #{<<"type">> => <<"object">>, <<"required">> => [<<"a">>, <<"b">>],
          <<"properties">> => #{<<"size">> => #{<<"enum">> => [<<"x">>, <<"y">>]}}},
    ?assertEqual(S, openai_chat:sanitize_for_json(S)),
    ?assertEqual(<<"[\"a\",\"b\"]">>, jsx:encode(openai_chat:sanitize_for_json([<<"a">>, <<"b">>]))).

charlist_becomes_a_string_test() ->
    ?assertEqual(<<"hello">>, openai_chat:sanitize_for_json("hello")),
    ?assertEqual(<<"héllo"/utf8>>, openai_chat:sanitize_for_json("héllo")).

other_lists_test() ->
    ?assertEqual([], openai_chat:sanitize_for_json([])),
    ?assertEqual([1, 2, 300000], openai_chat:sanitize_for_json([1, 2, 300000])),
    ?assertEqual([#{<<"a">> => 1}], openai_chat:sanitize_for_json([#{<<"a">> => 1}])).
