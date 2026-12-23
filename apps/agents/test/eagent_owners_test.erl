%%% eagent_owners_test.erl — component owners working together: who is
%%% related, asking (only related owners, no cycles, limited depth), the
%%% tool's caller, prompts naming related owners, the dashboard map.
%%% eagent_chat is mocked: the asked owner answers, or asks on itself.
-module(eagent_owners_test).
-include_lib("eunit/include/eunit.hrl").

related_test() ->
    Ps = #{<<"pump">> => #{<<"id">> => <<"pump">>, <<"depends_on">> => [<<"valve">>, <<"gone">>, <<"pump">>],
                           <<"consults">> => [<<"ops">>]},
           <<"valve">> => #{<<"id">> => <<"valve">>},
           <<"ops">> => #{<<"id">> => <<"ops">>},
           <<"plc">> => #{<<"id">> => <<"plc">>, <<"depends_on">> => [<<"pump">>]}},
    ?assertEqual(#{depends_on => [<<"valve">>], consults => [<<"ops">>], dependents => [<<"plc">>]},
                 eagent_owners:related(maps:get(<<"pump">>, Ps), Ps)),
    ?assertEqual([<<"ops">>, <<"plc">>, <<"valve">>], eagent_owners:related_ids(maps:get(<<"pump">>, Ps), Ps)),
    ?assertEqual(#{depends_on => [], consults => [], dependents => [<<"pump">>]},
                 eagent_owners:related(maps:get(<<"valve">>, Ps), Ps)).

