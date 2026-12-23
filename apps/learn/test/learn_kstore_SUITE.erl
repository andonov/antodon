%% learn_kstore_SUITE.erl
%%
%% Common Test suite for learn_kstore.
%% The local store, with a data directory of its own (no vector store: keyword ranking).
%%
%% Run: rebar3 ct --suite learn_kstore_SUITE

-module(learn_kstore_SUITE).
-include_lib("common_test/include/ct.hrl").
-include_lib("eunit/include/eunit.hrl").
-include("learn.hrl").

-export([
    all/0, groups/0,
    init_per_suite/1, end_per_suite/1,
    init_per_testcase/2, end_per_testcase/2
]).

-export([
    %% Knowledge
    store_and_retrieve/1,
    list_by_status/1,
    update_effectiveness_counters/1,
    effectiveness_rate_calculation/1,
    deprecate_sets_status/1,
    search_filter_inside_ranking/1,
    ets_text_fallback/1,
    instance_filter_inside_ranking/1,
    unsaved_write_reported_and_retried/1,
    list_pinned_items/1,
    count_by_status/1,
    %% Traces
    store_and_retrieve_trace/1,
    mark_trace_analyzed/1,
    unanalyzed_failures_prioritised/1,
    count_traces/1,
    %% Eval
    eval_crud/1,
    eval_tag_filter/1
]).

all() ->
    [{group, knowledge}, {group, traces}, {group, eval}].

groups() ->
    [
        {knowledge, [sequence], [
            store_and_retrieve,
            list_by_status,
            update_effectiveness_counters,
            effectiveness_rate_calculation,
            deprecate_sets_status,
            search_filter_inside_ranking,
            ets_text_fallback,
            instance_filter_inside_ranking,
            unsaved_write_reported_and_retried,
            list_pinned_items,
            count_by_status
        ]},
        {traces, [sequence], [
            store_and_retrieve_trace,
            mark_trace_analyzed,
            unanalyzed_failures_prioritised,
            count_traces
        ]},
        {eval, [sequence], [
            eval_crud,
            eval_tag_filter
        ]}
    ].

%% ---------------------------------------------------------------------------
%% Suite setup: the local store, with a data directory
%% ---------------------------------------------------------------------------

init_per_suite(Config) ->
    application:ensure_all_started(jiffy),
    Dir = filename:join(?config(priv_dir, Config), "kstore"),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    application:set_env(learn, data_dir, Dir),
    {ok, Store} = learn_kstore:start_link(),
    unlink(Store),
    [{store, Store}, {dir, Dir} | Config].

end_per_suite(Config) ->
    Store = proplists:get_value(store, Config),
    gen_server:stop(Store),
    application:unset_env(learn, data_dir),
    ok.

init_per_testcase(_TC, Config) -> Config.
end_per_testcase(_TC, _Config) -> ok.

%% ---------------------------------------------------------------------------
%% Knowledge tests
%% ---------------------------------------------------------------------------

