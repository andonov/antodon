%% public_handler.erl — an instance's public chat: anyone may ask it, without
%% signing in, when its profile says {"public": {"enabled": true, ...}}.
%%
%%   GET  /api/public/:id                 its name, title, greeting, examples
%%   POST /api/public/:id/ask             {"message", "conversation"?} -> 202 {"job_id"}
%%   GET  /api/public/:id/jobs/:job       {"status", "reply"?, "path"?, "seconds"?}
%%   GET|POST|DELETE /api/public/:id/documents   its documents, when the profile's
%%                                        public.uploads is true: list; add
%%                                        {"name", "text"} (at most 2 MB of text);
%%                                        remove ?source=<name>
%%
%% What a public request may do is limited where it runs:
%%   - the agent offers it only the tools that read (agent_tools:public_safe/1),
%%     and refuses any other a model names;
%%   - nothing is learned from it (eagent_pipeline), and its conversation is
%%     its own (a thread named for the visitor's browser);
%%   - each visitor (its address) gets 20 requests a minute and 60 questions an
%%     hour by default (eagent_limits, as "public:<ip>"; AGENTS_CLIENT_LIMITS
%%     "public" changes them), a question at most ?MAX_QUESTION bytes;
%%   - the answer is only the reply: no tool results, traces or ids.
%% Anything else of an instance (its profile, metrics, documents, history)
%% stays behind the token or a sign-in.
-module(public_handler).
-export([init/2]).

-define(MAX_QUESTION, 2000).

init(Req0, State) ->
    Id = cowboy_req:binding(id, Req0),
    Req = case {cowboy_req:method(Req0), cowboy_req:binding(action, Req0), cowboy_req:binding(job, Req0)} of
        {<<"GET">>, undefined, _} -> info(Id, Req0);
        {<<"POST">>, <<"ask">>, _} -> ask(Id, Req0);
        {<<"GET">>, <<"jobs">>, Job} when is_binary(Job) -> job(Id, Job, Req0);
        {M, <<"documents">>, _} -> documents(M, Id, Req0);
        _ -> reply(404, #{error => <<"not found">>}, Req0)
    end,
    {ok, Req, State}.

public(Id) ->
    case catch device_profiles:get_profile(Id) of
        {ok, #{<<"public">> := #{<<"enabled">> := true} = Pub} = P} -> {ok, P, Pub};
        _ -> none
    end.

documents(Method, Id, Req0) ->
    case public(Id) of
        {ok, P, #{<<"uploads">> := true}} ->
            Domain = maps:get(<<"docs_domain">>, P, Id),
            case eagent_limits:take(visitor(Req0), requests) of
                {limited, Retry, _} -> limited(Retry, Req0);
                ok -> documents1(Method, Domain, Req0)
            end;
        _ -> reply(404, #{error => <<"documents can't be added here">>}, Req0)
    end.

documents1(<<"GET">>, Domain, Req) ->
    case catch vector_knowledge_store:sources(Domain) of
        {ok, L} -> reply(200, #{documents => L}, Req);
        _ -> reply(200, #{documents => []}, Req)
    end;
documents1(<<"POST">>, Domain, Req0) ->
    case read_all(Req0, <<>>, 2 * 1024 * 1024 + 4096) of
        {ok, Body, Req1} ->
            case catch jsx:decode(Body, [return_maps]) of
                #{<<"name">> := N, <<"text">> := T} when is_binary(N), N =/= <<>>, byte_size(N) =< 200,
                                                        is_binary(T), T =/= <<>> ->
                    %% the format from the name (kb_chunker: .md by its headings)
                    case vector_knowledge_store:ingest(Domain, N, T, #{}) of
                        {ok, R} -> reply(200, #{name => N, chunks => maps:get(chunks, R, 0)}, Req1);
                        {error, Why} -> reply(503, #{error => iolist_to_binary(io_lib:format("not added: ~0p", [Why]))}, Req1)
                    end;
                _ -> reply(400, #{error => <<"{\"name\": file name, \"text\": its text}">>}, Req1)
            end;
        too_big -> reply(413, #{error => <<"at most 2 MB of text">>}, Req0)
    end;
documents1(<<"DELETE">>, Domain, Req) ->
    case cowboy_req:match_qs([{source, [], undefined}], Req) of
        #{source := S} when is_binary(S) ->
            _ = catch vector_knowledge_store:delete_source(Domain, S),
            reply(200, #{removed => S}, Req);
        _ -> reply(400, #{error => <<"?source=<document name>">>}, Req)
    end;
documents1(_, _, Req) ->
    reply(405, #{error => <<"GET, POST or DELETE">>}, Req).

read_all(Req0, Acc, Max) ->
    case cowboy_req:read_body(Req0, #{length => 65536}) of
        {ok, B, Req} when byte_size(Acc) + byte_size(B) =< Max -> {ok, <<Acc/binary, B/binary>>, Req};
        {more, B, Req} when byte_size(Acc) + byte_size(B) =< Max -> read_all(Req, <<Acc/binary, B/binary>>, Max);
        _ -> too_big
    end.

info(Id, Req) ->
    case public(Id) of
        none -> reply(404, #{error => <<"no public chat here">>}, Req);
        {ok, P, Pub} ->
            reply(200, #{id => Id, name => maps:get(<<"name">>, P, Id),
                         title => maps:get(<<"title">>, Pub, maps:get(<<"name">>, P, Id)),
                         greeting => maps:get(<<"greeting">>, Pub, null),
                         examples => maps:get(<<"examples">>, Pub, []),
                         uploads => maps:get(<<"uploads">>, Pub, false)}, Req)
    end.

ask(Id, Req0) ->
    case public(Id) of
        none -> reply(404, #{error => <<"no public chat here">>}, Req0);
        {ok, _P, _Pub} ->
            Visitor = visitor(Req0),
            case eagent_limits:take(Visitor, requests) of
                {limited, Retry, _} -> limited(Retry, Req0);
                ok ->
                    case cowboy_req:read_body(Req0, #{length => 16384}) of
                        {ok, Body, Req1} ->
                            case catch jsx:decode(Body, [return_maps]) of
                                #{<<"message">> := M} = In when is_binary(M), M =/= <<>>, byte_size(M) =< ?MAX_QUESTION ->
                                    start(Id, M, conversation(In, Visitor), Visitor, Req1);
                                _ -> reply(400, #{error => <<"a question of 1 to 2000 characters, as {\"message\": ...}">>}, Req1)
                            end;
                        {more, _, Req1} -> reply(413, #{error => <<"too long">>}, Req1)
                    end
            end
    end.

start(Id, M, Conv, Visitor, Req) ->
    Run = fun() ->
              %% the model only when the fast path can't answer: counted then
              case eagent_chat:chat(Id, M, #{requester => <<"public">>, conversation => Conv,
                                              work => #{public => true}}) of
                  {ok, R} -> {ok, #{reply => maps:get(reply, R, null), path => maps:get(path, R, null),
                                    seconds => round(maps:get(duration_ms, R, 0) / 100) / 10}};
                  Err -> Err
              end
          end,
    case eagent_limits:take(Visitor, model_calls) of
        {limited, Retry, _} -> limited(Retry, Req);
        ok ->
            case eagent_jobs:start(Id, Visitor, Run, #{message => M}) of
                {ok, JobId} -> reply(202, #{job_id => JobId}, Req);
                {error, busy} -> limited(30, Req);
                {error, Why} -> reply(503, #{error => iolist_to_binary(io_lib:format("~0p", [Why]))}, Req)
            end
    end.

job(Id, Job, Req) ->
    case eagent_jobs:get(Id, visitor(Req), Job) of
        {ok, #{status := running}} -> reply(200, #{status => running}, Req);
        {ok, #{status := done, result := R}} -> reply(200, R#{status => done}, Req);
        {ok, #{status := S} = J} -> reply(200, #{status => S, error => error_text(maps:get(error, J, null))}, Req);
        _ -> reply(404, #{error => <<"no such question">>}, Req)
    end.

error_text(null) -> <<"the question could not be answered">>;
error_text(_) -> <<"the question could not be answered">>.

%% The visitor: the address it connects from. X-Forwarded-For counts only
%% when the connection comes from a proxy listed in EAGENT_TRUSTED_PROXIES
%% (comma-separated addresses), and then only as far as trusted proxies
%% wrote it: the right-most address that is not one of them. Anything to its
%% left was written by the client, so a client cannot choose its own
%% identity (and its own rate limits) by sending the header.
visitor(Req) ->
    {Addr, _} = cowboy_req:peer(Req),
    Peer = list_to_binary(inet:ntoa(Addr)),
    Trusted = [list_to_binary(string:trim(P)) || P <- string:split(os:getenv("EAGENT_TRUSTED_PROXIES", ""), ",", all),
                                                  string:trim(P) =/= ""],
    Ip = case {lists:member(Peer, Trusted), cowboy_req:header(<<"x-forwarded-for">>, Req)} of
        {true, Fwd} when is_binary(Fwd) ->
            Hops = [string:trim(H) || H <- binary:split(Fwd, <<",">>, [global])],
            case [H || H <- lists:reverse(Hops), H =/= <<>>, not lists:member(H, Trusted)] of
                [Client | _] -> Client;
                [] -> Peer
            end;
        _ -> Peer
    end,
    <<"public:", Ip/binary>>.

%% A conversation the visitor's browser names, kept apart from everyone else's.
conversation(In, Visitor) ->
    C = case maps:get(<<"conversation">>, In, <<>>) of
        B when is_binary(B), byte_size(B) =< 64 -> B;
        _ -> <<>>
    end,
    <<"public:", (binary:encode_hex(crypto:hash(sha256, <<Visitor/binary, C/binary>>), lowercase))/binary>>.

limited(Retry, Req) ->
    cowboy_req:reply(429, #{<<"content-type">> => <<"application/json">>, <<"retry-after">> => integer_to_binary(Retry)},
                     jsx:encode(#{error => <<"too many questions: wait a little">>, retry_after_s => Retry}), Req).

reply(Code, Body, Req) ->
    cowboy_req:reply(Code, #{<<"content-type">> => <<"application/json">>, <<"cache-control">> => <<"no-store">>},
                     jsx:encode(Body), Req).
