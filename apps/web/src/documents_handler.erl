%% documents_handler.erl — a domain's documents, kept whole with their
%% versions (eagent_docs), under the knowledge path, so a client token's
%% prefix (nova_auth), the cluster's routing by domain (eagent_cluster_route)
%% and /api/v1/knowledge/... apply as for the domain's chunks:
%%
%% GET    /api/knowledge/vector/:domain/docs[?tag=&title=]   the documents (no text)
%% GET    /api/knowledge/vector/:domain/docs?q=...[&k=&tag=]  search: words and meaning, one hit per document
%% POST   /api/knowledge/vector/:domain/docs
%%          JSON {"title", "text", "id"?, "format"?: "markdown"|"text", "tags"?, "metadata"?}   201
%%          or a file as the body (Markdown, text, .docx, .pdf: by Content-Type or ?name=),
%%          ?name=x200-manual.pdf[&id=&title=&tags=a,b]: its text, as a new document
%%          (or a new version of the one with that id)
%% GET    .../docs/:doc[?version=N][&section=Heading][&raw=true]   the text and its details
%% PUT    .../docs/:doc   JSON {"text", "base_version"?, "note"?, "title"?, "tags"?, "metadata"?}
%%                        or a file as the body: the whole text replaced
%% PATCH  .../docs/:doc   JSON {"op": "section"|"find_replace"|"append"|"replace", ...,
%%                              "base_version"?, "note"?, "title"?, "tags"?, "metadata"?}
%%                        (eagent_doc_edit); without op, only title, tags, metadata
%% DELETE .../docs/:doc
%% GET    .../docs/:doc/versions             [{version, at, by, note, size}], newest first
%% GET    .../docs/:doc/versions/:v          that version's text
%% POST   .../docs/:doc/restore  {"version"} an earlier version saved again as the newest
%% POST   .../docs/:doc/reindex              its chunks in the knowledge store made again
%%
%% base_version: the version the edit was made on; if the document has
%% changed since, 409 with current_version, and nothing is overwritten.
-module(documents_handler).
-export([init/2]).

-define(MAX_BYTES, 20 * 1024 * 1024).

