%%% local_only_tools_test.erl — agent tools and model clients stay local
-module(local_only_tools_test).
-include_lib("eunit/include/eunit.hrl").

%% Only eagent's own tools exist: nothing that reaches the network or the
%% host (shell, files, generic HTTP, web search, code reload) is there to
%% call, whatever a model asks for.
tools_test_() ->
    {setup,
     fun() ->
         %% as in Antodon's sys.config: its own extension and the Messenger's
         application:set_env(agents, extensions, [antodon_ext, antodon_messenger_ext]),
         ok = eagent_ext:load(),
         {ok, Pid} = agent_tools:start_link(#{}), unlink(Pid), Pid
     end,
     fun(Pid) ->
         gen_server:stop(Pid),
         application:unset_env(agents, extensions),
         persistent_term:erase({eagent_ext, registry})
     end,
     [fun only_eagent_tools/0]}.

only_eagent_tools() ->
    %% Antodon's tools come through its extension (antodon_ext, eAgent 0.6.0);
    %% the Messenger's (antodon_messenger_ext) brings none: the agent network's
    %% call_agent is left out (the setup loads them as Antodon's sys.config does)
    ?assertEqual(lists:sort([knowledge_base_retrieval, device_metrics, device_api, ask_owner,
                             events_query, ioc_lookup, firewall_state, request_action,
                             %% a critical asset's owner proposes a fleet action: an approval, nothing runs
                             asset_action,
                             %% (no run_code: the sandbox is not in Antodon's release)
                             calculate, instance_history, notify_owner, follow_up, remember,
                             %% its documents: files and the local knowledge store
                             doc_search, doc_read, doc_create, doc_edit]),
                 lists:sort(agent_tools:list_tools())),
    [?assertEqual({error, {unknown_tool, T}}, agent_tools:execute_tool(T, #{}))
     || T <- [shell, http_request, fetch_url, web_search, file_write, reload_module, jina_search]],
    ?assertEqual([], agent_tools:get_tools([shell, web_search])).

%% -- model clients ----------------------------------------------------------

%% Without a configured model nothing is sent anywhere (no default URL is
%% guessed); a configured external URL is no model in local-only mode; an
%% explicit external base_url is refused before anything is sent.
chat_default_endpoint_is_local_test() ->
    clear(),
    %% Antodon's model policy, as config/sys.config sets it (models:endpoint/2)
    application:set_env(models, endpoint_policy, {antodon_model, endpoint}),
    {ok, _} = application:ensure_all_started(inets),
    [os:unsetenv(V) || V <- ["VLLM_BASE_URL", "ANTODON_MODEL_URL", "ANTODON_MODEL", "LLM_MODEL"]],
    %% the closed default port is "unreachable": retried and then the fallback;
    %% short delays and no fallback, so the answer comes within the test's 5 s
    os:putenv("MODEL_RETRY_DELAYS_MS", "10"),
    os:unsetenv("EAGENT_FALLBACK_URL"),
    %% a fresh client, so it reads the env now (other tests may leave one running)
    application:stop(models),
    case whereis(openai_chat) of undefined -> ok; Old -> gen_server:stop(Old) end,
    {ok, Pid} = openai_chat:start_link(#{}), unlink(Pid),
    try
        Msgs = [#{<<"role">> => <<"user">>, <<"content">> => <<"secret">>}],
        ?assertMatch({error, {no_model, _}},
                     openai_chat:create_chat_completion(<<"some-model">>, Msgs, #{})),
        os:putenv("ANTODON_MODEL_URL", "https://openrouter.ai/api/v1"),
        ?assertMatch({none, <<"refused by the local-only policy", _/binary>>}, antodon_model:endpoint()),
        ?assertMatch({error, {no_model, _}},
                     openai_chat:create_chat_completion(<<"some-model">>, Msgs, #{})),
        os:unsetenv("ANTODON_MODEL_URL"),
        External = openai_chat:create_chat_completion(<<"some-model">>, Msgs,
                       #{base_url => <<"https://openrouter.ai/api/v1">>}),
        ?assert(contains(External, "non_local_endpoint")),
        ?assert(contains(External, "openrouter.ai"))
    after
        gen_server:stop(Pid),
        os:unsetenv("MODEL_RETRY_DELAYS_MS"),
        application:unset_env(models, endpoint_policy)
    end.

stem_anthropic_refused_test() ->
    clear(),
    ?assertEqual({error, {non_local_endpoint, <<"api.anthropic.com">>}},
                 outbound_policy:check_host(<<"api.anthropic.com">>)).

%% -- helpers ----------------------------------------------------------------

contains(Term, Str) ->
    string:find(lists:flatten(io_lib:format("~p", [Term])), Str) =/= nomatch.

clear() ->
    os:unsetenv("AGENTS_LOCAL_ONLY"),
    application:unset_env(models, local_only).
