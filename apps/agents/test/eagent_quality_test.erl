%%% eagent_quality_test.erl — how an answer was founded, from the run.
-module(eagent_quality_test).
-include_lib("eunit/include/eunit.hrl").

-define(P, #{<<"metrics">> => [#{<<"name">> => <<"cabinet_temp_c">>, <<"unit">> => <<"°C"/utf8>>,
                                 <<"min">> => 2, <<"max">> => 8}]}).

metrics() -> #{tool => <<"device_metrics">>, result => {ok, <<"{}">>}}.
docs() -> #{tool => <<"knowledge_base_retrieval">>,
            result => {ok, <<"{\"results\":[{\"metadata\":{\"source\":\"VM-300 service manual.md\"}}]}">>}}.

read_and_stated_test() ->
    Q = eagent_quality:signals(<<"The cabinet is at 5.8 °C."/utf8>>, [metrics()], ?P),
    ?assertMatch(#{read_data := true, unfounded_value := false, used_docs := false, cited_source := null}, Q).

unfounded_test() ->
    %% a value with the metric's unit, nothing read
    ?assertMatch(#{unfounded_value := true}, eagent_quality:signals(<<"It is 5.8 °C now."/utf8>>, [], ?P)),
    %% the metric's name and a number
    ?assertMatch(#{unfounded_value := true}, eagent_quality:signals(<<"cabinet_temp_c is 6">>, [], ?P)),
    %% the normal range from the documentation is not a reading
    ?assertMatch(#{unfounded_value := false},
                 eagent_quality:signals(<<"The normal range is 2 to 8 °C."/utf8>>, [docs()], ?P)),
    %% unrelated numbers
    ?assertMatch(#{unfounded_value := false}, eagent_quality:signals(<<"Service every 6 months.">>, [], ?P)).

docs_test() ->
    ?assertMatch(#{used_docs := true, cited_source := true},
                 eagent_quality:signals(<<"According to the VM-300 service manual, clean the filter.">>, [docs()], ?P)),
    ?assertMatch(#{used_docs := true, cited_source := false},
                 eagent_quality:signals(<<"Clean the filter.">>, [docs()], ?P)).

unknown_test() ->
    ?assertMatch(#{said_unknown := true},
                 eagent_quality:signals(<<"I don't know; the documentation does not mention it.">>, [docs()], ?P)),
    ?assertMatch(#{said_unknown := false}, eagent_quality:signals(<<"It is fine.">>, [], ?P)),
    ?assertEqual(null, eagent_quality:signals(null, [], ?P)).

replay_steps_test() ->
    %% a replay passes its steps (#{tool}) only
    ?assertMatch(#{read_data := true}, eagent_quality:signals(<<"5.8 °C"/utf8>>, [#{tool => <<"device_metrics">>}], ?P)).
