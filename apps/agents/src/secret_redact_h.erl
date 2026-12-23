%% secret_redact_h.erl
%% Cowboy stream handler: secret_redact over every response body (whole
%% responses and streamed chunks), whatever handler built it, with
%% content-length corrected. Goes after cowboy_compress_h and before
%% cowboy_stream_h, so it sees bodies before compression:
%%   stream_handlers => [cowboy_compress_h, secret_redact_h, cowboy_stream_h]
%% A secret split across two streamed chunks is not caught.
-module(secret_redact_h).
-behaviour(cowboy_stream).

-export([init/3, data/4, info/3, terminate/3, early_error/5]).

init(StreamID, Req, Opts) ->
    {Commands, Next} = cowboy_stream:init(StreamID, Req, Opts),
    {commands(Commands), Next}.

data(StreamID, IsFin, Data, Next0) ->
    {Commands, Next} = cowboy_stream:data(StreamID, IsFin, Data, Next0),
    {commands(Commands), Next}.

info(StreamID, Info, Next0) ->
    {Commands, Next} = cowboy_stream:info(StreamID, Info, Next0),
    {commands(Commands), Next}.

terminate(StreamID, Reason, Next) ->
    cowboy_stream:terminate(StreamID, Reason, Next).

early_error(StreamID, Reason, PartialReq, Resp, Opts) ->
    cowboy_stream:early_error(StreamID, Reason, PartialReq, Resp, Opts).

%% -- Internal -----------------------------------------------------------------

commands(Commands) -> [command(C) || C <- Commands].

command({response, Status, Headers, Body}) when is_binary(Body); is_list(Body) ->
    Clean = secret_redact:redact(Body),
    {response, Status, fix_length(Headers, Clean), Clean};
command({data, IsFin, Data}) when is_binary(Data); is_list(Data) ->
    {data, IsFin, secret_redact:redact(Data)};
command(Other) ->
    Other.

fix_length(#{<<"content-length">> := _} = Headers, Body) ->
    Headers#{<<"content-length">> => integer_to_binary(byte_size(Body))};
fix_length(Headers, _Body) ->
    Headers.
