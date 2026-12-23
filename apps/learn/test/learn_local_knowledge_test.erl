%%% learn_local_knowledge_test.erl — learned rules without mem0
%%%
%%% The local knowledge backend: items persist in AGENTLEARN_DATA_DIR, are
%%% found by keyword when no vector store is in the node, never touch mem0,
%%% and are offered only to the instances they were learned from.
-module(learn_local_knowledge_test).
-include_lib("eunit/include/eunit.hrl").
-include("learn.hrl").

-export([init/2]).   %% stub OpenAI-compatible /v1/embeddings

for_instance_test() ->
    General = item(<<"g">>, <<"general rule">>, []),
    Pump = item(<<"p">>, <<"pump rule">>, [<<"instance:pump-1">>, <<"other-tag">>]),
    ?assert(learn_kstore_injector:for_instance(General, <<"pump-1">>)),
    ?assert(learn_kstore_injector:for_instance(General, undefined)),
    ?assert(learn_kstore_injector:for_instance(Pump, <<"pump-1">>)),
    ?assertNot(learn_kstore_injector:for_instance(Pump, <<"person-ana">>)),
    ?assertNot(learn_kstore_injector:for_instance(Pump, undefined)).

local_store_test_() ->
    {setup, fun setup/0, fun cleanup/1,
     fun(_) -> [
        {"stores without mem0 and survives a restart", fun persists_without_mem0/0},
        {"keyword search ranks by shared words",        fun keyword_ranking/0},
        {"the injector offers only the instance's",     fun injector_filters_by_instance/0},
        {"learned knowledge is tagged with instances",  fun engine_tags_instances/0}
     ] end}.

