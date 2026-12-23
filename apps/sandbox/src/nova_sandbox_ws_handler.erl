%%% nova_sandbox_ws_handler.erl
%%% WebSocket at /ws/sandbox: the /sandbox page's code runs (sandbox_manager).
%%%
%%% Client -> server:
%%%   {type:"sandbox_info"}
%%%   {type:"sandbox_execute", agent_id?, lang, code, limits?, sandbox_id?, run_id?}
%%%   {type:"sandbox_create",  agent_id?, lang, limits?}
%%%   {type:"sandbox_destroy", sandbox_id}
%%%   {type:"sandbox_status",  sandbox_id}
%%%   {type:"sandbox_list"}
%%%   {type:"ping"}
%%%
%%% Server -> client:
%%%   {type:"sandbox_info",   info}            status, languages, limits
%%%   {type:"sandbox_result", run_id, status: ok|exit|timeout|error,
%%%                           exit_code, output, error, ms}
%%%   {type:"sandbox_kept",   sandbox_id}      answer to sandbox_create
%%%   {type:"sandbox_list",   sandboxes}
%%%   {type:"sandbox_status", status}
%%%   {type:"error",          message}
%%%   {type:"pong"}
%%%   and every run's events, as sandbox_manager sends them:
%%%   sandbox_created / _running / _done / _timeout / _destroyed.
%%%
%%% Behind nova_auth like every path (token cookie, SameSite=strict).
-module(nova_sandbox_ws_handler).
-behaviour(cowboy_websocket).

-export([init/2, websocket_init/1, websocket_handle/2,
         websocket_info/2, terminate/3]).

-define(MAX_CODE, 262144).

init(Req, Opts) ->
    case sandbox_examples_handler:sandbox_running() of
        true ->
            {cowboy_websocket, Req, #{},
             #{idle_timeout => 600_000, compress => true, max_frame_size => 1048576}};
        false ->
            Body = json(#{error => <<"the sandbox is not part of this release">>}),
            {ok, cowboy_req:reply(503, #{<<"content-type">> => <<"application/json">>}, Body, Req), Opts}
    end.

websocket_init_unsafe(State) ->
    sandbox_manager:register_subscriber(self()),
    {reply, {text, json(#{type => <<"sandbox_info">>, info => sandbox_manager:info()})}, State}.

websocket_handle_unsafe({text, Data}, State) ->
    case catch jsx:decode(Data, [return_maps]) of
        #{} = Msg -> dispatch(Msg, State);
        _ -> {reply, {text, err(<<"invalid_json">>)}, State}
    end;
websocket_handle_unsafe(_, State) -> {ok, State}.

dispatch(#{<<"type">> := <<"sandbox_info">>}, State) ->
    {reply, {text, json(#{type => <<"sandbox_info">>, info => sandbox_manager:info()})}, State};

dispatch(#{<<"type">> := <<"sandbox_execute">>, <<"lang">> := Lang, <<"code">> := Code} = Msg, State)
  when is_binary(Lang), is_binary(Code), byte_size(Code) =< ?MAX_CODE ->
    Self = self(),
    AgentId = agent(Msg),
    RunId = maps:get(<<"run_id">>, Msg, null),
    Opts = opts(Msg),
    spawn(fun() ->
        T0 = erlang:monotonic_time(millisecond),
        R = sandbox_manager:execute(AgentId, Lang, Code, Opts),
        Ms = erlang:monotonic_time(millisecond) - T0,
        Base = #{type => <<"sandbox_result">>, run_id => RunId, ms => Ms},
        Self ! {ws_send, json(maps:merge(Base, result(R)))}
    end),
    {ok, State};
dispatch(#{<<"type">> := <<"sandbox_execute">>}, State) ->
    {reply, {text, err(<<"sandbox_execute needs lang and code (at most 256 KB)">>)}, State};

dispatch(#{<<"type">> := <<"sandbox_create">>, <<"lang">> := Lang} = Msg, State) when is_binary(Lang) ->
    case sandbox_manager:create(agent(Msg), Lang, opts(Msg)) of
        {ok, SbId} -> {reply, {text, json(#{type => <<"sandbox_kept">>, sandbox_id => SbId})}, State};
        {error, R} -> {reply, {text, err(R)}, State}
    end;

dispatch(#{<<"type">> := <<"sandbox_destroy">>, <<"sandbox_id">> := SbId}, State) when is_binary(SbId) ->
    sandbox_manager:destroy(SbId),
    {ok, State};

dispatch(#{<<"type">> := <<"sandbox_status">>, <<"sandbox_id">> := SbId}, State) when is_binary(SbId) ->
    Reply = case sandbox_manager:get_status(SbId) of
        {ok, S} -> #{type => <<"sandbox_status">>, status => S};
        {error, _} -> #{type => <<"error">>, message => <<"not found">>}
    end,
    {reply, {text, json(Reply)}, State};

dispatch(#{<<"type">> := <<"sandbox_list">>}, State) ->
    {reply, {text, json(#{type => <<"sandbox_list">>, sandboxes => sandbox_manager:list()})}, State};

dispatch(#{<<"type">> := <<"ping">>}, State) ->
    {reply, {text, json(#{type => <<"pong">>})}, State};

dispatch(_Other, State) ->
    {ok, State}.

%% Server-push events from sandbox_manager
websocket_info_unsafe({sandbox_event, Encoded}, State) ->
    {reply, {text, Encoded}, State};
websocket_info_unsafe({ws_send, Encoded}, State) ->
    {reply, {text, Encoded}, State};
websocket_info_unsafe(_, State) -> {ok, State}.

terminate(_Reason, _Req, _State) ->
    catch sandbox_manager:unregister_subscriber(self()),
    ok.

%% -- Internal ---------------------------------------------------------------

result({ok, Out}) -> #{status => <<"ok">>, exit_code => 0, output => Out};
result({exit, N, Out}) -> #{status => <<"exit">>, exit_code => N, output => Out};
result({error, timeout}) -> #{status => <<"timeout">>, error => <<"wall-time limit reached">>};
result({error, R}) -> #{status => <<"error">>, error => to_bin(R)}.

agent(Msg) ->
    case maps:get(<<"agent_id">>, Msg, <<>>) of
        A when is_binary(A), A =/= <<>>, byte_size(A) =< 128 -> A;
        _ -> <<"dashboard">>
    end.

%% Limits as sent (sandbox_manager keeps the known ones, capped), and the
%% persistent sandbox to run in.
opts(Msg) ->
    O = case maps:get(<<"limits">>, Msg, #{}) of
        #{} = L -> #{limits => L};
        _ -> #{}
    end,
    case maps:get(<<"sandbox_id">>, Msg, null) of
        Id when is_binary(Id) -> O#{sandbox_id => Id};
        _ -> O
    end.

json(M) -> jsx:encode(M).

err(Msg) -> json(#{type => <<"error">>, message => to_bin(Msg)}).

to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A)   -> atom_to_binary(A, utf8);
to_bin(T)                   -> iolist_to_binary(io_lib:format("~0p", [T])).

%% Frames to the client go through secret_redact (no credential leaves).
websocket_init(State) -> secret_redact:ws(websocket_init_unsafe(State)).
websocket_handle(Frame, State) -> secret_redact:ws(websocket_handle_unsafe(Frame, State)).
websocket_info(Info, State) -> secret_redact:ws(websocket_info_unsafe(Info, State)).
