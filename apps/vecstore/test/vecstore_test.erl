%%% vecstore_test.erl — the store: nearest first with cosine distances,
%%% one dimension per store, replacing and deleting (the words too), tags
%%% found however written, words in most texts left out, meaning and words
%%% together, the parallel search the same as the plain one, snapshots kept
%%% across a restart, the two earlier formats read once, an unreadable store
%%% never started empty, and a store that doesn't exist.
-module(vecstore_test).
-include_lib("eunit/include/eunit.hrl").

store_test_() ->
    {foreach, fun setup/0, fun cleanup/1, [
        {"nearest first, with cosine distances", fun nearest/0},
        {"one dimension per store", fun dimension/0},
        {"replacing and deleting change the words too", fun replace_delete/0},
        {"a tag is found however it is written", fun tags/0},
        {"a word in most texts is left out of the ranking", fun common_words/0},
        {"meaning and words together", fun hybrid/0},
        {"the parallel search finds what the plain one does", fun parallel/0},
        {"a snapshot is kept across a restart", fun restart/0},
        {"an .evs store is read once and kept as a snapshot", fun from_evs/0},
        {"a .dets store is read once and kept as a snapshot", fun from_dets/0},
        {"an unreadable store is never started empty", fun unreadable/0},
        {"a store that doesn't exist", fun no_store/0},
        {"stats and all entries", fun stats/0},
        {"a filter ranks only what it admits", fun filtered/0}]}.

