%%% secret_redact_test.erl — credentials never reach a client
-module(secret_redact_test).
-include_lib("eunit/include/eunit.hrl").

-export([init/2]).   %% cowboy handler for the HTTP tests

-define(KEY, "fvl_0123456789abcdef0123456789abcdef0123456789abcdef").
-define(OTHER, "sk-local-0123456789").
-define(L, secret_redact_test_listener).

redact_test_() ->
    {setup, fun set_env/0, fun unset_env/1, [
        fun values_and_tokens/0,
        fun websocket_results/0
    ]}.

values_and_tokens() ->
    ?assertEqual([<<?KEY>>, <<?OTHER>>], secret_redact:secrets()),
    Out = secret_redact:redact([<<"key=">>, ?KEY, <<" other=">>, <<?OTHER>>, <<" none">>]),
    ?assertEqual(<<"key=[redacted] other=[redacted] none">>, Out),
    %% any pearl token, configured here or not
    ?assertEqual(<<"t=[redacted]">>,
                 secret_redact:redact(<<"t=fvl_ffffffffffffffffffffffffffffffffffffffffffffffff">>)),
    ?assertEqual(<<"nothing to hide">>, secret_redact:redact(<<"nothing to hide">>)).

websocket_results() ->
    Text = <<"{\"error\":\"", ?KEY, "\"}">>,
    ?assertEqual({reply, {text, <<"{\"error\":\"[redacted]\"}">>}, s},
                 secret_redact:ws({reply, {text, Text}, s})),
    ?assertEqual({[{text, <<"{\"error\":\"[redacted]\"}">>}, {binary, <<?KEY>>}], s, hibernate},
                 secret_redact:ws({[{text, Text}, {binary, <<?KEY>>}], s, hibernate})),
    ?assertEqual({ok, s}, secret_redact:ws({ok, s})).

%% -- every HTTP response, whatever handler wrote it ----------------------------

http_test_() ->
    {setup,
     fun() ->
         set_env(),
         {ok, _} = application:ensure_all_started(cowboy),
         {ok, _} = application:ensure_all_started(inets),
         Dispatch = cowboy_router:compile([{'_', [{"/[...]", ?MODULE, []}]}]),
         {ok, _} = cowboy:start_clear(?L, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
                                      #{env => #{dispatch => Dispatch},
                                        stream_handlers => [cowboy_compress_h, secret_redact_h, cowboy_stream_h]}),
         ok
     end,
     fun(_) -> cowboy:stop_listener(?L), unset_env(ok) end,
     [fun response_body_redacted/0, fun streamed_body_redacted/0]}.

response_body_redacted() ->
    {200, Headers, Body} = fetch("/reply"),
    ?assertEqual(<<"{\"error\":\"key [redacted] failed\"}">>, Body),
    ?assertEqual(integer_to_list(byte_size(Body)), proplists:get_value("content-length", Headers)).

streamed_body_redacted() ->
    {200, _, Body} = fetch("/stream"),
    ?assertEqual(<<"part [redacted]\n">>, Body).

init(Req0, State) ->
    Req = case cowboy_req:path(Req0) of
        <<"/reply">> ->
            cowboy_req:reply(200, #{<<"content-type">> => <<"application/json">>},
                             <<"{\"error\":\"key ", ?KEY, " failed\"}">>, Req0);
        <<"/stream">> ->
            R = cowboy_req:stream_reply(200, #{<<"content-type">> => <<"text/plain">>}, Req0),
            ok = cowboy_req:stream_body(<<"part ", ?OTHER, "\n">>, fin, R),
            R
    end,
    {ok, Req, State}.

fetch(Path) ->
    Url = "http://127.0.0.1:" ++ integer_to_list(ranch:get_port(?L)) ++ Path,
    {ok, {{_, Status, _}, Headers, Body}} = httpc:request(get, {Url, []}, [], [{body_format, binary}]),
    {Status, Headers, Body}.

%% -- a failed model client call carries no request options ---------------------

client_failure_is_clean_test() ->
    %% a "client" that crashes on the call with the key in its stack
    Pid = spawn(fun() ->
        receive {'$gen_call', _From, _Req} ->
            exit({{badmap, <<"x">>}, [{openai_chat, do_create_chat_completion,
                                       [m, [], #{api_key => <<?KEY>>}, state], []}]})
        end
    end),
    Result = openai_call:call(Pid, {create_chat_completion, m, [], #{api_key => <<?KEY>>}}, 5000),
    ?assertEqual({error, {client_failed, {badmap, <<"x">>}}}, Result),
    ?assertEqual({error, {client_failed, noproc}},
                 openai_call:call(Pid, {create_chat_completion, m, [], #{api_key => <<?KEY>>}}, 5000)).

set_env() ->
    os:putenv("VLLM_API_KEY", ?KEY),
    os:putenv("EMBEDDINGS_API_KEY", ?OTHER),
    os:putenv("STEM_LLM_API_KEY", "none"),           %% too short to be a secret
    ok.

unset_env(_) ->
    [os:unsetenv(V) || V <- ["VLLM_API_KEY", "EMBEDDINGS_API_KEY", "STEM_LLM_API_KEY"]],
    ok.

%% the default patterns cover more than router tokens; a deployment adds its own
patterns_test() ->
    ?assertEqual(<<"key [redacted] end">>, secret_redact:redact(<<"key sk-abcdefghijklmnopqrstuvwxyz012345 end">>)),
    ?assertEqual(<<"[redacted]">>, secret_redact:redact(<<"ghp_abcdefghijklmnopqrstuvwxyz0123456789">>)),
    ?assertEqual(<<"plain text stays">>, secret_redact:redact(<<"plain text stays">>)),
    os:putenv("EAGENT_SECRET_PATTERNS", "acme_[0-9]{8}"),
    try
        ?assertEqual(<<"id [redacted]!">>, secret_redact:redact(<<"id acme_12345678!">>)),
        %% only the configured patterns, then
        ?assertEqual(<<"sk-abcdefghijklmnopqrstuvwxyz012345">>, secret_redact:redact(<<"sk-abcdefghijklmnopqrstuvwxyz012345">>))
    after
        os:unsetenv("EAGENT_SECRET_PATTERNS")
    end.
