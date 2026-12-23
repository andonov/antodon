%% vector_kb_handler.erl
%%
%% Cowboy handler exposing the vector knowledge store over HTTP.
%%
%% POST /api/knowledge/vector/index
%%   Body: {"domain":"agents","id":"doc1","text":"...","metadata":{}}
%%
%% POST /api/knowledge/vector/ingest      whole document → chunks
%%   JSON: {"domain":"pump_x200","source":"x200-manual.md","text":"...",
%%          "format":"markdown"|"text", "chunk_size":1500, "overlap":200,
%%          "metadata":{...}}
%%   or raw file body: ?domain=pump_x200&source=x200-manual.md[&format=..]
%%   Re-ingesting a source replaces its earlier chunks.
%%
%% POST /api/knowledge/vector/search
%%   Body: {"domain":"agents","query":"...","k":5}
%%
%% GET  /api/knowledge/vector/domains
%%
%% GET  /api/knowledge/vector/:domain/stats
%% GET  /api/knowledge/vector/:domain/sources   [{source, chunks}]
%%
%% DELETE /api/knowledge/vector/:domain/:id
%% DELETE /api/knowledge/vector/:domain?source=x200-manual.md
%%
%% Domain names: index/ingest may create one ([a-z0-9][a-z0-9_-]{0,63});
%% every other call needs an existing domain (404 otherwise).
%%
-module(vector_kb_handler).
-export([init/2]).

-define(MAX_INGEST_BYTES, 20 * 1024 * 1024).

init(Req0, State) ->
    Method = cowboy_req:method(Req0),
    Path   = cowboy_req:path(Req0),
    Req    = case binary:split(Path, <<"/">>, [global]) of
        [<<>>, <<"api">>, <<"knowledge">>, <<"vector">>, Domain, <<"triples">> | Rest] -> triples(Method, Domain, Rest, Req0);
        _ -> handle(Method, Path, Req0)
    end,
    {ok, Req, State}.

%% -- a domain's knowledge triples (eagent_triples) --------------------------
%% GET  .../:domain/triples[?entity=]   the triples, or those naming an entity
%% POST .../:domain/triples             {"subject", "predicate", "object"}
%% POST .../:domain/triples/extract     the domain's documents, extracted again
%% DELETE .../:domain/triples/:id
triples(Method, Domain, Rest, Req0) ->
    case client_domain(Domain, Req0) andalso vector_knowledge_store:valid_domain_name(Domain) of
        false -> json_reply(404, #{<<"error">> => <<"unknown domain">>, <<"domain">> => Domain}, Req0);
        true -> triples1(Method, Domain, Rest, Req0)
    end.

triples1(<<"GET">>, Domain, [], Req) ->
    Entity = proplists:get_value(<<"entity">>, cowboy_req:parse_qs(Req)),
    json_reply(200, #{<<"domain">> => Domain, <<"triples">> => eagent_triples:list(Domain, Entity),
                      <<"extracting">> => catch_int(fun eagent_triples:pending/0)}, Req);
