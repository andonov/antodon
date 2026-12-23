%% secret_redact.erl
%% Keeps this node's credentials out of what it sends to clients.
%%
%% The secrets are the values of the env vars below that this node holds
%% (model endpoint keys, the MQTT password, the release cookie) plus any
%% text matching a secret pattern: EAGENT_SECRET_PATTERNS (regular
%% expressions separated by spaces: a comma belongs to quantifiers such as
%% {20,}), by default FVLLMP router (pearl) tokens,
%% OpenAI-style keys and GitHub tokens. redact/1 replaces each with [redacted]
%% wherever it appears; secret_redact_h applies it to every HTTP response
%% body, and websocket handlers apply it to the frames they send. A safety
%% net, not the error handling: errors should not carry request options in
%% the first place (openai_call).
%%
%% AGENTS_API_TOKEN is not on the list: the client already sent it.
%%
%% Logs: log_filter/2, a primary logger filter (install_log_filter/0, at
%% start), drops credential headers (authorization, cookie, ...) and API
%% keys from every log event, wherever they sit (a crash report carries the
%% whole request), and masks the secrets above plus AGENTS_API_TOKEN.
-module(secret_redact).

-export([redact/1, secrets/0, ws/1]).
-export([install_log_filter/0, log_filter/2, scrub/1]).

-define(LOG_VARS, ["AGENTS_API_TOKEN", "EAGENT_PEARL_TOKEN"]).
%% Map keys whose values never go into a log.
-define(SECRET_KEYS, [<<"authorization">>, <<"cookie">>, <<"set-cookie">>, <<"x-proxy-auth">>,
                      <<"proxy-authorization">>, <<"x-api-key">>, <<"api_key">>, <<"apikey">>,
                      authorization, cookie, api_key, apikey, password, <<"password">>]).
-define(MAX_DEPTH, 40).

-define(VARS, ["VLLM_API_KEY", "EMBEDDINGS_API_KEY", "STEM_LLM_API_KEY", "OPENAI_API_KEY",
               "ANTHROPIC_API_KEY", "OPENROUTER_API_KEY", "AGENTLEARN_LLM_API_KEY",
               "MEM0_API_KEY", "MQTT_PASSWORD", "RELEASE_COOKIE"]).
-define(MASK, <<"[redacted]">>).

%% iodata in, binary out (unchanged content when there is nothing to hide).
-spec redact(iodata()) -> binary().
redact(Data) ->
    Bin = iolist_to_binary(Data),
    Plain = lists:foldl(fun(S, Acc) -> binary:replace(Acc, S, ?MASK, [global]) end,
                        Bin, secrets()),
    mask_patterns(Plain).

%% A cowboy_websocket callback's result with its text frames redacted
%% ({reply, Frames, State[, hibernate]} or {Commands, State[, hibernate]}).
-spec ws(term()) -> term().
ws({reply, Frames, State}) -> {reply, frames(Frames), State};
ws({reply, Frames, State, H}) -> {reply, frames(Frames), State, H};
ws({Commands, State}) when is_list(Commands) -> {frames(Commands), State};
ws({Commands, State, H}) when is_list(Commands) -> {frames(Commands), State, H};
ws(Other) -> Other.

%% -- Logs -------------------------------------------------------------------------

-spec install_log_filter() -> ok | {error, term()}.
install_log_filter() ->
    _ = logger:remove_primary_filter(eagent_secrets),
    persistent_term:put({?MODULE, log_secrets}, log_secrets()),
    logger:add_primary_filter(eagent_secrets, {fun ?MODULE:log_filter/2, []}).