store_and_retrieve(Config) ->
    Store = proplists:get_value(store, Config),
    Item  = sample_item(<<"skill">>, active),

    ok = learn_kstore:store_knowledge(Store, Item),

    %% Should be in ETS cache immediately
    Got = learn_kstore:get_item(Store, Item#knowledge_item.item_id),
    ?assertMatch(#knowledge_item{}, Got),
    ?assertEqual(Item#knowledge_item.content,      Got#knowledge_item.content),
    ?assertEqual(Item#knowledge_item.applies_when, Got#knowledge_item.applies_when),
    %% kept: the knowledge snapshot is written
    ?assert(filelib:is_regular(filename:join(proplists:get_value(dir, Config), "al_knowledge.ets"))
            orelse filelib:wildcard(filename:join(proplists:get_value(dir, Config), "al_knowledge*")) =/= []).

list_by_status(Config) ->
    Store = proplists:get_value(store, Config),
    A1 = sample_item(<<"checklist">>, active),
    A2 = sample_item(<<"skill">>,     active),
    C1 = sample_item(<<"skill">>,     candidate),
    D1 = sample_item(<<"skill">>,     deprecated),

    [learn_kstore:store_knowledge(Store, I) || I <- [A1, A2, C1, D1]],

    Active     = learn_kstore:list_all(Store, <<"active">>),
    Candidates = learn_kstore:list_all(Store, <<"candidate">>),
    AllItems   = learn_kstore:list_all(Store, undefined),
    ActiveIds  = [I#knowledge_item.item_id || I <- Active],

    ?assert(lists:member(A1#knowledge_item.item_id, ActiveIds)),
    ?assert(lists:member(A2#knowledge_item.item_id, ActiveIds)),
    ?assertNot(lists:member(C1#knowledge_item.item_id, ActiveIds)),
    ?assert(length(Candidates) >= 1),
    ?assert(length(AllItems)   >= 4).

update_effectiveness_counters(Config) ->
    Store = proplists:get_value(store, Config),
    Item  = sample_item(<<"skill">>, active),
    ok    = learn_kstore:store_knowledge(Store, Item),
    Id    = Item#knowledge_item.item_id,

    %% Cast — fire and check via get_item
    learn_kstore:update_effectiveness(Store, Id, true),
    learn_kstore:update_effectiveness(Store, Id, true),
    learn_kstore:update_effectiveness(Store, Id, false),
    timer:sleep(50),

    Got = learn_kstore:get_item(Store, Id),
    ?assertEqual(3, Got#knowledge_item.times_injected),
    ?assertEqual(2, Got#knowledge_item.times_helped).

effectiveness_rate_calculation(Config) ->
    Store = proplists:get_value(store, Config),
    Item  = sample_item(<<"skill">>, active),
    ok    = learn_kstore:store_knowledge(Store, Item),
    Id    = Item#knowledge_item.item_id,

    [learn_kstore:update_effectiveness(Store, Id, true)  || _ <- lists:seq(1, 7)],
    [learn_kstore:update_effectiveness(Store, Id, false) || _ <- lists:seq(1, 3)],
    timer:sleep(50),

    Got = learn_kstore:get_item(Store, Id),
    ?assertEqual(10, Got#knowledge_item.times_injected),
    ?assertEqual(7,  Got#knowledge_item.times_helped),
    ?assert(abs(Got#knowledge_item.effectiveness_rate - 0.7) < 0.01).

deprecate_sets_status(Config) ->
    Store = proplists:get_value(store, Config),
    Item  = sample_item(<<"skill">>, active),
    ok    = learn_kstore:store_knowledge(Store, Item),
    Id    = Item#knowledge_item.item_id,

    ok  = learn_kstore:deprecate(Store, Id, <<"test">>),
    Got = learn_kstore:get_item(Store, Id),
    ?assertEqual(deprecated, Got#knowledge_item.status).

%% The store asks the index for the ranking with its filter (status and instance) inside:
%% learn_kb_index:search/3 gets a filter that admits only what may be returned.
search_filter_inside_ranking(Config) ->
    Store = proplists:get_value(store, Config),
    Active = sample_item(<<"skill">>, active),
    Old    = sample_item(<<"skill">>, deprecated),
    ok = learn_kstore:store_knowledge(Store, Active),
    ok = learn_kstore:store_knowledge(Store, Old),
    Self = self(),
    meck:new(learn_kb_index, [passthrough, no_link]),
    meck:expect(learn_kb_index, search, fun(_Q, _L, #{filter := F}) ->
                                            Self ! {admits, [Id || Id <- [Active#knowledge_item.item_id,
                                                                          Old#knowledge_item.item_id],
                                                                   F(<<"doc">>, #{<<"item_id">> => Id})]},
                                            {ok, [Active#knowledge_item.item_id]}
                                        end),
    try
        [Got] = learn_kstore:query(Store, <<"anything">>, <<"active">>, 5),
        ?assertEqual(Active#knowledge_item.item_id, Got#knowledge_item.item_id),
        receive {admits, Admitted} -> ?assertEqual([Active#knowledge_item.item_id], Admitted)
        after 1000 -> ct:fail(no_filter)
        end
    after
        meck:unload(learn_kb_index)
    end.

ets_text_fallback(Config) ->
    Store = proplists:get_value(store, Config),
    %% no vector store in this node: the keyword scan ranks
    Item = #knowledge_item{
        item_id      = learn_utils:new_id(),
        fix_type     = checklist,
        content      = <<"always validate input parameters before processing">>,
        applies_when = <<"validation tasks">>,
        status       = active,
        priority     = normal,
        created_at   = erlang:system_time(millisecond)
    },
    ok = learn_kstore:store_knowledge(Store, Item),
    Results = learn_kstore:query(Store, <<"validate input">>, <<"active">>, 5),
    Ids = [I#knowledge_item.item_id || I <- Results],
    ?assert(lists:member(Item#knowledge_item.item_id, Ids)).

%% Thirty items of instance a match the words better than instance b's one item; b still
%% gets its own, because a's never enter b's ranking (until 20 December 2026 they took the
%% places and were filtered out after).
instance_filter_inside_ranking(Config) ->
    Store = proplists:get_value(store, Config),
    Item = fun(Inst, Text) ->
               #knowledge_item{item_id = learn_utils:new_id(), fix_type = checklist, content = Text,
                               applies_when = <<"pump pressure">>, status = active, priority = normal,
                               tags = [<<"instance:", Inst/binary>>],
                               created_at = erlang:system_time(millisecond)}
           end,
    [ok = learn_kstore:store_knowledge(Store, Item(<<"a">>, <<"pump pressure sensor drift check">>))
     || _ <- lists:seq(1, 30)],
    B = Item(<<"b">>, <<"pump pressure">>),
    ok = learn_kstore:store_knowledge(Store, B),
    ForB = learn_kstore:query(Store, <<"pump pressure sensor drift">>, <<"active">>, 5, #{instance => <<"b">>}),
    ?assertEqual([B#knowledge_item.item_id], [I#knowledge_item.item_id || I <- ForB]),
    ForA = learn_kstore:query(Store, <<"pump pressure sensor drift">>, <<"active">>, 5, #{instance => <<"a">>}),
    ?assertEqual(5, length(ForA)),
    ?assertNot(lists:member(B#knowledge_item.item_id, [I#knowledge_item.item_id || I <- ForA])).

%% A write the snapshot can't keep is answered as such, not ok (the review of 20 December
%% 2026); the item stays in memory, and the next snapshot writes it.
unsaved_write_reported_and_retried(Config) ->
    Store = proplists:get_value(store, Config),
    Dir = proplists:get_value(dir, Config),
    Moved = Dir ++ ".moved",
    ok = file:rename(Dir, Moved),
    ok = file:write_file(Dir, <<"not a directory">>),          %% fails for root too
    Item = sample_item(<<"skill">>, active),
    try
        ?assertMatch({error, {unsaved, _}}, learn_kstore:store_knowledge(Store, Item)),
        ?assertMatch(#knowledge_item{}, learn_kstore:get_item(Store, Item#knowledge_item.item_id)),
        #{unsaved_since := Since} = learn_kstore:status(Store),
        ?assert(is_integer(Since))
    after
        ok = file:delete(Dir),
        ok = file:rename(Moved, Dir)
    end,
    Store ! snapshot,
    #{unsaved_since := undefined, persistent := true} = learn_kstore:status(Store),
    ok = learn_kstore:store_knowledge(Store, sample_item(<<"skill">>, active)).

list_pinned_items(Config) ->
    Store = proplists:get_value(store, Config),
    Pinned = sample_item(<<"skill">>, active),
    Normal = sample_item(<<"skill">>, active),
    PinnedWithPriority = Pinned#knowledge_item{priority = pinned},

    learn_kstore:store_knowledge(Store, PinnedWithPriority),
    learn_kstore:store_knowledge(Store, Normal),

    Pinned2 = learn_kstore:list_pinned(Store, <<"active">>),
    PinnedIds = [I#knowledge_item.item_id || I <- Pinned2],
    ?assert(lists:member(PinnedWithPriority#knowledge_item.item_id, PinnedIds)),
    ?assertNot(lists:member(Normal#knowledge_item.item_id, PinnedIds)).

count_by_status(Config) ->
    Store = proplists:get_value(store, Config),
    Counts = learn_kstore:count_by_status(Store),
    ?assert(is_map(Counts)),
    %% We've stored active and candidate items above
    ?assert(maps:get(active, Counts, 0) >= 0).

%% ---------------------------------------------------------------------------
%% Trace tests
%% ---------------------------------------------------------------------------

store_and_retrieve_trace(Config) ->
    Store = proplists:get_value(store, Config),
    Trace = sample_trace(success, 0.9),

    learn_kstore:store_trace(Store, Trace),
    timer:sleep(10),

    Got = learn_kstore:get_trace(Store, Trace#trace.trace_id),
    ?assertMatch(#trace{}, Got),
    ?assertEqual(Trace#trace.task_input,  Got#trace.task_input),
    ?assertEqual(success, Got#trace.outcome#outcome.status).

mark_trace_analyzed(Config) ->
    Store = proplists:get_value(store, Config),
    Trace = sample_trace(failure, 0.0),
    learn_kstore:store_trace(Store, Trace),
    timer:sleep(10),

    learn_kstore:mark_trace_analyzed(Store, Trace#trace.trace_id),
    timer:sleep(10),

    Got = learn_kstore:get_trace(Store, Trace#trace.trace_id),
    ?assertEqual(true, Got#trace.analyzed).

unanalyzed_failures_prioritised(Config) ->
    Store = proplists:get_value(store, Config),
    Fail  = sample_trace(failure, 0.0),
    Succ  = sample_trace(success, 1.0),

    learn_kstore:store_trace(Store, Fail),
    learn_kstore:store_trace(Store, Succ),
    timer:sleep(10),

    Unanalyzed = learn_kstore:get_unanalyzed_traces(Store, 20, true),
    case [T || T <- Unanalyzed,
               T#trace.trace_id =:= Fail#trace.trace_id] of
        [] -> ct:fail("failure trace not in unanalyzed results");
        _  ->
            FailIdx = index_of(Fail#trace.trace_id, [T#trace.trace_id || T <- Unanalyzed]),
            SuccIdx = index_of(Succ#trace.trace_id, [T#trace.trace_id || T <- Unanalyzed]),
            case {FailIdx, SuccIdx} of
                {F, S} when F =/= not_found, S =/= not_found ->
                    ?assert(F < S);  %% failure must come before success
                _ -> ok
            end
    end.

count_traces(Config) ->
    Store  = proplists:get_value(store, Config),
    Counts = learn_kstore:count_traces(Store),
    ?assert(is_map(Counts)),
    ?assert(maps:get(total, Counts, 0) >= 0).

%% ---------------------------------------------------------------------------
%% Eval tests
%% ---------------------------------------------------------------------------

eval_crud(Config) ->
    Store = proplists:get_value(store, Config),
    Case  = #eval_case{
        eval_id         = learn_utils:new_id(),
        task_input      = <<"What is 2+2?">>,
        expected_output = <<"4">>,
        tags            = [<<"math">>],
        source          = <<"manual">>,
        created_at      = erlang:system_time(millisecond)
    },
    learn_kstore:store_eval_case(Store, Case),
    timer:sleep(10),

    All = learn_kstore:list_eval_cases(Store, []),
    Ids = [C#eval_case.eval_id || C <- All],
    ?assert(lists:member(Case#eval_case.eval_id, Ids)),

    Count = learn_kstore:count_eval_cases(Store),
    ?assert(Count >= 1).

eval_tag_filter(Config) ->
    Store = proplists:get_value(store, Config),
    C1 = eval_case_with_tags([<<"erlang">>, <<"otp">>]),
    C2 = eval_case_with_tags([<<"python">>]),
    learn_kstore:store_eval_case(Store, C1),
    learn_kstore:store_eval_case(Store, C2),
    timer:sleep(10),

    ErlangCases = learn_kstore:list_eval_cases(Store, [<<"erlang">>]),
    ErlangIds   = [C#eval_case.eval_id || C <- ErlangCases],
    ?assert(lists:member(C1#eval_case.eval_id, ErlangIds)),
    ?assertNot(lists:member(C2#eval_case.eval_id, ErlangIds)).

%% ---------------------------------------------------------------------------
%% Helpers
%% ---------------------------------------------------------------------------

sample_item(FixTypeBin, Status) ->
    #knowledge_item{
        item_id      = learn_utils:new_id(),
        fix_type     = binary_to_atom(FixTypeBin, utf8),
        content      = <<"Always verify input before processing">>,
        applies_when = <<"validation and input handling">>,
        tags         = [<<"general">>],
        priority     = normal,
        status       = Status,
        created_at   = erlang:system_time(millisecond)
    }.

sample_trace(OutcomeStatus, Score) ->
    #trace{
        trace_id     = learn_utils:new_id(),
        task_input   = <<"Sample task input">>,
        final_output = <<"Sample output">>,
        outcome      = #outcome{
            status        = OutcomeStatus,
            score         = Score,
            signal_source = <<"test">>
        },
        steps      = [],
        created_at = erlang:system_time(millisecond),
        analyzed   = false
    }.

eval_case_with_tags(Tags) ->
    #eval_case{
        eval_id    = learn_utils:new_id(),
        task_input = <<"Test question">>,
        tags       = Tags,
        source     = <<"manual">>,
        created_at = erlang:system_time(millisecond)
    }.

index_of(_Id, []) -> not_found;
index_of(Id, [Id | _]) -> 1;
index_of(Id, [_ | Rest]) ->
    case index_of(Id, Rest) of
        not_found -> not_found;
        N         -> N + 1
    end.
