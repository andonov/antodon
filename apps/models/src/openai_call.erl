%% openai_call.erl
%% gen_server:call for the model clients (openai_chat, openai_responses,
%% openai_embeddings, openai_completions). Their requests carry options such
%% as the endpoint's API key; a plain call that fails exits with the whole
%% request in its reason, and callers that catch it and report it (an HTTP
%% handler formatting {'EXIT', Why}) hand the key to whoever asked. Here a
%% crashed, stopped or slow client is {error, {client_failed, Reason}}, the
%% reason without the request and without stack frames, which can hold the
%% client's state.
-module(openai_call).

-export([call/3, strip/1]).

-spec call(atom() | pid(), term(), timeout()) -> term().
call(Server, Request, Timeout) ->
    try
        gen_server:call(Server, Request, Timeout)
    catch
        exit:{Reason, {gen_server, call, _}} -> {error, {client_failed, strip(Reason)}};
        exit:Reason                         -> {error, {client_failed, strip(Reason)}}
    end.

%% {Reason, Stacktrace} -> Reason; anything else as it is.
-spec strip(term()) -> term().
strip({Reason, [{M, F, A, _Loc} | _]}) when is_atom(M), is_atom(F), (is_integer(A) orelse is_list(A)) ->
    Reason;
strip(Reason) ->
    Reason.