init(Req0, State) ->
    Domain = cowboy_req:binding(domain, Req0),
    Doc = case cowboy_req:binding(doc, Req0) of
        undefined -> undefined;
        D -> case uri_string:percent_decode(D) of B when is_binary(B) -> B; _ -> D end
    end,
    Req = case client_domain(Domain, Req0) andalso vector_knowledge_store:valid_domain_name(Domain) of
        false -> reply(404, #{<<"error">> => <<"unknown domain">>, <<"domain">> => Domain}, Req0);
        true ->
            try handle(cowboy_req:method(Req0), Domain, Doc, cowboy_req:binding(action, Req0), Req0)
            catch throw:{reply, Status, Body, R} -> reply(Status, Body, R)
            end
    end,
    {ok, Req, State}.

%% -- the domain's documents ------------------------------------------------------

handle(<<"GET">>, Domain, undefined, undefined, Req) ->
    Qs = maps:from_list(cowboy_req:parse_qs(Req)),
    Filter = maps:from_list([{tag, T} || T <- [maps:get(<<"tag">>, Qs, undefined)], is_binary(T), T =/= <<>>] ++
                            [{title, T} || T <- [maps:get(<<"title">>, Qs, undefined)], is_binary(T), T =/= <<>>]),
    case maps:get(<<"q">>, Qs, <<>>) of
        Q when is_binary(Q), Q =/= <<>> ->
            K = min(50, max(1, int(maps:get(<<"k">>, Qs, <<"5">>), 5))),
            Hits = eagent_docs:search(Domain, Q, Filter#{k => K}),
            reply(200, #{<<"domain">> => Domain, <<"query">> => Q, <<"results">> => Hits,
                         <<"count">> => length(Hits)}, Req);
        _ ->
            Docs = [maps:remove(<<"versions">>, D) || D <- eagent_docs:list(Domain, Filter)],
            reply(200, #{<<"domain">> => Domain, <<"documents">> => Docs, <<"count">> => length(Docs)}, Req)
    end;
handle(<<"POST">>, Domain, undefined, undefined, Req0) ->
    {Body, Req} = read_all(Req0),
    case is_json(Req) of
        true ->
            M = decode(Body, Req),
            Doc = maps:from_list([{binary_to_existing_atom(K), V} || {K, V} <- maps:to_list(M),
                                  lists:member(K, [<<"id">>, <<"title">>, <<"text">>, <<"format">>, <<"tags">>, <<"metadata">>])]),
            result(201, eagent_docs:create(Domain, Doc, by(M, Req)), Req);
        false ->
            upload(Domain, undefined, Body, Req)
    end;

%% -- one document -------------------------------------------------------------------

handle(<<"GET">>, Domain, Id, undefined, Req) ->
    Qs = maps:from_list(cowboy_req:parse_qs(Req)),
    Got = case maps:get(<<"version">>, Qs, undefined) of
        undefined -> eagent_docs:get(Domain, Id);
        V -> eagent_docs:get(Domain, Id, int(V, 0))
    end,
    case Got of
        {ok, #{<<"text">> := T} = D} ->
            Text = case maps:get(<<"section">>, Qs, <<>>) of
                <<>> -> T;
                S -> case eagent_doc_edit:section(T, S) of
                         {ok, Sec} -> Sec;
                         {error, Why} -> throw({reply, 404, #{<<"error">> => Why}, Req})
                     end
            end,
            case maps:get(<<"raw">>, Qs, <<"false">>) of
                <<"true">> ->
                    Type = case maps:get(<<"format">>, D, <<"markdown">>) of
                        <<"markdown">> -> <<"text/markdown; charset=utf-8">>;
                        _ -> <<"text/plain; charset=utf-8">>
                    end,
                    cowboy_req:reply(200, #{<<"content-type">> => Type,
                                            <<"etag">> => etag(maps:get(<<"version">>, D))}, Text, Req);
                _ ->
                    reply(200, D#{<<"text">> => Text,
                                  <<"sections">> => [S || #{heading := S} <- eagent_doc_edit:sections(T)]}, Req)
            end;
        Err -> result(200, Err, Req)
    end;
handle(<<"PUT">>, Domain, Id, undefined, Req0) ->
    {Body, Req} = read_all(Req0),
    case is_json(Req) of
        true ->
            M = decode(Body, Req),
            Text = case maps:get(<<"text">>, M, undefined) of
                T when is_binary(T) -> T;
                _ -> throw({reply, 400, #{<<"error">> => <<"text is needed (or PATCH to change a part)">>}, Req})
            end,
            Change = (fields(M))#{op => <<"replace">>, text => Text},
            result(200, eagent_docs:update(Domain, Id, Change, opts(M, Req)), Req);
        false ->
            upload(Domain, Id, Body, Req)
    end;
handle(<<"PATCH">>, Domain, Id, undefined, Req0) ->
    {Body, Req} = read_all(Req0),
    M = decode(Body, Req),
    Edit = maps:from_list([{binary_to_existing_atom(K), V} || {K, V} <- maps:to_list(M),
                           lists:member(K, [<<"op">>, <<"section">>, <<"find">>, <<"replace">>, <<"text">>, <<"all">>])]),
    Change = case maps:is_key(op, Edit) of
        true -> maps:merge(fields(M), Edit);
        false -> fields(M)
    end,
    map_size(Change) =:= 0 andalso
        throw({reply, 400, #{<<"error">> => <<"nothing to change: op and its fields, or title, tags, metadata">>}, Req}),
    result(200, eagent_docs:update(Domain, Id, Change, opts(M, Req)), Req);
handle(<<"DELETE">>, Domain, Id, undefined, Req) ->
    case eagent_docs:delete(Domain, Id, by(#{}, Req)) of
        ok -> reply(200, #{<<"status">> => <<"deleted">>, <<"id">> => Id}, Req);
        Err -> result(200, Err, Req)
    end;
handle(<<"GET">>, Domain, Id, <<"versions">>, Req) ->
    case cowboy_req:binding(version, Req) of
        undefined -> case eagent_docs:versions(Domain, Id) of
                         {ok, L} -> reply(200, #{<<"id">> => Id, <<"versions">> => L}, Req);
                         Err -> result(200, Err, Req)
                     end;
        V -> result(200, eagent_docs:get(Domain, Id, int(V, 0)), Req)
    end;
handle(<<"POST">>, Domain, Id, <<"restore">>, Req0) ->
    {Body, Req} = read_all(Req0),
    M = decode(Body, Req),
    case maps:get(<<"version">>, M, undefined) of
        V when is_integer(V), V > 0 -> result(200, eagent_docs:restore(Domain, Id, V, by(M, Req)), Req);
        _ -> reply(400, #{<<"error">> => <<"version is needed">>}, Req)
    end;
handle(<<"POST">>, Domain, Id, <<"reindex">>, Req) ->
    case eagent_docs:get(Domain, Id) of
        {ok, _} -> reply(200, #{<<"id">> => Id, <<"index">> => eagent_docs:reindex(Domain, Id)}, Req);
        Err -> result(200, Err, Req)
    end;
handle(_, _, _, _, Req) ->
    reply(405, #{<<"error">> => <<"method not allowed">>}, Req).

%% -- helpers --------------------------------------------------------------------------

%% A file as the body: its text as a new document, or a new version of Id's.
upload(Domain, Id0, Body, Req) ->
    Qs = maps:from_list(cowboy_req:parse_qs(Req)),
    Name = case {maps:get(<<"name">>, Qs, undefined), Id0} of
        {N, _} when is_binary(N), N =/= <<>> -> filename:basename(N);
        {_, I} when is_binary(I) -> I;
        _ -> throw({reply, 400, #{<<"error">> => <<"name=<the file's name> is needed with a file">>}, Req})
    end,
    Id = case Id0 of undefined -> maps:get(<<"id">>, Qs, undefined); _ -> Id0 end,
    Doc = maps:from_list([{id, Id} || is_binary(Id)] ++
                         [{title, T} || T <- [maps:get(<<"title">>, Qs, undefined)], is_binary(T), T =/= <<>>] ++
                         [{tags, binary:split(T, <<",">>, [global, trim_all])}
                          || T <- [maps:get(<<"tags">>, Qs, undefined)], is_binary(T)] ++
                         [{by, by(#{}, Req)}]),
    case Id0 =/= undefined andalso eagent_docs:get(Domain, Id0) of
        {error, not_found} -> result(200, {error, not_found}, Req);
        _ ->
            Status = case Id0 of undefined -> 201; _ -> 200 end,
            result(Status, eagent_docs:import(Domain, Name, cowboy_req:header(<<"content-type">>, Req), Body, Doc), Req)
    end.

fields(M) ->
    maps:from_list([{binary_to_existing_atom(K), V} || {K, V} <- maps:to_list(M),
                    lists:member(K, [<<"title">>, <<"tags">>, <<"metadata">>])]).

opts(M, Req) ->
    maps:from_list([{base_version, V} || V <- [maps:get(<<"base_version">>, M, undefined)], is_integer(V)] ++
                   [{note, N} || N <- [maps:get(<<"note">>, M, undefined)], is_binary(N)] ++
                   [{by, by(M, Req)}]).

%% who: the person behind the token, else the name given, else the client or the operator
by(M, Req) ->
    case nova_auth:person(Req) of
        P when is_binary(P) -> P;
        _ ->
            case {maps:get(<<"by">>, M, undefined), nova_auth:client(Req)} of
                {B, _} when is_binary(B), B =/= <<>> -> B;
                {_, #{name := C}} -> <<"client:", C/binary>>;
                _ -> <<"operator">>
            end
    end.

result(Status, {ok, Doc}, Req) -> reply(Status, Doc, Req);
result(_, {error, not_found}, Req) -> reply(404, #{<<"error">> => <<"no such document">>}, Req);
result(_, {error, no_such_version}, Req) -> reply(404, #{<<"error">> => <<"that version is not kept">>}, Req);
result(_, {error, {exists, Id}}, Req) ->
    reply(409, #{<<"error">> => <<"a document with this id exists: PUT or PATCH it">>, <<"id">> => Id}, Req);
result(_, {error, {conflict, V}}, Req) ->
    reply(409, #{<<"error">> => <<"the document changed since base_version: read it again">>,
                 <<"current_version">> => V}, Req);
result(_, {error, {invalid, Why}}, Req) -> reply(400, #{<<"error">> => Why}, Req);
result(_, {error, Why}, Req) when is_binary(Why) -> reply(422, #{<<"error">> => Why}, Req);
result(_, {error, Why}, Req) -> reply(500, #{<<"error">> => iolist_to_binary(io_lib:format("~0p", [Why]))}, Req).

is_json(Req) ->
    case cowboy_req:header(<<"content-type">>, Req) of
        undefined -> false;
        CT -> binary:match(CT, <<"application/json">>) =/= nomatch
    end.

decode(<<>>, _Req) -> #{};
decode(Body, Req) ->
    case catch jsx:decode(Body, [return_maps]) of
        M when is_map(M) -> M;
        _ -> throw({reply, 400, #{<<"error">> => <<"invalid json">>}, Req})
    end.

read_all(Req) -> read_all(Req, <<>>).
read_all(Req0, Acc) ->
    case eagent_cluster_route:read_body(Req0) of
        {_, Data, Req1} when byte_size(Acc) + byte_size(Data) > ?MAX_BYTES ->
            throw({reply, 413, #{<<"error">> => <<"larger than 20 MB">>}, Req1});
        {ok, Data, Req1} -> {<<Acc/binary, Data/binary>>, Req1};
        {more, Data, Req1} -> read_all(Req1, <<Acc/binary, Data/binary>>)
    end.

int(B, Default) when is_binary(B) -> try binary_to_integer(B) catch _:_ -> Default end;
int(I, _) when is_integer(I) -> I;
int(_, Default) -> Default.

etag(V) -> <<"\"v", (integer_to_binary(V))/binary, "\"">>.

%% A client token (nova_auth) reaches only domains with its prefix.
client_domain(Domain, Req) ->
    case nova_auth:client(Req) of
        undefined -> true;
        #{prefix := P} -> byte_size(Domain) > byte_size(P) andalso binary:part(Domain, 0, byte_size(P)) =:= P
    end.

reply(Status, Body, Req) ->
    cowboy_req:reply(Status, #{<<"content-type">> => <<"application/json">>}, jsx:encode(Body), Req).