setup() ->
    %% a new directory each time: unique_integer restarts with every VM, so an
    %% earlier run's directory (and its snapshots) could be met again
    Dir = filename:join(element(2, file:get_cwd()), "_build/test/vecstore_" ++ integer_to_list(os:system_time(microsecond))
                        ++ "_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    os:putenv("AGENTS_VECTORDB_DIR", Dir),
    application:load(vecstore),
    application:set_env(vecstore, save_delay_ms, 50),
    {ok, _} = application:ensure_all_started(vecstore),
    Dir.

cleanup(Dir) ->
    application:stop(vecstore),
    os:unsetenv("AGENTS_VECTORDB_DIR"),
    file:del_dir_r(Dir).

v(L) -> [float(X) || X <- L].

nearest() ->
    {ok, _} = vecstore:create_store(s1),
    ?assertMatch({error, {already_started, _}}, vecstore:create_store(s1)),
    ok = vecstore:insert(s1, <<"a">>, v([1, 0, 0]), #{<<"text">> => <<"alpha">>}),
    ok = vecstore:insert(s1, <<"b">>, v([1, 1, 0]), #{}),
    ok = vecstore:insert(s1, <<"c">>, v([0, 0, 5]), #{}),
    {ok, [{<<"a">>, #{<<"text">> := <<"alpha">>}, D1}, {<<"b">>, _, D2}]} = vecstore:search(s1, v([2, 0, 0]), 2),
    ?assert(abs(D1) < 1.0e-6),
    ?assert(abs(D2 - (1 - 1 / math:sqrt(2))) < 1.0e-6),
    {ok, [{<<"c">>, _, _}]} = vecstore:search(s1, v([0, 0, 1]), 1).

dimension() ->
    {ok, _} = vecstore:create_store(s2),
    ok = vecstore:insert(s2, <<"a">>, v([1, 0, 0]), #{}),
    ?assertEqual({error, {dimension_mismatch, 3, 2}}, vecstore:insert(s2, <<"b">>, v([1, 0]), #{})),
    ?assertEqual({error, {dimension_mismatch, 3, 2}}, vecstore:search(s2, v([1, 0]), 1)),
    ?assertEqual({error, badarg}, vecstore:insert(s2, <<"c">>, [], #{})).

replace_delete() ->
    {ok, _} = vecstore:create_store(s3),
    ok = vecstore:insert(s3, <<"a">>, v([1, 0]), #{<<"text">> => <<"the red valve">>}),
    {ok, [{<<"a">>, _, _}]} = vecstore:search_text(s3, <<"red">>, 5),
    ok = vecstore:insert(s3, <<"a">>, v([0, 1]), #{<<"text">> => <<"the blue pump">>}),
    ?assertEqual({ok, []}, vecstore:search_text(s3, <<"red">>, 5)),
    {ok, [{<<"a">>, _, _}]} = vecstore:search_text(s3, <<"blue">>, 5),
    {ok, [{<<"a">>, _, D}]} = vecstore:search(s3, v([0, 1]), 1),
    ?assert(abs(D) < 1.0e-6),
    ok = vecstore:delete(s3, <<"a">>),
    ok = vecstore:delete(s3, <<"never-there">>),
    ?assertEqual({ok, []}, vecstore:search_text(s3, <<"blue">>, 5)),
    ?assertEqual({ok, []}, vecstore:search(s3, v([0, 1]), 1)),
    {ok, #{vectors := 0, words := 0}} = vecstore:get_stats(s3).

tags() ->
    ?assertEqual([<<"pt">>, <<"pt101">>, <<"101">>], vecstore_text:terms(<<"PT-101">>)),
    ?assertEqual([<<"pt">>, <<"pt101">>, <<"101">>], vecstore_text:terms(<<"pt_101">>)),
    ?assertEqual([<<"pt101">>], vecstore_text:terms(<<"PT101">>)),
    ?assertEqual([<<"größe"/utf8>>, <<"druck"/utf8>>], vecstore_text:terms(<<"Größe, Druck!"/utf8>>)),
    {ok, _} = vecstore:create_store(s4),
    ok = vecstore:insert(s4, <<"pump">>, v([1, 0]), #{<<"text">> => <<"Pressure transmitter PT-101 on the discharge line">>}),
    ok = vecstore:insert(s4, <<"other">>, v([0, 1]), #{<<"text">> => <<"The flow meter FT-7">>}),
    [?assertMatch({ok, [{<<"pump">>, _, _} | _]}, vecstore:search_text(s4, Q, 2))
     || Q <- [<<"pt_101">>, <<"PT 101">>, <<"pt101">>, <<"PT-101">>]].

common_words() ->
    {ok, _} = vecstore:create_store(s5),
    [ok = vecstore:insert(s5, integer_to_binary(I), v([1, I]), #{<<"text">> => <<"pump log entry ", (integer_to_binary(I))/binary>>})
     || I <- lists:seq(1, 12)],
    ok = vecstore:insert(s5, <<"seal">>, v([1, 0]), #{<<"text">> => <<"pump seal replaced">>}),
    %% "pump" is in all 13 texts: left out; "seal" decides
    {ok, [{<<"seal">>, _, _}]} = vecstore:search_text(s5, <<"pump seal">>, 3),
    ?assertEqual({ok, []}, vecstore:search_text(s5, <<"pump">>, 3)).

hybrid() ->
    {ok, _} = vecstore:create_store(s6),
    ok = vecstore:insert(s6, <<"near">>, v([1, 0, 0]), #{<<"text">> => <<"general notes about the line">>}),
    ok = vecstore:insert(s6, <<"tag">>, v([0, 1, 0]), #{<<"text">> => <<"PT-101 reads 4.2 bar">>}),
    ok = vecstore:insert(s6, <<"far">>, v([0, 0, 1]), #{<<"text">> => <<"unrelated">>}),
    %% by meaning alone the tag's chunk is not the nearest; with its words it ranks first
    {ok, [{<<"near">>, _, _} | _]} = vecstore:search(s6, v([1, 0.2, 0]), 2),
    {ok, [{<<"tag">>, _, D} | _]} = vecstore:search(s6, v([1, 0.2, 0]), 2, #{text => <<"what does pt_101 read">>}),
    ?assert(D > 0.5),
    {ok, Two} = vecstore:search(s6, v([1, 0.2, 0]), 2, #{text => <<"pt_101">>}),
    ?assertEqual(2, length(Two)).

parallel() ->
    {ok, _} = vecstore:create_store(s7),
    rand:seed(exsss, {1, 2, 3}),
    Vs = [{integer_to_binary(I), [rand:normal() || _ <- lists:seq(1, 16)]} || I <- lists:seq(1, 2100)],
    [ok = vecstore:insert(s7, Id, V, #{}) || {Id, V} <- Vs],
    Q = [rand:normal() || _ <- lists:seq(1, 16)],
    {ok, Hits} = vecstore:search(s7, Q, 10),
    Pq = vecstore_file:pack(Q),
    Plain = lists:sublist(lists:reverse(lists:sort([{dot(Pq, vecstore_file:pack(V)), Id} || {Id, V} <- Vs])), 10),
    ?assertEqual([Id || {_, Id} <- Plain], [Id || {Id, _, _} <- Hits]).

dot(A, B) -> lists:sum([X * Y || {X, Y} <- lists:zip(vecstore_file:unpack(A), vecstore_file:unpack(B))]).

restart() ->
    {ok, _} = vecstore:create_store(s8),
    ok = vecstore:insert(s8, <<"a">>, v([3, 4]), #{<<"text">> => <<"kept words">>}),
    ok = vecstore:sync(s8),
    ok = vecstore:stop_store(s8),
    ?assertEqual({error, {no_store, s8}}, vecstore:search(s8, v([3, 4]), 1)),
    {ok, _} = vecstore:create_store(s8),
    {ok, [{<<"a">>, #{<<"text">> := <<"kept words">>}, D}]} = vecstore:search(s8, v([3, 4]), 1),
    ?assert(abs(D) < 1.0e-6),
    {ok, [{<<"a">>, _, _}]} = vecstore:search_text(s8, <<"kept">>, 1),
    %% a change is written by itself, soon
    ok = vecstore:insert(s8, <<"b">>, v([1, 0]), #{}),
    timer:sleep(300),
    {ok, Bin} = file:read_file(vecstore_file:path(s8)),
    {vecstore, 1, 2, Rows} = binary_to_term(Bin),
    ?assertEqual([<<"a">>, <<"b">>], lists:sort([Id || {Id, _, _} <- Rows])).

from_evs() ->
    Dir = vecstore:dir(),
    P = vecstore_file:pack(v([0, 3, 4])),
    ok = file:write_file(filename:join(Dir, "old1.evs"),
                         term_to_binary({evs, 1, 3, [{<<"x">>, P, #{<<"text">> => <<"from the evs file">>}}]})),
    {ok, _} = vecstore:create_store(old1),
    {ok, [{<<"x">>, _, D}]} = vecstore:search(old1, v([0, 3, 4]), 1),
    ?assert(abs(D) < 1.0e-6),
    {ok, [{<<"x">>, _, _}]} = vecstore:search_text(old1, <<"evs">>, 1),
    ?assert(filelib:is_regular(filename:join(Dir, "old1.vst"))),
    ?assert(filelib:is_regular(filename:join(Dir, "old1.evs.migrated"))),
    ?assertNot(filelib:is_regular(filename:join(Dir, "old1.evs"))).

from_dets() ->
    Dir = vecstore:dir(),
    File = filename:join(Dir, "old2.dets"),
    {ok, T} = dets:open_file(old2_fixture, [{file, File}, {type, set}, {keypos, 2}]),
    ok = dets:insert(T, [{vector_record, <<"r1">>, v([1, 0]), #{<<"text">> => <<"dets entry one">>}, 1, false},
                         {vector_record, <<"r2">>, v([0, 2]), #{<<"source">> => <<"s">>}, 2, false}]),
    ok = dets:close(T),
    {ok, _} = vecstore:create_store(old2),
    {ok, [{<<"r2">>, #{<<"source">> := <<"s">>}, D}]} = vecstore:search(old2, v([0, 1]), 1),
    ?assert(abs(D) < 1.0e-6),
    {ok, [{<<"r1">>, _, _}]} = vecstore:search_text(old2, <<"dets">>, 1),
    ?assert(filelib:is_regular(File ++ ".migrated")),
    %% the snapshot is what it is read from next time
    ok = vecstore:stop_store(old2),
    {ok, _} = vecstore:create_store(old2),
    {ok, #{vectors := 2, dimension := 2}} = vecstore:get_stats(old2).

unreadable() ->
    Dir = vecstore:dir(),
    ok = file:write_file(filename:join(Dir, "bad.vst"), <<"not a term">>),
    ?assertMatch({error, _}, vecstore:create_store(bad)),
    {ok, <<"not a term">>} = file:read_file(filename:join(Dir, "bad.vst")),
    ok = file:write_file(filename:join(Dir, "bad2.evs"), <<"garbage">>),
    ?assertMatch({error, _}, vecstore:create_store(bad2)),
    ?assert(filelib:is_regular(filename:join(Dir, "bad2.evs"))),
    ?assertNot(filelib:is_regular(filename:join(Dir, "bad2.vst"))).

no_store() ->
    ?assertEqual({error, {no_store, nobody_here}}, vecstore:search(nobody_here, v([1]), 1)),
    ?assertEqual({error, {no_store, nobody_here}}, vecstore:search_text(nobody_here, <<"x">>, 1)),
    ?assertEqual({error, {no_store, nobody_here}}, vecstore:get_stats(nobody_here)),
    ?assertEqual({error, not_found}, vecstore:stop_store(nobody_here)).

stats() ->
    {ok, _} = vecstore:create_store(s9),
    ok = vecstore:insert(s9, <<"a">>, v([1, 0]), #{<<"text">> => <<"one two">>, <<"source">> => <<"doc">>}),
    {ok, #{vectors := 1, dimension := 2, words := 2, memory_bytes := B}} = vecstore:get_stats(s9),
    ?assert(B > 0),
    ?assertEqual({ok, #{<<"a">> => #{metadata => #{<<"text">> => <<"one two">>, <<"source">> => <<"doc">>}}}},
                 vecstore:get_all_vectors(s9)),
    ?assert(lists:member(s9, vecstore:list_stores())).

%% Opts filter: only the entries it admits are ranked, so the K returned are the K best of
%% those, by meaning, by words and both (eAgent's learned rules per instance, 20 December 2026).
filtered() ->
    {ok, _} = vecstore:create_store(s9),
    [ok = vecstore:insert(s9, <<"a", (integer_to_binary(I))/binary>>, v([1, 0]),
                          #{<<"owner">> => <<"a">>, <<"text">> => <<"pump pressure drift">>})
     || I <- lists:seq(1, 10)],
    ok = vecstore:insert(s9, <<"b1">>, v([0.6, 0.8]), #{<<"owner">> => <<"b">>, <<"text">> => <<"pump seals">>}),
    OnlyB = #{filter => fun(_Id, M) -> maps:get(<<"owner">>, M, undefined) =:= <<"b">> end},
    %% without the filter, a's ten fill every place
    {ok, Top} = vecstore:search(s9, v([1, 0]), 3),
    ?assertEqual([], [Id || {<<"b1">> = Id, _, _} <- Top]),
    {ok, [{<<"b1">>, _, _}]} = vecstore:search(s9, v([1, 0]), 3, OnlyB),
    {ok, [{<<"b1">>, _, _}]} = vecstore:search(s9, v([1, 0]), 3, OnlyB#{text => <<"pump pressure">>}),
    {ok, [{<<"b1">>, _, _}]} = vecstore:search_text(s9, <<"pressure seals">>, 3, OnlyB),
    ?assertEqual({ok, []}, vecstore:search_text(s9, <<"pump">>, 3, #{filter => fun(_, _) -> false end})).