setup() ->
    Dir = filename:join(element(2, file:get_cwd()),
                        "_build/test/local_kb_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    os:putenv("AGENTLEARN_DATA_DIR", Dir),
    os:putenv("AGENTLEARN_KNOWLEDGE_BACKEND", "local"),
    {ok, Pid} = learn_kstore:start_link(), unlink(Pid),
    Dir.

cleanup(Dir) ->
    catch gen_server:stop(learn_store),
    [os:unsetenv(V) || V <- ["AGENTLEARN_DATA_DIR", "AGENTLEARN_KNOWLEDGE_BACKEND"]],
    file:del_dir_r(Dir).

persists_without_mem0() ->
    ?assertEqual(local, learn_kstore:knowledge_backend()),
    ok = learn_store:store_knowledge(store(), item(<<"k1">>, <<"Close the bypass valve before restarting the pump.">>,
                                                        [<<"instance:pump-1">>])),
    ok = learn_store:store_knowledge(store(), item(<<"k2">>, <<"Ask the person which language they prefer.">>,
                                                        [<<"instance:person-ana">>])),
    ok = learn_store:store_knowledge(store(), item(<<"k3">>, <<"State the units of every pressure value.">>, [])),
    ok = learn_store:deprecate(store(), <<"k3">>, test),
    gen_server:stop(learn_store),
    {ok, Pid} = learn_kstore:start_link(), unlink(Pid),
    ?assertMatch(#knowledge_item{content = <<"Close the bypass", _/binary>>},
                 learn_store:get_item(store(), <<"k1">>)),
    ?assertMatch(#knowledge_item{status = deprecated}, learn_store:get_item(store(), <<"k3">>)),
    ?assertEqual(3, length(learn_store:list_all(store(), undefined))).

keyword_ranking() ->
    ok = learn_store:store_knowledge(store(), item(<<"k4">>, <<"Pump pressure above six bar: check the pump seals.">>,
                                                        [<<"instance:pump-1">>])),
    [First | _] = learn_store:query(store(), <<"Pump pressure is high, why?">>, <<"active">>, 5),
    ?assertEqual(<<"k4">>, First#knowledge_item.item_id),
    ?assertEqual([], learn_store:query(store(), <<"weather forecast">>, <<"active">>, 5)),
    %% deprecated items are never found
    ?assertEqual([], [I || I <- learn_store:query(store(), <<"units of pressure values">>, <<"active">>, 5),
                           I#knowledge_item.item_id =:= <<"k3">>]).

injector_filters_by_instance() ->
    Ids = fun(Env) ->
        R = learn_kstore_injector:inject(<<"pump pressure restart valve language">>, store(), Env),
        lists:sort(R#injection_result.items_injected)
    end,
    ?assertEqual([<<"k1">>, <<"k4">>], Ids(#{profile => <<"pump-1">>})),
    ?assertEqual([<<"k2">>], Ids(#{profile => <<"person-ana">>})),
    ?assertEqual([], Ids(#{})).

engine_tags_instances() ->
    Trace = fun(Id, Env) -> #trace{trace_id = Id, task_input = <<"x">>, environment = Env,
                                   created_at = erlang:system_time(millisecond)} end,
    learn_store:store_trace(store(), Trace(<<"t1">>, #{profile => <<"pump-1">>})),
    learn_store:store_trace(store(), Trace(<<"t2">>, #{profile => <<"pump-2">>})),
    learn_store:store_trace(store(), Trace(<<"t3">>, #{})),
    _ = learn_store:get_trace(store(), <<"t3">>),            %% the casts are in
    ?assertEqual([<<"instance:pump-1">>, <<"instance:pump-2">>],
                 learn_engine:instance_tags(store(), [<<"t1">>, <<"t2">>, <<"t3">>, <<"missing">>])),
    ?assertEqual([], learn_engine:instance_tags(store(), [<<"t3">>])).

%% -- with the node's vector store (agents app) -----------------------------------

vector_index_test_() ->
    case code:which(vector_knowledge_store) of
        non_existing -> {"skipped: needs the agents app", []};
        _ -> {setup, fun vector_setup/0, fun vector_cleanup/1,
              fun(_) -> [{"items are found through the vector index", fun found_by_vector/0}] end}
    end.

vector_setup() ->
    Dir = setup(),
    {ok, _} = application:ensure_all_started(cowboy),
    {ok, _} = application:ensure_all_started(inets),
    {ok, _} = cowboy:start_clear(?MODULE, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
                                 #{env => #{dispatch => cowboy_router:compile([{'_', [{"/v1/embeddings", ?MODULE, []}]}])}}),
    os:putenv("AGENTS_VECTORDB_DIR", filename:join(Dir, "vectordb")),
    ok = filelib:ensure_dir(filename:join([Dir, "vectordb", "x"])),
    os:putenv("EMBEDDINGS_BASE_URL", "http://127.0.0.1:" ++ integer_to_list(ranch:get_port(?MODULE)) ++ "/v1"),
    os:putenv("EMBEDDINGS_MODEL", "stub"),
    application:load(vecstore),
    {ok, _} = application:ensure_all_started(vecstore),
    {ok, Vks} = vector_knowledge_store:start_link(), unlink(Vks),
    Dir.

vector_cleanup(Dir) ->
    catch gen_server:stop(vector_knowledge_store),
    application:stop(vecstore),
    cowboy:stop_listener(?MODULE),
    [os:unsetenv(V) || V <- ["AGENTS_VECTORDB_DIR", "EMBEDDINGS_BASE_URL", "EMBEDDINGS_MODEL"]],
    cleanup(Dir).

found_by_vector() ->
    ?assert(learn_kb_index:available()),
    ok = learn_store:store_knowledge(store(), item(<<"v1">>, <<"Valve chatter means the seat is worn.">>, [])),
    ok = learn_store:store_knowledge(store(), item(<<"v2">>, <<"Firmware updates need a reset first.">>, [])),
    {ok, [Top | _]} = learn_kb_index:search(<<"the valve makes noise">>, 2),
    ?assertEqual(<<"v1">>, Top),
    [First | _] = learn_store:query(store(), <<"the valve makes noise">>, <<"active">>, 2),
    ?assertEqual(<<"v1">>, First#knowledge_item.item_id).

%% Stub embeddings: one dimension per keyword, plus a constant.
init(Req0, State) ->
    {ok, Body, Req1} = cowboy_req:read_body(Req0),
    #{<<"input">> := Inputs} = jsx:decode(Body, [return_maps]),
    Keys = [<<"valve">>, <<"firmware">>, <<"reset">>, <<"seat">>, <<"noise">>],
    Vec = fun(T) -> L = string:lowercase(T), [0.01 + length(binary:matches(L, K)) || K <- Keys] end,
    Data = [#{<<"object">> => <<"embedding">>, <<"index">> => I, <<"embedding">> => Vec(T)}
            || {I, T} <- lists:zip(lists:seq(0, length(Inputs) - 1), Inputs)],
    {ok, cowboy_req:reply(200, #{<<"content-type">> => <<"application/json">>},
                          jsx:encode(#{<<"object">> => <<"list">>, <<"data">> => Data}), Req1), State}.

store() -> whereis(learn_store).

item(Id, Content, Tags) ->
    #knowledge_item{item_id = Id, fix_type = checklist, content = Content, applies_when = <<"always">>,
                    tags = Tags, status = active, created_at = erlang:system_time(millisecond)}.
