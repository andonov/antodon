%%% local_tier_test.erl — agents default to the local tier
-module(local_tier_test).
-include_lib("eunit/include/eunit.hrl").

-export([init/2]).   %% cowboy handler: fake OpenAI-compatible chat server

-define(L, local_tier_test_listener).
-define(LOG, local_tier_test_log).

%% -- llm_selector -----------------------------------------------------------

selector_test_() ->
    {foreach, fun clear/0, fun(_) -> stop_selector(), clear() end, [
        fun default_is_local/0,
        fun remote_env_tier_replaced_in_local_only/0,
        fun remote_env_tier_kept_when_off/0,
        fun set_remote_tier_refused/0,
        fun set_remote_tier_allowed_when_off/0,
        fun local_config_uses_vllm_settings/0,
        fun empty_llm_model_means_default/0,
        fun effective_model_mapping/0
    ]}.

default_is_local() ->
    start_selector(),
    ?assertEqual(local, llm_selector:get_tier()).

remote_env_tier_replaced_in_local_only() ->
    os:putenv("LLM_TIER", "remote_paid"),
    start_selector(),
    ?assertEqual(local, llm_selector:get_tier()).

remote_env_tier_kept_when_off() ->
    os:putenv("LLM_TIER", "remote_paid"),
    os:putenv("AGENTS_LOCAL_ONLY", "false"),
    start_selector(),
    ?assertEqual(remote_paid, llm_selector:get_tier()).

set_remote_tier_refused() ->
    start_selector(),
    ?assertEqual({error, {local_only, remote_free}}, llm_selector:set_tier(remote_free)),
    ?assertEqual(local, llm_selector:get_tier()),
    ?assertEqual(ok, llm_selector:set_tier(local, <<"qwen2.5-7b">>)).

set_remote_tier_allowed_when_off() ->
    os:putenv("AGENTS_LOCAL_ONLY", "false"),
    start_selector(),
    ?assertEqual(ok, llm_selector:set_tier(remote_free)),
    ?assertEqual(remote_free, llm_selector:get_tier()).

local_config_uses_vllm_settings() ->
    os:putenv("VLLM_BASE_URL", "http://127.0.0.1:8094/v1"),
    os:putenv("VLLM_API_KEY", "k1"),
    os:putenv("LLM_MODEL", "qwen2.5-coder-32b"),
    start_selector(),
    ?assertMatch({ok, #{tier := <<"local">>, base_url := <<"http://127.0.0.1:8094/v1">>,
                        api_key := <<"k1">>, model := <<"qwen2.5-coder-32b">>}},
                 llm_selector:get_config()).

empty_llm_model_means_default() ->
    os:putenv("LLM_MODEL", ""),
    start_selector(),
    {ok, #{model := M}} = llm_selector:get_config(),
    ?assertNotEqual(<<>>, M).

effective_model_mapping() ->
    os:putenv("LLM_MODEL", "qwen2.5-7b"),
    start_selector(),
    ?assertEqual(<<"qwen2.5-7b">>, llm_selector:effective_model(undefined)),
    ?assertEqual(<<"qwen2.5-7b">>, llm_selector:effective_model(<<"gpt-4o">>)),
    ?assertEqual(<<"qwen2.5-7b">>, llm_selector:effective_model(<<"claude-sonnet-4-20250514">>)),
    ?assertEqual(<<"qwen2.5-7b">>, llm_selector:effective_model(<<"o4-mini">>)),
    ?assertEqual(<<"llama3.1-8b">>, llm_selector:effective_model(<<"llama3.1-8b">>)),
    %% "o3" prefix rule must not catch local names that merely start with o
    ?assertEqual(<<"openhermes-7b">>, llm_selector:effective_model(<<"openhermes-7b">>)).

%% -- routing: model_selection_strategy + an agent end to end -----------------

routing_test_() ->
    {setup, fun setup_routing/0, fun cleanup_routing/1,
     fun(_) -> [
        {"strategy returns the configured local endpoint", fun strategy_configured/0},
        {"template agent (gpt-4o) talks to the local model", {timeout, 30, fun agent_end_to_end/0}}
     ] end}.

setup_routing() ->
    clear(),
    {ok, _} = application:ensure_all_started(inets),
    {ok, _} = application:ensure_all_started(cowboy),
    ets:new(?LOG, [named_table, public, bag]),
    {ok, _} = cowboy:start_clear(?L, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
                                 #{env => #{dispatch => cowboy_router:compile(
                                     [{'_', [{"/v1/chat/completions", ?MODULE, []}]}])}}),
    os:putenv("VLLM_BASE_URL", "http://127.0.0.1:" ++ integer_to_list(ranch:get_port(?L)) ++ "/v1"),
    os:putenv("LLM_MODEL", "fvllmp-chat"),
    start_selector(),
    {ok, Mss} = model_selection_strategy:start_link(), unlink(Mss),
    {ok, Tools} = agent_tools:start_link(#{}), unlink(Tools),
    {ok, _} = application:ensure_all_started(models),
    [Mss, Tools].

cleanup_routing(Pids) ->
    [catch gen_server:stop(P) || P <- Pids],
    stop_selector(),
    application:stop(models),
    cowboy:stop_listener(?L),
    catch ets:delete(?LOG),
    clear().

strategy_configured() ->
    {ok, Sel} = model_selection_strategy:select(#{task => ai, prompt => <<>>, need_tools => false}),
    ?assertMatch(#{model := <<"fvllmp-chat">>, source := configured, runtime := local}, Sel),
    ?assertEqual(list_to_binary(os:getenv("VLLM_BASE_URL")), maps:get(base_url, Sel)).

agent_end_to_end() ->
    {ok, Pid} = agent_instance:start_link(#{id => <<"lt1">>, name => <<"Template agent">>, type => ai,
                                            model => <<"gpt-4o">>, tools => [],
                                            system_prompt => <<"You help with pumps.">>}),
    unlink(Pid),
    try
        Reply = agent_instance:execute(Pid, #{action => <<"chat">>, message => <<"pump status?">>}),
        ?assert(string:find(io_lib:format("~p", [Reply]), "local reply") =/= nomatch),
        [Req] = [R || {req, R} <- ets:tab2list(?LOG)],
        ?assertEqual(<<"fvllmp-chat">>, maps:get(<<"model">>, Req))
    after
        gen_server:stop(Pid)
    end.

%% fake chat server
init(Req0, State) ->
    {ok, Body, Req1} = cowboy_req:read_body(Req0),
    ets:insert(?LOG, {req, jsx:decode(Body, [return_maps])}),
    Resp = #{<<"choices">> => [#{<<"index">> => 0, <<"finish_reason">> => <<"stop">>,
                                 <<"message">> => #{<<"role">> => <<"assistant">>,
                                                    <<"content">> => <<"local reply">>}}]},
    {ok, cowboy_req:reply(200, #{<<"content-type">> => <<"application/json">>},
                          jsx:encode(Resp), Req1), State}.

%% -- helpers ----------------------------------------------------------------

start_selector() ->
    stop_selector(),
    {ok, Pid} = llm_selector:start_link(), unlink(Pid), ok.

stop_selector() ->
    case whereis(llm_selector) of
        undefined -> ok;
        Pid -> gen_server:stop(Pid)
    end.

clear() ->
    [os:unsetenv(V) || V <- ["LLM_TIER", "LLM_PROVIDER", "LLM_MODEL", "VLLM_BASE_URL",
                             "VLLM_API_KEY", "AGENTS_LOCAL_ONLY"]],
    ok.
