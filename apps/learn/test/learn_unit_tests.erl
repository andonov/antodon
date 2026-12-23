%% learn_unit_tests.erl — EUnit tests for pure functions
%%
%% Run: rebar3 eunit --module learn_unit_tests
%%
%% Zero external dependencies — no mem0, no vLLM, no network.

-module(learn_unit_tests).
-include_lib("eunit/include/eunit.hrl").
-include("learn.hrl").

%% ---------------------------------------------------------------------------
%% learn_utils
%% ---------------------------------------------------------------------------

utils_test_() ->
    [
        {"new_id generates a 36-char UUID v4", fun() ->
            Id = learn_utils:new_id(),
            ?assertEqual(36, byte_size(Id)),
            %% Version nibble must be '4'
            <<_:14/binary, Version:1/binary, _/binary>> = Id,
            ?assertEqual(<<"4">>, Version)
        end},

        {"new_id is unique across calls", fun() ->
            Ids = [learn_utils:new_id() || _ <- lists:seq(1, 100)],
            ?assertEqual(100, length(lists:usort(Ids)))
        end},

        {"ms_to_iso8601 formats correctly", fun() ->
            Ms  = 0,  %% 1970-01-01T00:00:00.000Z
            Iso = learn_utils:ms_to_iso8601(Ms),
            ?assertMatch(<<"1970-01-01T", _/binary>>, Iso)
        end},

        {"short_id returns first 8 chars", fun() ->
            Id    = <<"abcdef12-0000-4000-8000-000000000000">>,
            Short = learn_utils:short_id(Id),
            ?assertEqual(<<"abcdef12">>, Short)
        end},

        {"truncate clips long binaries", fun() ->
            Long  = <<"hello world this is a long string">>,
            Short = learn_utils:truncate(Long, 10),
            ?assertEqual(10, byte_size(Short)),
            ?assertMatch(<<"hello w...">>, Short)
        end},

        {"truncate leaves short binaries unchanged", fun() ->
            B = <<"hi">>,
            ?assertEqual(B, learn_utils:truncate(B, 100))
        end}
    ].

%% ---------------------------------------------------------------------------
%% learn_statistical_validator — pure math, no LLM
%% ---------------------------------------------------------------------------

welch_test_() ->
    Mod = learn_statistical_validator,
    [
        {"identical distributions → 0.5 confidence", fun() ->
            A = [0.5, 0.5, 0.5, 0.5, 0.5],
            B = [0.5, 0.5, 0.5, 0.5, 0.5],
            Conf = Mod:welchs_t_test(A, B),
            ?assert(abs(Conf - 0.5) < 0.1)
        end},

        {"clearly better B → high confidence", fun() ->
            A = [0.1, 0.2, 0.1, 0.2, 0.1],
            B = [0.9, 0.8, 0.9, 0.8, 0.9],
            Conf = Mod:welchs_t_test(A, B),
            ?assert(Conf > 0.9)
        end},

        {"clearly worse B → low confidence", fun() ->
            A = [0.9, 0.8, 0.9, 0.8, 0.9],
            B = [0.1, 0.2, 0.1, 0.2, 0.1],
            Conf = Mod:welchs_t_test(A, B),
            ?assert(Conf < 0.3)
        end},

        {"single-element lists → 0.0", fun() ->
            ?assertEqual(0.0, Mod:welchs_t_test([0.5], [0.8]))
        end},

        {"empty list → 0.0", fun() ->
            ?assertEqual(0.0, Mod:welchs_t_test([], [0.8, 0.9]))
        end}
    ].

%% ---------------------------------------------------------------------------
%% learn_llm_cfg — reads from env / persistent_term
%% ---------------------------------------------------------------------------

