%% models.erl — which model, if any: the one question every model client asks.
%%
%% models:endpoint(Purpose, Context) answers for a call about to be made:
%%   {ok, #{base_url, api_key, model}}   call this endpoint
%%   {none, Why}                         there is no model: send nothing
%%                                       (chat then answers {error, {no_model,
%%                                       Why}}, which the pipeline's template
%%                                       path explains)
%%   default                             no product policy: the caller
%%                                       chooses as eAgent always has (model
%%                                       selection, local runtimes, VLLM_*)
%%
%% Purpose: chat (an instance's agent, a chat, a model call), embeddings, or
%% learn (agentlearn's own calls). Context: what the caller knows (instance,
%% task, need_tools, ...); a policy may use it or not.
%%
%% A product decides with the app env models / endpoint_policy: {M, F},
%% M:F(Purpose, Context) answering {ok, Endpoint} | {none, Why}. Without one,
%% endpoint/2 answers default and nothing changes. See
%% docs/design/model-endpoint.md.
-module(models).

-export([endpoint/2, policy/0, describe/0]).

-type purpose() :: chat | embeddings | learn.
-type endpoint() :: #{base_url := binary(), api_key := binary(), model := binary()}.
-export_type([purpose/0, endpoint/0]).

-spec endpoint(purpose(), map()) -> {ok, endpoint()} | {none, binary()} | default.
endpoint(Purpose, Context) when is_map(Context) ->
    case policy() of
        default -> default;
        {M, F} ->
            case catch M:F(Purpose, Context) of
                {ok, #{base_url := U, model := Mo} = E} when is_binary(U), is_binary(Mo) ->
                    {ok, E#{api_key => maps:get(api_key, E, <<"none">>)}};
                {none, Why} when is_binary(Why) -> {none, Why};
                Other ->
                    logger:warning("[models] the endpoint policy ~p:~p answered ~0p: no model", [M, F, Other]),
                    {none, <<"the model policy failed">>}
            end
    end.

%% The product's policy, or default (eAgent's own choice).
-spec policy() -> {module(), atom()} | default.
policy() ->
    case application:get_env(models, endpoint_policy) of
        {ok, {M, F}} when is_atom(M), is_atom(F) -> {M, F};
        _ -> default
    end.

%% For a status page: whether a product policy decides, and if so whether it
%% gives a model now (never the key).
-spec describe() -> map().
describe() ->
    case policy() of
        default -> #{policy => default};
        {M, _} ->
            case endpoint(chat, #{}) of
                {ok, #{base_url := U, model := Mo}} -> #{policy => M, configured => true, base_url => U, model => Mo};
                {none, Why} -> #{policy => M, configured => false, reason => Why}
            end
    end.
