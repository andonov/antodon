%% whoami_handler.erl — GET /api/v1/whoami: who the token is (the operator,
%% or a client team with its instance prefix), so pages can show what fits.
-module(whoami_handler).
-export([init/2]).

init(Req0, State) ->
    %% person: who decides (a person's token); may_decide: owner decisions
    Person = case nova_auth:person(Req0) of undefined -> null; X -> X end,
    Body = case nova_auth:client(Req0) of
        undefined -> #{role => operator, person => Person, may_decide => true};
        #{name := N, prefix := P} -> #{role => client, name => N, prefix => P, person => Person,
                                       may_decide => Person =/= null,
                                       %% this minute's requests and this hour's model calls
                                       limits => catch_map(fun() -> eagent_limits:usage(N) end)}
    end,
    Req = cowboy_req:reply(200, #{<<"content-type">> => <<"application/json">>,
                                  <<"cache-control">> => <<"no-store">>}, jsx:encode(Body), Req0),
    {ok, Req, State}.

catch_map(F) -> try F() catch _:_ -> #{} end.