llm_cfg_test_() ->
    [
        {"set/1 stores values retrievable via accessors", fun() ->
            learn_llm_cfg:set(#{
                chat_url => <<"http://test:9999/v1">>,
                api_key  => <<"testkey">>,
                model    => <<"test-model">>
            }),
            ?assertEqual(<<"http://test:9999/v1">>, learn_llm_cfg:chat_url()),
            ?assertEqual(<<"testkey">>,             learn_llm_cfg:api_key()),
            ?assertEqual(<<"test-model">>,          learn_llm_cfg:model())
        end},

        {"AGENTLEARN_LLM_* win over the agents' VLLM_*", fun() ->
            Vars = ["AGENTLEARN_LLM_BASE_URL", "AGENTLEARN_LLM_API_KEY", "AGENTLEARN_LLM_MODEL",
                    "VLLM_BASE_URL", "VLLM_API_KEY", "LLM_MODEL"],
            persistent_term:erase(learn_llm_cfg),
            try
                os:putenv("VLLM_BASE_URL", "http://127.0.0.1:8500/v1"),
                os:putenv("VLLM_API_KEY", "instance-token"),
                os:putenv("LLM_MODEL", "m1"),
                ?assertEqual(<<"http://127.0.0.1:8500/v1">>, learn_llm_cfg:chat_url()),
                os:putenv("AGENTLEARN_LLM_BASE_URL", "http://vllm-proxy:8002/v1"),
                os:putenv("AGENTLEARN_LLM_API_KEY", "none"),
                os:putenv("AGENTLEARN_LLM_MODEL", "m2"),
                ?assertEqual(<<"http://vllm-proxy:8002/v1">>, learn_llm_cfg:chat_url()),
                ?assertEqual(<<"none">>, learn_llm_cfg:api_key()),
                ?assertEqual(<<"m2">>, learn_llm_cfg:model())
            after
                [os:unsetenv(V) || V <- Vars]
            end
        end},

        {"get_all returns a map with required keys", fun() ->
            Cfg = learn_llm_cfg:get_all(),
            ?assert(is_map(Cfg)),
            ?assert(maps:is_key(chat_url, Cfg)),
            ?assert(maps:is_key(api_key,  Cfg)),
            ?assert(maps:is_key(model,    Cfg))
        end}
    ].


%% ---------------------------------------------------------------------------
%% learn_vllm_judge — parse_result logic (mock the LLM call)
%% ---------------------------------------------------------------------------

