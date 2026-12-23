-module(eagent_ext_tests).
-include_lib("eunit/include/eunit.hrl").

%% eAgent's extension points (eagent_ext): the core names no domain; a release has the
%% domains it includes, and a domain registers itself.

-define(KEY, {eagent_ext, registry}).

ext_test_() ->
    {foreach, fun() -> application:get_env(agents, extensions) end,
     fun(Old) ->
             case Old of {ok, V} -> application:set_env(agents, extensions, V);
                 undefined -> application:unset_env(agents, extensions) end,
             persistent_term:erase(?KEY)
     end,
     [fun no_domain_in_a_core_release/0, fun the_default_has_the_three/0,
      fun a_domain_registers_itself/0, fun one_not_in_the_release_is_skipped/0]}.

%% No extension: no market or commerce tool, route, public path, approval kind,
%% profile section or process; every event is worth a notification.
no_domain_in_a_core_release() ->
    application:set_env(agents, extensions, []),
    ok = eagent_ext:load(),
    ?assertEqual([], eagent_ext:modules()),
    ?assert(eagent_ext:notify_wanted(#{type => <<"alert.opened">>, data => #{key => <<"routine">>}})),
    [?assertEqual([], eagent_ext:F()) || F <- [tools, routes, public_prefixes, client_paths, children,
                                                profile_sections]],
    ?assertEqual(none, eagent_ext:approval_kind(<<"commerce">>)),
    ?assertEqual(none, eagent_ext:tool(market_buy)),
    ?assertEqual(default, eagent_ext:sign_in(#{})),
    ?assertEqual(none, eagent_api_v1:internal(<<"/api/v1/commerce">>)),
    Core = maps:keys(eagent_owner_tools:schemas()),
    ?assertEqual([], [T || T <- Core, lists:member(T, [market_offers, market_buy, market_sell,
                                                       market_deals, market_decide])]).

%% The default: the Averato network, the market, commerce, the sandbox and NCM, as in 0.5.0.
the_default_has_the_three() ->
    application:unset_env(agents, extensions),
    ok = eagent_ext:load(),
    %% Antodon's tree has only the sandbox of eAgent's built-in extensions: the
    %% default, less those not in the tree (they are skipped, logged)
    Default = [eagent_ext_averato, eagent_ext_market, eagent_ext_commerce, eagent_ext_files, eagent_ext_sandbox, eagent_ext_ncm],
    ?assertEqual([M || M <- Default, code:which(M) =/= non_existing], eagent_ext:modules()),
    %% the node's files (eagent_ext_files, not in Antodon's tree): a section only the operator sets
    ?assertEqual([<<"files">> || code:which(eagent_ext_files) =/= non_existing], eagent_ext:operator_sections()),
    ?assertMatch({_, {eagent_run_code, tool}}, eagent_ext:tool(run_code)),
    %% NCM is not in Antodon's tree
    _ = code:which(eagent_ext_ncm) =:= non_existing orelse
        ?assertMatch({_, {eagent_ext_ncm, tool}}, eagent_ext:tool(translate_de_en)),
    ?assertEqual([<<"run_code">>] ++ [<<"translate_de_en">> || code:which(eagent_ext_ncm) =/= non_existing],
                 eagent_ext:public_tools()),
    ?assert(agent_tools:public_safe(<<"run_code">>)),
    %% each domain's parts where its app is in the tree (Antodon's has none of them)
    Has = fun(M) -> code:which(M) =/= non_existing end,
    _ = Has(eagent_ext_market) andalso ?assertMatch({_, {eagent_market_tools, tool}}, eagent_ext:tool(<<"market_buy">>)),
    _ = Has(eagent_ext_commerce) andalso begin
            ?assertMatch({_, {eagent_commerce, tool}}, eagent_ext:tool(commerce_buy)),
            ?assertEqual(eagent_ext_commerce, eagent_ext:approval_kind(<<"commerce">>))
        end,
    ?assertEqual([P || {M, P} <- [{eagent_ext_averato, <<"/averato-agent/">>}, {eagent_ext_commerce, <<"/commerce/">>}],
                       Has(M)], eagent_ext:public_prefixes()),
    ?assertEqual([S || {M, S} <- [{eagent_ext_averato, <<"a2a_targets">>}, {eagent_ext_commerce, <<"commerce">>},
                                {eagent_ext_files, <<"files">>}], Has(M)],
                 [S || {S, _, _} <- eagent_ext:profile_sections()]),
    _ = Has(eagent_ext_averato) andalso begin
            ?assertMatch({_, {eagent_averato_tools, tool}}, eagent_ext:tool(call_agent)),
            ?assert(lists:member(eagent_averato, [maps:get(id, C) || C <- eagent_ext:children()]))
        end,
    ok.

%% A domain of its own, registered at run time: its tool runs in the caller, its approval
%% kind and profile section take effect at once.
a_domain_registers_itself() ->
    application:set_env(agents, extensions, []),
    ok = eagent_ext:load(),
    ok = eagent_ext:register(eagent_ext_test_ext),
    ok = eagent_ext:register(eagent_ext_test_ext),           %% once is enough
    ?assertEqual([eagent_ext_test_ext], eagent_ext:modules()),
    ?assertEqual({ok, #{<<"x">> => 1}}, agent_tools:execute_tool(<<"ext_echo">>, #{<<"x">> => 1})),
    ?assertEqual(eagent_ext_test_ext, eagent_ext:approval_kind(<<"action">>)),
    [{<<"firewall">>, {eagent_ext_test_ext, valid}, _}] = eagent_ext:profile_sections(),
    ?assertEqual([<<"/ext-public/">>], eagent_ext:public_prefixes()),
    ?assertEqual([{[<<"api">>, <<"ext">>], [<<"GET">>]}], eagent_ext:client_paths()),
    %% its read-only tools feed the fast path; its sign-in page and its /api/v1 paths
    ?assertEqual([<<"ext_echo">>], eagent_ext:read_only_tools()),
    ?assert(fast_path:read_only(#{<<"tool">> => <<"ext_echo">>})),
    ?assertEqual(<<"/auth/owner/">>, eagent_ext:sign_in(#{})),
    %% its notify filters: every one must say yes; a failing one says yes
    ?assertNot(eagent_ext:notify_wanted(#{type => <<"alert.opened">>, data => #{key => <<"routine">>}})),
    ?assert(eagent_ext:notify_wanted(#{type => <<"alert.opened">>, data => #{key => <<"intruder">>}})),
    ?assertEqual({ok, <<"/api/ext/findings/f1">>}, eagent_api_v1:internal(<<"/api/v1/findings/f1">>)).

%% A listed module whose app the release leaves out: skipped, the rest loaded.
one_not_in_the_release_is_skipped() ->
    application:set_env(agents, extensions, [eagent_ext_not_here, eagent_ext_test_ext]),
    ok = eagent_ext:load(),
    ?assertEqual([eagent_ext_test_ext], eagent_ext:modules()),
    ?assertEqual({error, not_loaded}, eagent_ext:register(eagent_ext_not_here)).
