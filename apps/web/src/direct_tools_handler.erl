%% direct_tools_handler.erl — two of the instances' tools, for a person at
%% the operator's level, without an instance or a model (the eagent prompt's
%% /prove and /run):
%%
%%   POST /api/v1/prove     {"statement", "lemmas"?: [...], "counterexample"?: bool}
%%        → formal_check's verdict for a statement (lean-check's proof search);
%%          503 when no lean-check is configured
%%   POST /api/v1/run_code  {"language", "code"}
%%        → run_code's result: exit_status, output, ms (eagent's sandbox, its
%%          default limits)
%%
%% Client tokens never reach them (nova_auth:client_allowed/3).
-module(direct_tools_handler).
-export([init/2]).

-define(MAX_BODY, 128 * 1024).

init(Req0, What) ->
    case cowboy_req:method(Req0) of
        <<"POST">> ->
            case cowboy_req:read_body(Req0, #{length => ?MAX_BODY}) of
                {ok, Body, Req1} ->
                    case catch jsx:decode(Body, [return_maps]) of
                        In when is_map(In) -> run(What, In, Req1);
                        _ -> reply(400, #{error => <<"expected a JSON object">>}, Req1)
                    end;
                {more, _, Req1} -> reply(413, #{error => <<"body too large">>}, Req1)
            end;
        _ -> reply(405, #{error => <<"POST only">>}, Req0)
    end.

run(prove, In, Req) ->
    case eagent_formal:configured() of
        false -> reply(503, #{error => <<"no lean-check configured (EAGENT_LEAN_CHECK_URL)">>}, Req);
        true -> answer(eagent_formal:tool(maps:with([<<"statement">>, <<"lemmas">>, <<"counterexample">>], In)), Req)
    end;
run(run_code, In, Req) ->
    put(eagent_agent_id, <<"direct">>),
    %% the sandbox's tool (eagent_ext_sandbox), when the release has it
    case eagent_ext:tool(run_code) of
        {_, {M, F}} -> answer(M:F(run_code, maps:with([<<"language">>, <<"code">>], In)), Req);
        none -> answer({error, <<"the sandbox is not in this release">>}, Req)
    end.

answer({ok, Out}, Req) -> reply(200, Out, Req);
answer({error, Msg}, Req) -> reply(400, #{error => Msg}, Req).

reply(Code, Body, Req0) ->
    Req = cowboy_req:reply(Code, #{<<"content-type">> => <<"application/json">>,
                                   <<"cache-control">> => <<"no-store">>}, jsx:encode(Body), Req0),
    {ok, Req, undefined}.
