%%% fake_embeddings_server.erl — test helper: a local OpenAI-compatible
%%% POST /v1/embeddings on 127.0.0.1 with deterministic vectors (one
%%% dimension per keyword), plus a request log for assertions.
-module(fake_embeddings_server).

-export([start/0, stop/0, base_url/0, requests/0, embed/1]).
-export([init/2]).

-define(KEYWORDS, [<<"pressure">>, <<"temperature">>, <<"firmware">>, <<"reset">>,
                   <<"valve">>, <<"pump">>, <<"network">>, <<"error">>]).
-define(LOG, fake_embeddings_log).

start() ->
    {ok, _} = application:ensure_all_started(cowboy),
    {ok, _} = application:ensure_all_started(inets),
    catch ets:delete(?LOG),
    ets:new(?LOG, [named_table, public, bag]),
    Dispatch = cowboy_router:compile([{'_', [{"/v1/embeddings", ?MODULE, []}]}]),
    {ok, _} = cowboy:start_clear(?MODULE, #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
                                 #{env => #{dispatch => Dispatch}}),
    ok.

stop() ->
    cowboy:stop_listener(?MODULE),
    catch ets:delete(?LOG),
    ok.

base_url() ->
    "http://127.0.0.1:" ++ integer_to_list(ranch:get_port(?MODULE)) ++ "/v1".

%% [#{auth => binary() | undefined, model => binary(), inputs => [binary()]}]
requests() ->
    [R || {req, R} <- ets:tab2list(?LOG)].

init(Req0, State) ->
    {ok, Body, Req1} = cowboy_req:read_body(Req0),
    #{<<"model">> := Model, <<"input">> := Inputs} = jsx:decode(Body, [return_maps]),
    ets:insert(?LOG, {req, #{auth => cowboy_req:header(<<"authorization">>, Req1),
                             model => Model, inputs => Inputs}}),
    %% Deliberately reversed: clients must order by "index"
    Data = lists:reverse([#{<<"object">> => <<"embedding">>, <<"index">> => I,
                            <<"embedding">> => embed(T)}
                          || {I, T} <- lists:zip(lists:seq(0, length(Inputs) - 1), Inputs)]),
    Req = cowboy_req:reply(200, #{<<"content-type">> => <<"application/json">>},
                           jsx:encode(#{<<"object">> => <<"list">>, <<"data">> => Data,
                                        <<"model">> => Model}), Req1),
    {ok, Req, State}.

%% Word-prefix keyword counts plus a constant, so no vector is all zeros.
embed(Text) ->
    Words = binary:split(string:lowercase(Text), [<<" ">>, <<",">>, <<".">>, <<":">>, <<"\n">>, <<">">>],
                         [global, trim_all]),
    [0.01 + length([W || W <- Words, binary:longest_common_prefix([W, K]) >= 5])
     || K <- ?KEYWORDS].