vllm_judge_scoring_test_() ->
    [
        {"empty output → failure outcome", fun() ->
            Trace = #trace{
                trace_id     = <<"t1">>,
                task_input   = <<"test">>,
                final_output = <<>>,
                created_at   = 0
            },
            Result = learn_vllm_judge:evaluate(Trace),
            ?assertEqual(failure, Result#outcome.status),
            ?assertEqual(0.0, Result#outcome.score)
        end},

        {"undefined output → failure outcome", fun() ->
            Trace = #trace{
                trace_id     = <<"t2">>,
                task_input   = <<"test">>,
                final_output = undefined,
                created_at   = 0
            },
            Result = learn_vllm_judge:evaluate(Trace),
            ?assertEqual(failure, Result#outcome.status)
        end}
    ].

%% ---------------------------------------------------------------------------
%% Record construction sanity checks
%% ---------------------------------------------------------------------------

records_test_() ->
    [
        {"engine_config has expected defaults", fun() ->
            Cfg = #engine_config{},
            ?assertEqual(learn_kstore_injector, Cfg#engine_config.injector_mod),
            ?assertEqual(learn_vllm_analyzer, Cfg#engine_config.analyzer_mod),
            ?assertEqual(learn_vllm_judge,    Cfg#engine_config.signal_mod),
            ?assertEqual(false, Cfg#engine_config.require_human_approval),
            ?assertEqual(true,  Cfg#engine_config.injection_enabled)
        end},

        {"knowledge_item defaults are sensible", fun() ->
            Item = #knowledge_item{
                item_id      = <<"id">>,
                fix_type     = skill,
                content      = <<"c">>,
                applies_when = <<"w">>,
                created_at   = 0
            },
            ?assertEqual(0,       Item#knowledge_item.times_injected),
            ?assertEqual(0.0,     Item#knowledge_item.effectiveness_rate),
            ?assertEqual(candidate, Item#knowledge_item.status),
            ?assertEqual(normal,  Item#knowledge_item.priority)
        end},

        {"outcome status atoms are valid", fun() ->
            O1 = #outcome{status = success, score = 1.0, signal_source = <<"test">>},
            O2 = #outcome{status = failure, score = 0.0, signal_source = <<"test">>},
            O3 = #outcome{status = partial, score = 0.5, signal_source = <<"test">>},
            ?assertEqual(success, O1#outcome.status),
            ?assertEqual(failure, O2#outcome.status),
            ?assertEqual(partial, O3#outcome.status)
        end}
    ].

%% ---------------------------------------------------------------------------
%% learn_evaluator — pure helper functions
%% ---------------------------------------------------------------------------

evaluator_test_() ->
    [
        {"import_csv returns empty list for empty file", fun() ->
            File = "/tmp/learn_test_empty.csv",
            ok = file:write_file(File, <<"task_input,expected_output\n">>),
            Result = learn_evaluator:import_csv(File),
            ?assertEqual([], Result),
            file:delete(File)
        end},

        {"import_csv parses rows correctly", fun() ->
            File = "/tmp/learn_test_csv.csv",
            ok = file:write_file(File,
                <<"task_input,expected_output\n",
                  "What is 2+2?,4\n",
                  "Capital of France?,Paris\n">>),
            Cases = learn_evaluator:import_csv(File),
            ?assertEqual(2, length(Cases)),
            [C1, C2] = Cases,
            ?assertEqual(<<"What is 2+2?">>, C1#eval_case.task_input),
            ?assertEqual(<<"4">>,            C1#eval_case.expected_output),
            ?assertEqual(<<"Capital of France?">>, C2#eval_case.task_input),
            file:delete(File)
        end}
    ].

%% learn_golden_validator: a rule passes when it gains cases and loses none
golden_validator_decide_test() ->
    B = #{<<"a">> => true, <<"b">> => false, <<"c">> => false},
    ?assertEqual({true, 1, 0}, learn_golden_validator:decide(B, B#{<<"b">> => true})),
    ?assertEqual({false, 0, 0}, learn_golden_validator:decide(B, B)),
    ?assertEqual({false, 1, 1}, learn_golden_validator:decide(B, #{<<"a">> => false, <<"b">> => true, <<"c">> => true})).

%% a rule that has been used shows its effectiveness (once a badarg that
%% dropped all of an instance's rules)
injector_format_used_rule_test() ->
    Item = #knowledge_item{item_id = <<"abcdef12-0000">>, fix_type = checklist, content = <<"Check X.">>,
                           times_injected = 3, effectiveness_rate = 2 / 3},
    Text = learn_kstore_injector:format_block([], [Item]),
    ?assertNotEqual(nomatch, binary:match(Text, <<"(eff: 67%)">>)),
    ?assertNotEqual(nomatch, binary:match(learn_kstore_injector:format_block([], [Item#knowledge_item{effectiveness_rate = 1.0}]),
                                          <<"(eff: 100%)">>)).

%% two runs with a candidate: gained only if it passes in both, lost only if it fails in both
golden_validator_two_runs_test() ->
    B = #{<<"a">> => true, <<"b">> => false, <<"c">> => false},
    ?assertEqual({true, 1, 0}, learn_golden_validator:decide(B, B#{<<"b">> => true}, B#{<<"b">> => true})),
    %% a gain in one run only is a flip, not a result
    ?assertEqual({false, 0, 0}, learn_golden_validator:decide(B, B#{<<"b">> => true}, B)),
    %% a loss in one run only is not counted, a loss in both is
    ?assertEqual({true, 1, 0}, learn_golden_validator:decide(B, #{<<"a">> => false, <<"b">> => true, <<"c">> => false},
                                                            #{<<"a">> => true, <<"b">> => true, <<"c">> => false})),
    ?assertEqual({false, 1, 1}, learn_golden_validator:decide(B, #{<<"a">> => false, <<"b">> => true, <<"c">> => false},
                                                             #{<<"a">> => false, <<"b">> => true, <<"c">> => false})).

golden_validator_similar_test() ->
    R = <<"1. Verify if any scenario in the Scenario Manager had process_failed_checks_24h > 0.0 in the last 24 hours.">>,
    C = <<"1. Verify if any reactor-room process scenario has process_failed_checks_24h > 0.0 in the last 24 hours.">>,
    ?assert(learn_golden_validator:similar(C, R) >= 0.6),
    ?assert(learn_golden_validator:similar(<<"Close the bypass valve before reading the pressure.">>, R) < 0.6),
    ?assertEqual(0.0, learn_golden_validator:similar(<<"a b">>, R)).

%% what the learn cycle may draw rules from
learning_material_test() ->
    O = fun(S, Src) -> #outcome{status = S, score = 0.5, signal_source = Src} end,
    ?assert(learn_engine:learning_material(#trace{environment = #{}, outcome = O(partial, <<"device_metrics">>)})),
    ?assertNot(learn_engine:learning_material(#trace{environment = #{observe_only => true}, outcome = O(partial, <<"device_metrics">>)})),
    ?assertNot(learn_engine:learning_material(#trace{environment = #{}, outcome = O(partial, <<"device_metrics:observation">>)})),
    ?assertNot(learn_engine:learning_material(#trace{environment = #{model_fallback => <<"small">>}, outcome = O(failure, <<"human_feedback">>)})).