triples1(<<"POST">>, Domain, [], Req0) ->
    {ok, Body, Req} = eagent_cluster_route:read_body(Req0),
    case catch jsx:decode(Body, [return_maps]) of
        #{<<"subject">> := S, <<"predicate">> := P, <<"object">> := O} ->
            case eagent_triples:add(Domain, S, P, O, #{source => <<"manual">>, from => manual}) of
                {ok, Id} -> json_reply(201, #{<<"id">> => Id}, Req);
                {error, Why} -> json_reply(400, #{<<"error">> => Why}, Req)
            end;
        _ -> json_reply(400, #{<<"error">> => <<"expected {\"subject\", \"predicate\", \"object\"}">>}, Req)
    end;
triples1(<<"POST">>, Domain, [<<"extract">>], Req) ->
    with_existing_domain(Domain, Req, fun() ->
        Docs = vector_knowledge_store:source_texts(Domain),
        [begin _ = eagent_triples:delete_source(Domain, S), eagent_triples:extract(Domain, S, T) end || {S, T} <- Docs],
        json_reply(202, #{<<"domain">> => Domain, <<"documents">> => length(Docs),
                          <<"extracting">> => catch_int(fun eagent_triples:pending/0)}, Req)
    end);
triples1(<<"DELETE">>, Domain, [Id], Req) ->
    ok = eagent_triples:delete(Domain, Id),
    json_reply(200, #{<<"status">> => <<"deleted">>}, Req);
triples1(_, _, _, Req) ->
    json_reply(405, #{<<"error">> => <<"method not allowed">>}, Req).

catch_int(F) -> try F() of N when is_integer(N) -> N; _ -> 0 catch _:_ -> 0 end.

%% -- POST /api/knowledge/vector/index -------------------------------------
handle(<<"POST">>, <<"/api/knowledge/vector/index">>, Req0) ->
    {ok, Body, _Req1} = eagent_cluster_route:read_body(Req0),
    case catch jsx:decode(Body, [return_maps]) of
        Map when is_map(Map) ->
            Domain   = maps:get(<<"domain">>, Map, <<"default">>),
            DocId    = maps:get(<<"id">>,       Map),
            Text     = maps:get(<<"text">>,     Map),
            Meta     = maps:get(<<"metadata">>, Map, #{}),
            with_new_domain(Domain, Req0, fun() ->
                case vector_knowledge_store:index_document(Domain, DocId, Text, Meta) of
                    ok ->
                        json_reply(200, #{<<"status">> => <<"indexed">>,
                                         <<"id">>     => DocId}, Req0);
                    {error, Reason} ->
                        error_reply(Reason, Req0)
                end
            end);
        _ ->
            json_reply(400, #{<<"error">> => <<"invalid json">>}, Req0)
    end;

%% -- POST /api/knowledge/vector/ingest ------------------------------------
handle(<<"POST">>, <<"/api/knowledge/vector/ingest">>, Req0) ->
    case read_full_body(Req0, <<>>) of
        {too_large, Req1} ->
            json_reply(413, #{<<"error">> => <<"document too large">>,
                              <<"max_bytes">> => ?MAX_INGEST_BYTES}, Req1);
        {ok, Body, Req1} ->
            case ingest_request(Body, Req1) of
                {ok, Domain, Source, Text, Opts} ->
                    with_new_domain(Domain, Req1, fun() ->
                        case vector_knowledge_store:ingest(Domain, Source, Text, Opts) of
                            {ok, #{chunks := N, replaced := R}} ->
                                json_reply(200, #{<<"status">> => <<"ingested">>,
                                                  <<"domain">> => Domain,
                                                  <<"source">> => Source,
                                                  <<"chunks">> => N,
                                                  <<"replaced">> => R}, Req1);
                            {error, Reason} ->
                                error_reply(Reason, Req1)
                        end
                    end);
                {error, Msg} ->
                    json_reply(400, #{<<"error">> => Msg}, Req1)
            end
    end;

%% -- POST /api/knowledge/vector/search ------------------------------------
handle(<<"POST">>, <<"/api/knowledge/vector/search">>, Req0) ->
    {ok, Body, _Req1} = eagent_cluster_route:read_body(Req0),
    case catch jsx:decode(Body, [return_maps]) of
        Map when is_map(Map) ->
            Domain = maps:get(<<"domain">>, Map, <<"default">>),
            Query  = maps:get(<<"query">>, Map),
            K      = maps:get(<<"k">>,     Map, 5),
            with_existing_domain(Domain, Req0, fun() ->
                case vector_knowledge_store:search(Domain, Query, K) of
                    {ok, Results} ->
                        Encoded = [#{<<"score">>    => Score,
                                     <<"id">>       => Id,
                                     <<"metadata">> => Meta}
                                   || {Score, Id, Meta} <- Results],
                        json_reply(200, #{<<"results">> => Encoded,
                                         <<"count">>   => length(Encoded)}, Req0);
                    {error, Reason} ->
                        error_reply(Reason, Req0)
                end
            end);
        _ ->
            json_reply(400, #{<<"error">> => <<"invalid json">>}, Req0)
    end;

%% -- GET /api/knowledge/vector/domains ------------------------------------
handle(<<"GET">>, <<"/api/knowledge/vector/domains">>, Req) ->
    Domains = [erlang:atom_to_binary(D, utf8)
               || D <- lists:usort(vector_knowledge_store:list_domains() ++         %% every node's
                                   lists:append([L || {_, L} <- eagent_cluster:on_peers(vector_knowledge_store,
                                                                                        list_domains, []), is_list(L)]))],
    json_reply(200, #{<<"domains">> => Domains}, Req);

%% -- GET /api/knowledge/vector/:domain/stats ------------------------------
handle(<<"GET">>, Path, Req) ->
    case binary:split(Path, <<"/">>, [global]) of
        [<<>>, <<"api">>, <<"knowledge">>, <<"vector">>, Domain, <<"stats">>] ->
            with_existing_domain(Domain, Req, fun() ->
                case vector_knowledge_store:store_stats(Domain) of
                    {ok, Stats} -> json_reply(200, Stats, Req);
                    {error, R}  -> json_reply(500, #{<<"error">> => fmt(R)}, Req)
                end
            end);
        %% the domain's documents: each source with its number of chunks (the web interface's documents panel)
        [<<>>, <<"api">>, <<"knowledge">>, <<"vector">>, Domain, <<"sources">>] ->
            with_existing_domain(Domain, Req, fun() ->
                case vector_knowledge_store:sources(Domain) of
                    {ok, L} -> json_reply(200, #{<<"domain">> => Domain, <<"sources">> => L}, Req);
                    {error, R} -> json_reply(500, #{<<"error">> => fmt(R)}, Req)
                end
            end);
        _ ->
            json_reply(404, #{<<"error">> => <<"not found">>}, Req)
    end;

%% -- DELETE /api/knowledge/vector/:domain/:id, /:domain?source=, /:domain?all=true
handle(<<"DELETE">>, Path, Req) ->
    case binary:split(Path, <<"/">>, [global]) of
        [<<>>, <<"api">>, <<"knowledge">>, <<"vector">>, Domain, DocId0] ->
            %% the id as the client wrote it: a chunk's id has a '#' (%23 in a URL)
            DocId = case uri_string:percent_decode(DocId0) of D when is_binary(D) -> D; _ -> DocId0 end,
            with_existing_domain(Domain, Req, fun() ->
                case vector_knowledge_store:delete_document(Domain, DocId) of
                    ok         -> json_reply(200, #{<<"status">> => <<"deleted">>}, Req);
                    {error, R} -> json_reply(500, #{<<"error">> => fmt(R)}, Req)
                end
            end);
        [<<>>, <<"api">>, <<"knowledge">>, <<"vector">>, Domain] ->
            Qs = cowboy_req:parse_qs(Req),
            case {proplists:get_value(<<"source">>, Qs), proplists:get_value(<<"all">>, Qs)} of
                {_, <<"true">>} ->
                    %% the whole domain: its entries and its files
                    with_existing_domain(Domain, Req, fun() ->
                        ok = vector_knowledge_store:delete_domain(Domain),
                        json_reply(200, #{<<"status">> => <<"deleted">>, <<"domain">> => Domain}, Req)
                    end);
                {Source, _} when is_binary(Source), Source =/= <<>> ->
                    with_existing_domain(Domain, Req, fun() ->
                        {ok, N} = vector_knowledge_store:delete_source(Domain, Source),
                        json_reply(200, #{<<"status">> => <<"deleted">>,
                                          <<"source">> => Source, <<"chunks">> => N}, Req)
                    end);
                _ ->
                    json_reply(400, #{<<"error">> => <<"source=<a source> or all=true required">>}, Req)
            end;
        _ ->
            json_reply(404, #{<<"error">> => <<"not found">>}, Req)
    end;

handle(_, _, Req) ->
    json_reply(405, #{<<"error">> => <<"method not allowed">>}, Req).

%%=============================================================================

%% JSON body, or a raw document with domain/source/format in the query string.
ingest_request(Body, Req) ->
    Qs = maps:from_list(cowboy_req:parse_qs(Req)),
    IsJson = case cowboy_req:header(<<"content-type">>, Req) of
        undefined -> false;
        CT        -> binary:match(CT, <<"application/json">>) =/= nomatch
    end,
    Params = case IsJson of
        true ->
            case catch jsx:decode(Body, [return_maps]) of
                M when is_map(M) -> {ok, M};
                _                -> {error, <<"invalid json">>}
            end;
        false ->
            {ok, Qs#{<<"text">> => Body}}
    end,
    case Params of
        {error, _} = E -> E;
        {ok, P} ->
            Domain = maps:get(<<"domain">>, P, undefined),
            Source = maps:get(<<"source">>, P, undefined),
            Text   = maps:get(<<"text">>,   P, undefined),
            if
                not is_binary(Domain) -> {error, <<"domain required">>};
                not is_binary(Source); Source =:= <<>> -> {error, <<"source required">>};
                not is_binary(Text) -> {error, <<"text required">>};
                true ->
                    case ingest_opts(P) of
                        {ok, Opts} -> {ok, Domain, Source, Text, Opts};
                        {error, _} = E -> E
                    end
            end
    end.

ingest_opts(P) ->
    try
        Opts0 = #{metadata => case maps:get(<<"metadata">>, P, #{}) of
                                  M when is_map(M) -> M;
                                  _ -> throw(<<"metadata must be an object">>)
                              end},
        Opts1 = case maps:get(<<"format">>, P, undefined) of
            undefined      -> Opts0;
            <<"markdown">> -> Opts0#{format => markdown};
            <<"text">>     -> Opts0#{format => text};
            _              -> throw(<<"format must be markdown or text">>)
        end,
        Opts2 = int_opt(chunk_size, <<"chunk_size">>, P, Opts1),
        {ok, int_opt(overlap, <<"overlap">>, P, Opts2)}
    catch throw:Msg -> {error, Msg}
    end.

int_opt(Key, Name, P, Opts) ->
    case maps:get(Name, P, undefined) of
        undefined -> Opts;
        N when is_integer(N), N >= 0 -> Opts#{Key => N};
        B when is_binary(B) ->
            try binary_to_integer(B) of
                N when N >= 0 -> Opts#{Key => N};
                _ -> throw(<<Name/binary, " must be a non-negative integer">>)
            catch error:badarg -> throw(<<Name/binary, " must be a non-negative integer">>)
            end;
        _ -> throw(<<Name/binary, " must be a non-negative integer">>)
    end.

read_full_body(Req0, Acc) ->
    case eagent_cluster_route:read_body(Req0) of
        {Status, Data, Req1} when byte_size(Acc) + byte_size(Data) > ?MAX_INGEST_BYTES ->
            _ = Status,
            {too_large, Req1};
        {ok, Data, Req1}   -> {ok, <<Acc/binary, Data/binary>>, Req1};
        {more, Data, Req1} -> read_full_body(Req1, <<Acc/binary, Data/binary>>)
    end.

%% A client token (nova_auth) reaches only domains with its prefix.
with_new_domain(Domain, Req, Fun) when is_binary(Domain) ->
    case client_domain(Domain, Req) andalso vector_knowledge_store:valid_domain_name(Domain) of
        true  -> Fun();
        false -> json_reply(400, #{<<"error">> =>
                     <<"invalid domain name: use a-z, 0-9, _ and -, at most 64 characters">>}, Req)
    end;
with_new_domain(_, Req, _) ->
    json_reply(400, #{<<"error">> => <<"domain required">>}, Req).

with_existing_domain(Domain, Req, Fun) when is_binary(Domain) ->
    case client_domain(Domain, Req) andalso vector_knowledge_store:domain_exists(Domain) of
        true  -> Fun();
        false -> json_reply(404, #{<<"error">> => <<"unknown domain">>, <<"domain">> => Domain}, Req)
    end;
with_existing_domain(_, Req, _) ->
    json_reply(400, #{<<"error">> => <<"domain required">>}, Req).

client_domain(Domain, Req) ->
    case nova_auth:client(Req) of
        undefined -> true;
        #{prefix := P} -> byte_size(Domain) > byte_size(P) andalso binary:part(Domain, 0, byte_size(P)) =:= P
    end.

%% Embeddings problems are configuration, not server bugs: say what to fix.
error_reply({embeddings_not_configured, What}, Req) ->
    json_reply(503, #{<<"error">> => <<"embeddings not configured">>,
                      <<"missing">> => fmt(What),
                      <<"hint">> => <<"set EMBEDDINGS_BASE_URL and EMBEDDINGS_MODEL to a local OpenAI-compatible endpoint">>}, Req);
error_reply({non_local_endpoint, Host}, Req) ->
    json_reply(503, #{<<"error">> => <<"embeddings endpoint is not local">>,
                      <<"host">> => fmt(Host)}, Req);
error_reply({embeddings_unreachable, R}, Req) ->
    json_reply(503, #{<<"error">> => <<"embeddings endpoint unreachable">>,
                      <<"detail">> => fmt(R)}, Req);
error_reply(Reason, Req) ->
    json_reply(500, #{<<"error">> => fmt(Reason)}, Req).

json_reply(Status, Body, Req) ->
    cowboy_req:reply(Status,
        #{<<"content-type">> => <<"application/json">>},
        jsx:encode(Body), Req).

fmt(T) when is_binary(T) -> T;
fmt(T) when is_atom(T)   -> erlang:atom_to_binary(T, utf8);
fmt(T) -> list_to_binary(io_lib:format("~p", [T])).