validation() ->
    Base = #{<<"id">> => <<"pump">>, <<"name">> => <<"Pump">>},
    ?assertMatch({ok, #{<<"depends_on">> := [<<"valve">>]}},
                 device_profiles:validate(Base#{<<"depends_on">> => [<<"valve">>]})),
    ?assertMatch({error, {invalid, <<"depends_on">>, _}}, device_profiles:validate(Base#{<<"depends_on">> => [<<"pump">>]})),
    ?assertMatch({error, {invalid, <<"depends_on">>, _}}, device_profiles:validate(Base#{<<"depends_on">> => <<"valve">>})),
    ?assertMatch({error, {invalid, <<"consults">>, _}}, device_profiles:validate(Base#{<<"consults">> => [<<"../x">>]})).

prompt_names_related_owners() ->
    {ok, Pump} = device_profiles:validate(#{<<"id">> => <<"pump">>, <<"name">> => <<"Pump P1">>,
                                            <<"kind">> => <<"component">>, <<"depends_on">> => [<<"valve">>]}),
    {ok, Valve} = device_profiles:validate(#{<<"id">> => <<"valve">>, <<"name">> => <<"Valve V7">>,
                                             <<"kind">> => <<"component">>, <<"description">> => <<"Inlet valve">>}),
    Ps = #{<<"pump">> => Pump, <<"valve">> => Valve},
    P1 = device_profiles:build_prompt(Pump, Ps),
    ?assertNotEqual(nomatch, binary:match(P1, <<"This one depends on:\n- valve: Valve V7 (component), Inlet valve">>)),
    ?assertNotEqual(nomatch, binary:match(P1, <<"ask_owner">>)),
    P2 = device_profiles:build_prompt(Valve, Ps),
    ?assertNotEqual(nomatch, binary:match(P2, <<"They depend on this one:\n- pump: Pump P1">>)),
    ?assertEqual(nomatch, binary:match(device_profiles:build_prompt(Pump), <<"ask_owner">>)).

asking_test_() ->
    {setup, fun setup/0, fun cleanup/1,
     fun(_) -> [fun validation/0, fun prompt_names_related_owners/0, fun asks_a_related_owner/0, fun only_related_owners/0, fun no_cycles/0,
                fun limited_depth/0, fun tool_knows_its_caller/0, fun unverified_answer/0, fun independent_requests/0,
                fun map_and_health/0] end}.

setup() ->
    Dir = filename:join(element(2, file:get_cwd()),
                        "_build/test/owners_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    [os:putenv(V, filename:join(Dir, Sub)) || {V, Sub} <- [{"AGENTS_PROFILES_DIR", "profiles"},
                                                          {"AGENTS_PROCEDURES_DIR", "procedures"},
                                                          {"AGENTS_STATS_DIR", "stats"}]],
    Pids = [start(M) || M <- [agent_tools, device_profiles, eagent_owners]],
    Put = fun(Id, Extra) -> {ok, _} = device_profiles:put_profile(Extra#{<<"id">> => Id, <<"name">> => <<"Unit ", Id/binary>>,
                                                                          <<"kind">> => <<"component">>}) end,
    Put(<<"pump">>, #{<<"depends_on">> => [<<"valve">>]}),
    Put(<<"valve">>, #{<<"depends_on">> => [<<"supply">>]}),
    Put(<<"supply">>, #{<<"depends_on">> => [<<"grid">>]}),
    Put(<<"grid">>, #{}),
    Put(<<"hr">>, #{<<"kind">> => <<"person">>}),
    meck:new(eagent_chat, [passthrough]),
    %% the asked owner: "ask <id>" makes it ask that owner in turn
    meck:expect(eagent_chat, chat,
        fun(To, Q, #{requester := <<"owner:", _/binary>>}) ->
                Text = lists:last(binary:split(Q, <<"\n\n">>, [global])),
                case Text of
                    <<"ask ", Next/binary>> ->
                        R = eagent_owners:ask(To, Next, <<"and you?">>),
                        {ok, #{reply => iolist_to_binary(io_lib:format("~p", [R])), path => deep}};
                    _ ->
                        {ok, #{reply => <<To/binary, " is fine">>, path => fast}}
                end
        end),
    {Dir, Pids}.

cleanup({Dir, Pids}) ->
    meck:unload(eagent_chat),
    [catch gen_server:stop(P) || P <- lists:reverse(Pids)],
    [os:unsetenv(V) || V <- ["AGENTS_PROFILES_DIR", "AGENTS_PROCEDURES_DIR", "AGENTS_STATS_DIR"]],
    file:del_dir_r(Dir).

asks_a_related_owner() ->
    ?assertMatch({ok, #{owner := <<"valve">>, answer := <<"valve is fine">>, path := fast,
                        health := #{state := unknown}}},
                 eagent_owners:ask(<<"pump">>, <<"valve">>, <<"is your flow normal?">>)),
    %% the other way round too: valve may ask the pump that depends on it
    ?assertMatch({ok, #{answer := <<"pump is fine">>}}, eagent_owners:ask(<<"valve">>, <<"pump">>, <<"load?">>)),
    [{_, {eagent_chat, chat, [To, Q, #{requester := Req}]}, _} | _] = lists:reverse(meck:history(eagent_chat)),
    ?assertEqual({<<"pump">>, <<"owner:valve">>}, {To, Req}),
    ?assertNotEqual(nomatch, binary:match(Q, <<"from the owner of valve">>)).

only_related_owners() ->
    ?assertEqual({error, {not_related, <<"hr">>}}, eagent_owners:ask(<<"pump">>, <<"hr">>, <<"salaries?">>)),
    ?assertEqual({error, {not_related, <<"supply">>}}, eagent_owners:ask(<<"pump">>, <<"supply">>, <<"x">>)),
    ?assertEqual({error, {unknown_owner, <<"nope">>}}, eagent_owners:ask(<<"pump">>, <<"nope">>, <<"x">>)),
    ?assertMatch({error, {bad_question, _}}, eagent_owners:ask(<<"pump">>, <<"valve">>, <<>>)).

no_cycles() ->
    %% pump asks valve, valve asks pump back while pump is waiting
    {ok, #{answer := A}} = eagent_owners:ask(<<"pump">>, <<"valve">>, <<"ask pump">>),
    ?assertEqual(<<"{error,{cycle,<<\"pump\">>}}">>, A).

limited_depth() ->
    %% pump -> valve -> supply is fine; supply -> grid would be the third hop
    {ok, #{answer := A}} = eagent_owners:ask(<<"pump">>, <<"valve">>, <<"ask supply">>),
    ?assertNotEqual(nomatch, binary:match(A, <<"supply is fine">>)),
    meck:expect(eagent_chat, chat,
        fun(<<"valve">>, _, _) -> {ok, #{reply => term(eagent_owners:ask(<<"valve">>, <<"supply">>, <<"q">>)), path => deep}};
           (<<"supply">>, _, _) -> {ok, #{reply => term(eagent_owners:ask(<<"supply">>, <<"grid">>, <<"q">>)), path => deep}};
           (To, _, _) -> {ok, #{reply => <<To/binary, " is fine">>, path => fast}}
        end),
    {ok, #{answer := Deep}} = eagent_owners:ask(<<"pump">>, <<"valve">>, <<"q">>),
    ?assertNotEqual(nomatch, binary:match(Deep, <<"too_deep">>)),
    ok.

tool_knows_its_caller() ->
    put(eagent_agent_id, <<"profile-pump">>),
    try
        ?assertMatch({ok, #{<<"owner">> := <<"valve">>, <<"owner_health">> := unknown}},
                     eagent_owners:tool(#{<<"owner">> => <<"valve">>, <<"question">> => <<"flow?">>})),
        ?assertMatch({error, <<"could not ask hr", _/binary>>},
                     eagent_owners:tool(#{<<"owner">> => <<"hr">>, <<"question">> => <<"x">>}))
    after
        erase(eagent_agent_id)
    end,
    ?assertMatch({error, _}, eagent_owners:tool(#{<<"owner">> => <<"valve">>, <<"question">> => <<"x">>})).

%% An owner that states its values without reading them: the asker is told.
unverified_answer() ->
    meck:expect(eagent_chat, chat,
        fun(_, _, _) -> {ok, #{reply => <<"pressure is 9 bar">>, path => deep,
                               quality => #{unfounded_value => true}}} end),
    put(eagent_agent_id, <<"profile-pump">>),
    try
        {ok, #{<<"unverified">> := U}} = eagent_owners:tool(#{<<"owner">> => <<"valve">>, <<"question">> => <<"p?">>}),
        ?assertNotEqual(nomatch, binary:match(U, <<"without reading">>))
    after
        erase(eagent_agent_id)
    end.

%% Other requests' open questions do not count against this one: while
%% valve's monitor waits on pump, the planner-like pump may still ask valve.
independent_requests() ->
    meck:expect(eagent_chat, chat,
        fun(<<"valve">>, _, _) ->
                %% valve, asked by pump, asks supply: two hops, allowed
                {ok, #{reply => term(eagent_owners:ask(<<"valve">>, <<"supply">>, <<"q">>)), path => deep}};
           (To, _, _) -> {ok, #{reply => <<To/binary, " is fine">>, path => fast}}
        end),
    Self = self(),
    %% an unrelated chain open at the same time: supply asked by valve (another request)
    Blocker = spawn(fun() ->
        put(eagent_ask_chain, [<<"grid">>]),
        Self ! {blocked, eagent_owners:ask(<<"supply">>, <<"valve">>, <<"hold">>)}
    end),
    {ok, #{answer := A}} = eagent_owners:ask(<<"pump">>, <<"valve">>, <<"q">>),
    ?assertNotEqual(nomatch, binary:match(A, <<"supply is fine">>)),
    receive {blocked, _} -> ok after 5000 -> exit(Blocker, kill) end.

map_and_health() ->
    #{nodes := Nodes, edges := Edges} = eagent_owners:map(),
    ?assertEqual(5, length(Nodes)),
    ?assertEqual(lists:sort([{<<"pump">>, <<"valve">>}, {<<"valve">>, <<"supply">>}, {<<"supply">>, <<"grid">>}]),
                 lists:sort([{F, T} || #{from := F, to := T, kind := depends_on} <- Edges])),
    ?assertMatch(#{state := unknown, abnormal := []}, eagent_owners:health(<<"pump">>)).

%% -- helpers -------------------------------------------------------------------

term(T) -> iolist_to_binary(io_lib:format("~p", [T])).

start(M) ->
    case whereis(M) of undefined -> ok; Old -> catch gen_server:stop(Old) end,
    {ok, Pid} = case M of
        agent_tools -> agent_tools:start_link(#{});
        _ -> M:start_link()
    end,
    unlink(Pid),
    Pid.
