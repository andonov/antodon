%% eagent_metrics.erl — eagent's own metrics in the Prometheus text format
%% (GET /metrics, metrics_handler).
%%
%% Counters and histograms are kept in one ETS table that this process
%% owns; any process updates them (inc/2,3, observe/3), and an update
%% before the table exists or with bad input is dropped, never an error.
%% Gauges (instances, open alerts, waiting approvals, procedures, the
%% node's memory and processes) are read when scraped.
-module(eagent_metrics).
-behaviour(gen_server).

-export([start_link/0, inc/2, inc/3, observe/3, render/0, http/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(TAB, eagent_metrics).
%% seconds
-define(BUCKETS, [0.01, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10, 30, 60, 120, 300]).

%% name → {type, help}
-define(INFO, #{
    eagent_runs_total => {counter, "Requests to instances, by instance and path (fast: a learned procedure, deep: the model)"},
    eagent_run_errors_total => {counter, "Requests that failed, by instance"},
    eagent_escalations_total => {counter, "Procedure replays handed over to the model, by instance"},
    eagent_run_duration_seconds => {histogram, "Request duration, by path"},
    eagent_model_calls_total => {counter, "Calls to the model endpoint, by result"},
    eagent_model_call_duration_seconds => {histogram, "Model call duration"},
    eagent_model_retries_total => {counter, "Model calls tried again because the model server was busy, by HTTP status"},
    eagent_model_fallbacks_total => {counter, "Model calls answered by the smaller fallback model"},
    eagent_sandbox_runs_total => {counter, "Sandbox code runs, by result"},
    eagent_events_total => {counter, "Instance events (alerts, approvals, procedures, golden runs, ...), by type"},
    eagent_webhook_deliveries_total => {counter, "Webhook delivery attempts, by success"},
    eagent_mqtt_messages_total => {counter, "Messages from teams' MQTT brokers, by team and whether stored"},
    eagent_notifications_total => {counter, "E-mails to owners, by success"},
    eagent_rate_limited_total => {counter, "Client requests refused by their limits, by client and kind"},
    eagent_http_requests_total => {counter, "HTTP requests, by method and status class"},
    eagent_http_request_duration_seconds => {histogram, "HTTP request duration"}
}).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

-spec inc(atom(), [{atom(), term()}]) -> ok.
inc(Name, Labels) -> inc(Name, Labels, 1).

-spec inc(atom(), [{atom(), term()}], non_neg_integer()) -> ok.
inc(Name, Labels, N) ->
    Key = {Name, labels(Labels)},
    _ = (catch ets:update_counter(?TAB, Key, N, {Key, 0})),
    ok.

%% One observation of a histogram, in seconds.
-spec observe(atom(), [{atom(), term()}], number()) -> ok.
observe(Name, Labels, Seconds) when is_number(Seconds), Seconds >= 0 ->
    Key = {Name, labels(Labels)},
    N = length(?BUCKETS),
    Bucket = [{3 + I, 1} || {I, Le} <- lists:zip(lists:seq(1, N), ?BUCKETS), Seconds =< Le],
    Default = list_to_tuple([Key, 0, 0 | lists:duplicate(N, 0)]),
    _ = (catch ets:update_counter(?TAB, Key, [{2, 1}, {3, round(Seconds * 1_000_000)} | Bucket], Default)),
    ok;
observe(_, _, _) ->
    ok.

%% cowboy_metrics_h callback (nova_frontend_sup): every HTTP request.
-spec http(map()) -> ok.
http(#{req := #{method := M}, resp_status := Status, req_start := T0, resp_end := T1})
  when is_integer(T0), is_integer(T1) ->
    Class = case Status of S when is_integer(S) -> <<(integer_to_binary(S div 100))/binary, "xx">>;
                           _ -> <<"none">> end,
    inc(eagent_http_requests_total, [{method, M}, {status, Class}]),
    observe(eagent_http_request_duration_seconds, [],
            erlang:convert_time_unit(T1 - T0, native, microsecond) / 1_000_000);
http(_) ->
    ok.

%% The exposition text.
-spec render() -> iodata().
render() ->
    Rows = case catch ets:tab2list(?TAB) of L when is_list(L) -> L; _ -> [] end,
    ByName = lists:foldl(fun(Row, Acc) ->
                             {Name, _} = element(1, Row),
                             maps:update_with(Name, fun(Rs) -> [Row | Rs] end, [Row], Acc)
                         end, #{}, Rows),
    Recorded = [family(Name, lists:sort(maps:get(Name, ByName, [])))
                || Name <- lists:sort(maps:keys(?INFO))],
    [Recorded, gauges()].

%% -- gen_server: owns the table ----------------------------------------------

init([]) ->
    ets:new(?TAB, [named_table, public, set, {write_concurrency, true}, {read_concurrency, true}]),
    {ok, #{}}.

handle_call(_, _, S) -> {reply, ok, S}.
handle_cast(_, S) -> {noreply, S}.
handle_info(_, S) -> {noreply, S}.

%% -- rendering ----------------------------------------------------------------

family(Name, Rows) ->
    {Type, Help} = maps:get(Name, ?INFO),
    [header(Name, Type, Help) | [sample(Type, Name, Row) || Row <- Rows]].

header(Name, Type, Help) ->
    N = atom_to_list(Name),
    ["# HELP ", N, " ", Help, "\n# TYPE ", N, " ", atom_to_list(Type), "\n"].

sample(counter, Name, {{_, Labels}, V}) ->
    line(Name, Labels, V);
sample(histogram, Name, Row) ->
    {_, Labels} = element(1, Row),
    Count = element(2, Row),
    Sum = element(3, Row) / 1_000_000,
    Counts = [element(3 + I, Row) || I <- lists:seq(1, length(?BUCKETS))],
    %% the stored counts are already cumulative (a value counts in every bucket it fits)
    [[line([Name, "_bucket"], Labels ++ [{le, le(Le)}], C) || {Le, C} <- lists:zip(?BUCKETS, Counts)],
     line([Name, "_bucket"], Labels ++ [{le, <<"+Inf">>}], Count),
     line([Name, "_sum"], Labels, Sum),
     line([Name, "_count"], Labels, Count)].

gauges() ->
    G = fun(Name, Help, Values) ->
            [header(Name, gauge, Help) | [line(Name, L, V) || {L, V} <- Values]]
        end,
    Safe = fun(F) -> try F() catch _:_ -> [] end end,
    [Safe(fun() -> G(eagent_instances, "Instances", [{[], length(device_profiles:list_profiles())}]) end),
     Safe(fun() -> G(eagent_alerts_open, "Open alerts",
                     [{[], length(eagent_monitor:alerts(#{status => open}))}]) end),
     Safe(fun() -> G(eagent_approvals_pending, "Requests waiting for owners",
                     [{[], length(eagent_approvals:list(#{status => pending}))}]) end),
     Safe(fun() -> G(eagent_procedures, "Learned procedures, by status", procedures()) end),
     G(eagent_beam_memory_bytes, "Erlang VM memory", [{[{kind, K}], erlang:memory(K)}
                                                       || K <- [total, processes, ets, binary]]),
     G(eagent_beam_processes, "Erlang processes", [{[], erlang:system_info(process_count)}]),
     G(eagent_uptime_seconds, "Seconds since the node started",
       [{[], element(1, erlang:statistics(wall_clock)) div 1000}])].

procedures() ->
    Statuses = [maps:get(<<"status">>, P, <<"unknown">>)
                || #{<<"id">> := Id} <- device_profiles:list_profiles(), P <- procedure_store:list(Id)],
    Counts = lists:foldl(fun(S, Acc) -> maps:update_with(S, fun(N) -> N + 1 end, 1, Acc) end, #{}, Statuses),
    [{[{status, S}], N} || {S, N} <- lists:sort(maps:to_list(Counts))].

line(Name, [], V) -> [name(Name), " ", num(V), "\n"];
line(Name, Labels, V) ->
    [name(Name), "{", lists:join(",", [[atom_to_list(K), "=\"", esc(to_bin(Val)), "\""] || {K, Val} <- Labels]),
     "} ", num(V), "\n"].

name(N) when is_atom(N) -> atom_to_list(N);
name([N, Suffix]) -> [atom_to_list(N), Suffix].

num(V) when is_integer(V) -> integer_to_list(V);
num(V) when is_float(V) -> float_to_list(V, [short]).

le(V) when is_integer(V) -> integer_to_binary(V);
le(V) -> float_to_binary(V, [short]).

%% label values as binaries, sorted by name
labels(Labels) ->
    lists:sort([{K, to_bin(V)} || {K, V} <- Labels]).

to_bin(V) when is_binary(V) -> V;
to_bin(V) when is_atom(V) -> atom_to_binary(V);
to_bin(V) when is_integer(V) -> integer_to_binary(V);
to_bin(V) -> iolist_to_binary(io_lib:format("~0p", [V])).

esc(V) ->
    binary:replace(binary:replace(binary:replace(V, <<"\\">>, <<"\\\\">>, [global]),
                                  <<"\"">>, <<"\\\"">>, [global]),
                   <<"\n">>, <<"\\n">>, [global]).
