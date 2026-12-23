%% eagent_limits.erl — rate limits and quotas per client team, so one
%% team's loop cannot starve the others.
%%
%%   requests     API requests per minute (nova_auth)
%%   model_calls  requests that need the model, per hour (eagent_pipeline):
%%                answers from learned procedures do not count
%%
%% Defaults 600 requests a minute and 300 model calls an hour per team;
%% AGENTS_CLIENT_LIMITS (JSON) changes them, for all teams ("default") or
%% one: {"default": {"requests_per_minute": 600, "model_calls_per_hour": 300},
%%       "techupgrade": {"model_calls_per_hour": 1000}}.
%% The operator and operator-level people have no limits. Counted in fixed
%% windows (the current minute / hour) in an ETS table.
-module(eagent_limits).
-behaviour(gen_server).

-export([start_link/0, take/2, limit/2, usage/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(TAB, eagent_limits).        %% {{Client, Kind, Window}, Count}
-define(DEFAULTS, #{requests => 600, model_calls => 300}).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% Count one Kind for Client: ok, or {limited, RetryAfterSeconds, Limit}.
-spec take(binary(), requests | model_calls) -> ok | {limited, pos_integer(), pos_integer()}.
take(Client, Kind) ->
    Limit = limit(Client, Kind),
    {Window, Ends} = window(Kind),
    case catch ets:update_counter(?TAB, {Client, Kind, Window}, 1, {{Client, Kind, Window}, 0}) of
        N when is_integer(N), N > Limit ->
            _ = catch eagent_metrics:inc(eagent_rate_limited_total, [{client, Client}, {kind, Kind}]),
            {limited, max(1, (Ends - erlang:system_time(millisecond)) div 1000 + 1), Limit};
        _ -> ok                                  %% within the limit, or no table: never block
    end.

-spec limit(binary(), requests | model_calls) -> pos_integer().
limit(<<"public:", _/binary>>, Kind) ->
    %% a public chat's visitor (public_handler): far less than a team
    Key = case Kind of requests -> <<"requests_per_minute">>; model_calls -> <<"model_calls_per_hour">> end,
    case maps:get(Key, maps:get(<<"public">>, config(), #{}), undefined) of
        N when is_integer(N), N > 0 -> N;
        _ -> case Kind of requests -> 20; model_calls -> 60 end
    end;
limit(Client, Kind) ->
    Cfg = config(),
    Key = case Kind of requests -> <<"requests_per_minute">>; model_calls -> <<"model_calls_per_hour">> end,
    Pick = fun(M) -> case maps:get(Key, M, undefined) of N when is_integer(N), N > 0 -> N; _ -> undefined end end,
    case {Pick(maps:get(Client, Cfg, #{})), Pick(maps:get(<<"default">>, Cfg, #{}))} of
        {N, _} when is_integer(N) -> N;
        {_, N} when is_integer(N) -> N;
        _ -> maps:get(Kind, ?DEFAULTS)
    end.

%% What Client used in the current windows, with its limits.
-spec usage(binary()) -> map().
usage(Client) ->
    maps:from_list([begin
                        {W, Ends} = window(K),
                        Used = case catch ets:lookup(?TAB, {Client, K, W}) of [{_, N}] -> N; _ -> 0 end,
                        {K, #{used => Used, limit => limit(Client, K), resets_at => Ends}}
                    end || K <- [requests, model_calls]]).

%% -- gen_server: owns the table, drops old windows -----------------------------------

init([]) ->
    ets:new(?TAB, [named_table, public, set, {write_concurrency, true}]),
    erlang:send_after(60_000, self(), sweep),
    {ok, #{}}.

handle_info(sweep, S) ->
    {Min, _} = window(requests), {Hour, _} = window(model_calls),
    ets:select_delete(?TAB, [{{{'_', requests, '$1'}, '_'}, [{'<', '$1', Min}], [true]},
                             {{{'_', model_calls, '$1'}, '_'}, [{'<', '$1', Hour}], [true]}]),
    erlang:send_after(60_000, self(), sweep),
    {noreply, S};
handle_info(_, S) -> {noreply, S}.

handle_call(_, _, S) -> {reply, {error, unknown_request}, S}.
handle_cast(_, S) -> {noreply, S}.
terminate(_, _) -> ok.
code_change(_, S, _) -> {ok, S}.

%% -- internal ----------------------------------------------------------------------

%% {window number, when it ends (ms)}
window(Kind) ->
    Len = case Kind of requests -> 60_000; model_calls -> 3_600_000 end,
    Now = erlang:system_time(millisecond),
    W = Now div Len,
    {W, (W + 1) * Len}.

config() ->
    case persistent_term:get({?MODULE, config}, undefined) of
        undefined ->
            C = case os:getenv("AGENTS_CLIENT_LIMITS") of
                J when is_list(J), J =/= "" ->
                    try json:decode(list_to_binary(J)) of
                        M when is_map(M) -> M;
                        _ -> #{}
                    catch _:_ -> logger:warning("[limits] AGENTS_CLIENT_LIMITS is not valid JSON"), #{}
                    end;
                _ -> #{}
            end,
            persistent_term:put({?MODULE, config}, C),
            C;
        C -> C
    end.