%% A logger filter: the event with its message scrubbed.
-spec log_filter(logger:log_event(), term()) -> logger:filter_return().
log_filter(#{msg := Msg} = Event, _) ->
    try Event#{msg := scrub_msg(Msg)}
    catch _:_ -> Event                         %% never lose a log line over this
    end.

scrub_msg({report, R}) -> {report, scrub(R)};
scrub_msg({string, S}) -> {string, scrub(S)};
scrub_msg({Format, Args}) when is_list(Args) -> {Format, scrub(Args)};
scrub_msg(Other) -> Other.

%% Any term: credential map entries masked, secret values replaced.
-spec scrub(term()) -> term().
scrub(T) -> scrub(T, persistent_term:get({?MODULE, log_secrets}, []), 0).

scrub(T, _, D) when D > ?MAX_DEPTH -> T;
scrub(M, Ss, D) when is_map(M) ->
    maps:map(fun(K, V) ->
                 case lists:member(lower(K), ?SECRET_KEYS) of
                     true -> ?MASK;
                     false -> scrub(V, Ss, D + 1)
                 end
             end, M);
scrub(B, Ss, _) when is_binary(B) -> mask(B, Ss);
scrub(L, Ss, D) when is_list(L) ->
    case io_lib:printable_unicode_list(L) of
        true when L =/= [] ->
            B = unicode:characters_to_binary(L),
            case mask(B, Ss) of B -> L; Masked -> unicode:characters_to_list(Masked) end;
        _ ->
            scrub_list(L, Ss, D)
    end;
scrub(T, Ss, D) when is_tuple(T) -> list_to_tuple(scrub_list(tuple_to_list(T), Ss, D));
scrub(T, _, _) -> T.

%% Proper and improper lists.
scrub_list([H | T], Ss, D) -> [scrub(H, Ss, D + 1) | scrub_list(T, Ss, D)];
scrub_list([], _, _) -> [];
scrub_list(Tail, Ss, D) -> scrub(Tail, Ss, D + 1).

mask(B, []) -> mask_patterns(B);
mask(B, Ss) ->
    case binary:match(B, Ss) of
        nomatch -> mask_patterns(B);
        _ -> mask_patterns(lists:foldl(fun(S, Acc) -> binary:replace(Acc, S, ?MASK, [global]) end, B, Ss))
    end.

%% Text matching a secret pattern (a deployment's own may be short).
mask_patterns(B) when byte_size(B) < 8 -> B;
mask_patterns(B) ->
    lists:foldl(fun(Re, Acc) -> re:replace(Acc, Re, ?MASK, [global, {return, binary}]) end, B, patterns()).

-define(DEFAULT_PATTERNS, "fvl_[0-9a-f]{48} sk-[A-Za-z0-9_-]{20,} gh[pousr]_[A-Za-z0-9]{36} github_pat_[A-Za-z0-9_]{40,}").

%% The secret patterns, compiled once per setting.
patterns() ->
    Spec = os:getenv("EAGENT_SECRET_PATTERNS", ?DEFAULT_PATTERNS),
    case persistent_term:get({?MODULE, patterns}, undefined) of
        {Spec, Res} -> Res;
        _ ->
            Res = [R || P <- string:lexemes(Spec, " \t\n"), {ok, R} <- [re:compile(P, [unicode])]],
            persistent_term:put({?MODULE, patterns}, {Spec, Res}),
            Res
    end.

lower(K) when is_binary(K) -> string:lowercase(K);
lower(K) when is_atom(K) -> K;
lower(K) -> K.

log_secrets() ->
    lists:usort(secrets() ++ [list_to_binary(V) || Var <- ?LOG_VARS, V <- [os:getenv(Var)],
                                                   is_list(V), length(V) >= 12]).

frames(Fs) when is_list(Fs) -> [frame(F) || F <- Fs];
frames(F) -> frame(F).

frame({text, Data}) -> {text, redact(Data)};
frame({close, Code, Reason}) when is_binary(Reason); is_list(Reason) -> {close, Code, redact(Reason)};
frame(F) -> F.

%% The configured secret values worth hiding (placeholders and short values
%% such as "none" are not secrets, and replacing them would mangle text).
-spec secrets() -> [binary()].
secrets() ->
    lists:usort([list_to_binary(V) || Var <- ?VARS, V <- [os:getenv(Var)],
                                      is_list(V), length(V) >= 12,
                                      not lists:member(V, ["sk-...", "sk-ant-..."])]).
