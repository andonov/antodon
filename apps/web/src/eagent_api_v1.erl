%% eagent_api_v1.erl — Cowboy middleware (before nova_auth): the versioned
%% API, /api/v1/..., on the same handlers as the earlier paths.
%%
%%   /api/v1/instances/...         /api/profiles/...
%%   /api/v1/devices/...           /api/devices/...
%%   /api/v1/knowledge/...         /api/knowledge/vector/...
%%   /api/v1/stats                 /api/eagents/stats
%%   /api/v1/alerts|monitor|approvals|runs|map|tools|examples|prove|run_code/...
%%                                 /api/eagents/...
%%   /api/v1/learning              /api/learning
%%   /api/v1/ncm/...               /api/ncm/...
%%   /api/v1/webhooks/...          /api/webhooks/...
%%   /api/v1/templates/...         /api/templates/...
%%   /api/v1/sandbox/examples/...  /api/v2/sandbox/examples/...
%%   /api/v1/cluster               /api/cluster
%%   /api/v1/health                /api/health
%%
%% The path is rewritten before auth, so scoping (nova_auth) and the
%% handlers see one set of paths. The spec: /api/v1/openapi.json
%% (priv/openapi.json). The earlier paths still work and answer with a
%% Deprecation header pointing at their /api/v1 path.
-module(eagent_api_v1).
-behaviour(cowboy_middleware).

-export([execute/2, internal/1, public/1]).

execute(#{path := Path} = Req, Env) ->
    case internal(Path) of
        {ok, Internal} ->
            {ok, Req#{path => Internal, eagent_api_path => Path}, Env};
        none ->
            case public(Path) of
                {ok, V1} ->
                    Req1 = cowboy_req:set_resp_header(<<"deprecation">>, <<"true">>, Req),
                    {ok, cowboy_req:set_resp_header(<<"link">>,
                             <<"<", V1/binary, ">; rel=\"successor-version\"">>, Req1), Env};
                none ->
                    {ok, Req, Env}
            end
    end.

%% The handlers' path for an /api/v1 path; none for anything else
%% (/api/v1/openapi.json is served as it is).
-spec internal(binary()) -> {ok, binary()} | none.
internal(<<"/api/v1/", Rest/binary>>) ->
    case binary:split(Rest, <<"/">>) of
        [<<"openapi.json">>] -> none;
        [Top | Tail] ->
            case to_internal(Top) of
                undefined -> none;
                Base -> {ok, join(Base, Tail)}
            end
    end;
internal(_) ->
    none.

%% The /api/v1 path for an earlier path; none when there is none.
-spec public(binary()) -> {ok, binary()} | none.
public(Path) ->
    case [{Old, New} || {New, Old} <- prefixes(), prefix(Path, Old)] of
        [{Old, New} | _] ->
            Tail = binary:part(Path, byte_size(Old), byte_size(Path) - byte_size(Old)),
            {ok, <<"/api/v1/", New/binary, Tail/binary>>};
        [] -> none
    end.

to_internal(Top) ->
    proplists:get_value(Top, prefixes()).

%% {v1 top-level segment, earlier path}; longest earlier paths first, so
%% public/1 picks /api/eagents/stats before /api/eagents.
prefixes() ->
    [{<<"knowledge">>, <<"/api/knowledge/vector">>},
     {<<"instances">>, <<"/api/profiles">>},
     {<<"devices">>,   <<"/api/devices">>},
     {<<"learning">>,  <<"/api/learning">>},
     {<<"webhooks">>,  <<"/api/webhooks">>},
     {<<"templates">>, <<"/api/templates">>},
     {<<"whoami">>,    <<"/api/whoami">>},
     {<<"callers">>,   <<"/api/callers">>},
     {<<"cluster">>,   <<"/api/cluster">>},
     {<<"public">>,    <<"/api/public">>},
     {<<"admin">>,     <<"/api/admin">>}] ++
    [{W, <<"/api/eagents/", W/binary>>}
     || W <- [<<"stats">>, <<"alerts">>, <<"monitor">>, <<"approvals">>,
              <<"runs">>, <<"map">>, <<"tools">>, <<"examples">>, <<"prove">>]] ++
    [{<<"health">>,    <<"/api/health">>}] ++
    %% the domains' own (eagent_ext v1_paths: the sandbox's, NCM's, the Averato network's,
    %% commerce's, a product's console)
    eagent_ext:v1_paths().

join(Base, [])     -> Base;
join(Base, [Tail]) -> <<Base/binary, "/", Tail/binary>>.

%% Path starts with Prefix as whole segments.
prefix(Path, Prefix) ->
    N = byte_size(Prefix),
    case Path of
        Prefix -> true;
        <<Prefix:N/binary, "/", _/binary>> -> true;
        _ -> false
    end.
