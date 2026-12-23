%% averato_handler.erl — an instance as a chat in the Averato Messenger: the
%% provider API the messenger calls from the owner's phone (eagent_averato
%% keeps the keys and conversations).
%%
%%   GET  /averato-agent/v1/agents/:agent             the agent (the key checked)
%%   POST /averato-agent/v1/agents/:agent/messages    a message for the agent
%%   GET  /averato-agent/v1/agents/:agent/messages?conversation=&cursor=
%%                                                     the replies after cursor
%%   OPTIONS on each                                   the browser's preflight
%%
%% :agent is the instance id. The messenger runs in the browser, so every
%% answer carries CORS headers for its origins (EAGENT_AVERATO_ORIGINS, space
%% separated; default https://averato.com https://test-city.averato.com).
%% Authorization: Bearer <a key of this instance> (made by its owner:
%% /api/v1/instances/:id/averato-keys); no other eagent token works here,
%% and these paths need no other (nova_auth lets them through).
%%
%% A message runs as an eagent job of the instance, in a conversation of its
%% own; an answer ready within ?WAIT_MS comes back at once, a later one
%% through the polling GET. A message id seen before is not run again.
%%
%% And for the instance's owner (nova_auth applies):
%%   GET    /api/v1/instances/:id/averato-keys          its keys (never the keys themselves)
%%   POST   /api/v1/instances/:id/averato-keys          a new key: {"person"?, "notify"?}; shown once;
%%                                                       or with {"pairing_code": "AV2-..."}: paired with
%%                                                       the phone that showed it (protocol version 2)
%%   GET    /api/v1/averato/pairings                     the pairings with their secrets, for the
%%                                                       companion (tools/peer); the operator's only
%%   DELETE /api/v1/instances/:id/averato-keys/:key_id  revoke it, its conversations with it
-module(averato_handler).
-export([init/2]).
-export([origins/0]).   %% for tests

-define(WAIT_MS, 20_000).
-define(MAX_TEXT, 8000).
-define(MAX_BODY, 64_000).
-define(POSTS_PER_MIN, 30).
-define(GETS_PER_MIN, 120).
-define(MARKET_PER_MIN, 600).      %% market frames: no model call, and a deal sends many
-define(RATE, averato_rate).

init(Req0, pairings) ->
    Req = case cowboy_req:method(Req0) of
        <<"GET">> ->
            Here = eagent_averato:pairings(),
            There = lists:append([L || {_, L} <- catch_list(fun() -> eagent_cluster:on_peers(eagent_averato, pairings, []) end),
                                       is_list(L)]),
            json(200, #{pairings => Here ++ There}, Req0);
        _ -> json(405, #{error => <<"method not allowed">>}, Req0)
    end,
    {ok, Req, pairings};
init(Req0, keys) ->
    Id = cowboy_req:binding(id, Req0),
    Req = case {cowboy_req:method(Req0), cowboy_req:binding(key, Req0)} of
        {<<"GET">>, undefined} -> json(200, #{keys => eagent_averato:keys(Id)}, Req0);
        {<<"POST">>, undefined} -> create_key(Id, Req0);
        %% the operator changes which instances' notifications a key gets
        {<<"PATCH">>, Key} when is_binary(Key) ->
            {In, Req1} = case read_body(Req0) of
                {ok, B, R} -> {case catch jsx:decode(B, [return_maps]) of M when is_map(M) -> M; _ -> #{} end, R};
                {_, _, R} -> {#{}, R};
                {too_large, R} -> {#{}, R}
            end,
            case notify_for(maps:get(<<"notify_for">>, In, missing)) of
                {error, Why} -> json(400, #{error => Why}, Req1);
                {ok, For} ->
                    case eagent_averato:set_notify_for(Id, Key, For) of
                        {ok, Info} -> json(200, #{key_info => Info}, Req1);
                        {error, not_found} -> json(404, #{error => <<"no such key for this instance">>}, Req1)
                    end
            end;
        {<<"DELETE">>, Key} when is_binary(Key) ->
            case eagent_averato:revoke_key(Id, Key) of
                ok -> json(200, #{revoked => Key}, Req0);
                {error, not_found} -> json(404, #{error => <<"no such key for this instance">>}, Req0)
            end;
        _ -> json(405, #{error => <<"method not allowed">>}, Req0)
    end,
    {ok, Req, keys};
%% The instance's membership of the agent network (formats v0.2 §2.5), for
%% its owner: GET what is kept; PUT the operator's parts (grant, operator,
%% attestations, feeds), checked before they are kept.
init(Req0, membership_admin) ->
    Id = cowboy_req:binding(id, Req0),
    Req = case cowboy_req:method(Req0) of
        <<"GET">> ->
            case catch eagent_membership:current(Id) of
                {ok, B} -> json(200, #{member => true, bundle => B,
                                       %% what runs out, and when (eagent_upkeep)
                                       upkeep => case catch eagent_upkeep:status(Id) of M when is_map(M) -> M; _ -> null end}, Req0);
                none ->
                    %% not a member yet: who the agent is, for its operator's grant
                    case catch eagent_membership:instance_key(Id) of
                        {ok, Pub, _} -> json(200, #{member => false, agent => eagent_membership:party(Pub)}, Req0);
                        _ -> json(200, #{member => false}, Req0)
                    end;
                Other -> json(500, #{error => iolist_to_binary(io_lib:format("~0p", [Other]))}, Req0)
            end;
        <<"PUT">> ->
            case cowboy_req:read_body(Req0, #{length => 400000}) of
                {ok, Body, R1} ->
                    case catch eagent_membership:store(Id, json:decode(Body)) of
                        ok -> json(200, #{stored => true}, R1);
                        {error, Why} -> json(400, #{error => iolist_to_binary(io_lib:format("~0p", [Why]))}, R1);
                        Other -> json(400, #{error => iolist_to_binary(io_lib:format("~0p", [Other]))}, R1)
                    end;
                {more, _, R1} -> json(413, #{error => <<"too large">>}, R1)
            end;
        _ -> json(405, #{error => <<"method not allowed">>}, Req0)
    end,
    {ok, Req, membership_admin};
init(Req0, witness_admin) ->
    %% the operator's witness delegation, for the companion to hand to the phone (2.3 §8.5)
    Id = cowboy_req:binding(id, Req0),
    Req = case cowboy_req:method(Req0) of
        <<"GET">> ->
            case catch eagent_membership:witness(Id) of
                {ok, W} -> json(200, #{witness => W}, Req0);
                _ -> json(200, #{witness => null}, Req0)
            end;
        <<"PUT">> ->
            case cowboy_req:read_body(Req0, #{length => 40000}) of
                {ok, Body, R1} ->
                    case catch eagent_membership:set_witness(Id, json:decode(Body)) of
                        ok -> json(200, #{stored => true}, R1);
                        {error, Why} -> json(400, #{error => iolist_to_binary(io_lib:format("~0p", [Why]))}, R1);
                        Other -> json(400, #{error => iolist_to_binary(io_lib:format("~0p", [Other]))}, R1)
                    end;
                {more, _, R1} -> json(413, #{error => <<"too large">>}, R1)
            end;
        _ -> json(405, #{error => <<"method not allowed">>}, Req0)
    end,
    {ok, Req, witness_admin};
init(Req0, public_profile_admin) ->
    %% the owner's choice of what the agent shows when it is published (D1)
    Id = cowboy_req:binding(id, Req0),
    Req = case cowboy_req:method(Req0) of
        <<"GET">> ->
            case catch eagent_membership:public_profile(Id) of
                {ok, P} -> json(200, #{public_profile => P}, Req0);
                _ -> json(200, #{public_profile => null}, Req0)
            end;
        <<"PUT">> ->
            case cowboy_req:read_body(Req0, #{length => 20000}) of
                {ok, Body, R1} ->
                    case catch eagent_membership:set_public_profile(Id, json:decode(Body)) of
                        ok -> json(200, #{stored => true}, R1);
                        {error, Why} -> json(400, #{error => iolist_to_binary(io_lib:format("~0p", [Why]))}, R1);
                        Other -> json(400, #{error => iolist_to_binary(io_lib:format("~0p", [Other]))}, R1)
                    end;
                {more, _, R1} -> json(413, #{error => <<"too large">>}, R1)
            end;
        _ -> json(405, #{error => <<"method not allowed">>}, Req0)
    end,
    {ok, Req, public_profile_admin};
init(Req0, market_admin) ->
    %% the market is a domain of its own (app market): without it, no market routes
    case market_served() of
        false -> {ok, json(404, #{error => <<"the market is not in this release">>}, Req0), market_admin};
        true ->
            %% the owner: the offers forwarded to the agent, its purchases, and buying
            %% one (eagent_market:buy/3, within the agent's grant and budget)
            Id = cowboy_req:binding(id, Req0),
            Req = case {cowboy_req:method(Req0), cowboy_req:binding(what, Req0)} of
                {<<"GET">>, undefined} ->
                    Offers = maps:fold(fun(Sha, #{<<"offer">> := #{<<"body">> := T}} = O, A) ->
                                           [#{offer_sha256 => Sha, terms => T, from_name => maps:get(<<"from_name">>, O, null),
                                              via => case maps:get(<<"relay">>, O, null) of null -> null; R -> maps:get(<<"relay_id">>, R) end}
                                            | A] end, [], catch_map(fun() -> eagent_market:offers(Id) end)),
                    json(200, #{offers => Offers, purchases => catch_map(fun() -> eagent_market:purchases(Id) end),
                                deals => catch_map(fun() -> eagent_market:deals(Id) end)}, Req0);
                {<<"POST">>, <<"decide">>} ->
                    %% the owner's judgement on one of the agent's deals
                    case cowboy_req:read_body(Req0, #{length => 10000}) of
                        {ok, Body, R1} ->
                            case catch json:decode(Body) of
                                #{<<"deal">> := Ref, <<"decision">> := W} when is_binary(Ref), is_binary(W) ->
                                    case catch eagent_market:decide(Id, Ref, W) of
                                        {ok, Step} -> json(200, #{asked => Step}, R1);
                                        {error, Why} -> json(400, #{error => iolist_to_binary(io_lib:format("~0p", [Why]))}, R1);
                                        Other -> json(500, #{error => iolist_to_binary(io_lib:format("~0p", [Other]))}, R1)
                                    end;
                                _ -> json(400, #{error => <<"deal and decision (release, refund, dispute, cancel)">>}, R1)
                            end;
                        {more, _, R1} -> json(413, #{error => <<"too large">>}, R1)
                    end;
                {<<"POST">>, <<"sell">>} ->
                    case cowboy_req:read_body(Req0, #{length => 20000}) of
                        {ok, Body, R1} ->
                            case catch json:decode(Body) of
                                #{<<"terms">> := T, <<"days">> := D} when is_map(T), is_integer(D) ->
                                    case catch eagent_market:sell(Id, T, D) of
                                        {ok, #{offer_sha256 := Sha}} -> json(200, #{sent => true, offer_sha256 => Sha}, R1);
                                        {error, Why} -> json(400, #{error => iolist_to_binary(io_lib:format("~0p", [Why]))}, R1);
                                        Other -> json(500, #{error => iolist_to_binary(io_lib:format("~0p", [Other]))}, R1)
                                    end;
                                _ -> json(400, #{error => <<"terms and days">>}, R1)
                            end;
                        {more, _, R1} -> json(413, #{error => <<"too large">>}, R1)
                    end;
                {<<"POST">>, <<"buy">>} ->
                    case cowboy_req:read_body(Req0, #{length => 10000}) of
                        {ok, Body, R1} ->
                            case catch json:decode(Body) of
                                #{<<"offer_sha256">> := Sha, <<"quantity">> := Q} when is_binary(Sha), is_integer(Q) ->
                                    case catch eagent_market:buy(Id, Sha, Q) of
                                        {ok, #{deal_ref := Ref}} -> json(200, #{sent => true, deal_ref => Ref}, R1);
                                        {error, Why} -> json(400, #{error => iolist_to_binary(io_lib:format("~0p", [Why]))}, R1);
                                        Other -> json(500, #{error => iolist_to_binary(io_lib:format("~0p", [Other]))}, R1)
                                    end;
                                _ -> json(400, #{error => <<"offer_sha256 and quantity">>}, R1)
                            end;
                        {more, _, R1} -> json(413, #{error => <<"too large">>}, R1)
                    end;
                _ -> json(405, #{error => <<"method not allowed">>}, Req0)
            end,
            {ok, Req, market_admin}
    end;
init(Req0, publication_admin) ->
    %% what the owner hands to an index (formats v0.2 §2.6); eagent itself
    %% sends nothing anywhere
    Id = cowboy_req:binding(id, Req0),
    Req = case cowboy_req:method(Req0) of
        <<"GET">> ->
            case catch eagent_membership:publication(Id) of
                {ok, P} -> json(200, P, Req0);
                none -> json(404, #{error => <<"not a member, or no public profile">>}, Req0);
                Other -> json(500, #{error => iolist_to_binary(io_lib:format("~0p", [Other]))}, Req0)
            end;
        _ -> json(405, #{error => <<"method not allowed">>}, Req0)
    end,
    {ok, Req, publication_admin};
init(Req0, State) ->
    Cors = cors(Req0),
    Req = case cowboy_req:method(Req0) of
        <<"OPTIONS">> -> cowboy_req:reply(204, Cors, Req0);
        M -> serve(M, State, Cors, Req0)
    end,
    {ok, Req, State}.

%% -- the messenger's API -----------------------------------------------------------

serve(M, What, Cors, Req0) ->
    Agent = cowboy_req:binding(agent, Req0),
    case key(Agent, Req0) of
        error ->
            err(401, <<"wrong_key">>, <<"The access key is not right.">>, Cors, Req0);
        {ok, #{id := KeyId} = Key} ->
            %% POSTs to messages are counted once their type is known (chat or market)
            case What =/= messages andalso limited(KeyId, M) of
                true -> err(429, <<"slow_down">>, <<"Too many requests; try again in a minute.">>, Cors, Req0);
                false ->
                    case catch device_profiles:get_profile(Agent) of
                        {ok, P} -> serve(M, What, Key, P, Cors, Req0);
                        _ -> err(404, <<"no_such_agent">>, <<"There is no agent with that name here.">>, Cors, Req0)
                    end
            end
    end.

serve(<<"GET">>, agent, _Key, P, Cors, Req) ->
    json(200, #{name => maps:get(<<"id">>, P), title => maps:get(<<"name">>, P, maps:get(<<"id">>, P)),
                description => description(P), provider => <<"eagent">>}, Cors, Req);
%% Protocol 2.2 §8.1, for the companion: the agent's bundle, and the proof
%% that binds it to one connection.
serve(<<"GET">>, membership, _Key, P, Cors, Req) ->
    case catch eagent_membership:current(maps:get(<<"id">>, P)) of
        {ok, B} ->
            %% and the operator's witness delegation, if set (2.3 §8.5: feed.witness)
            W = case catch eagent_membership:witness(maps:get(<<"id">>, P)) of {ok, X} -> X; _ -> null end,
            json(200, #{bundle => B, witness => W}, Cors, Req);
        _ -> err(404, <<"no_membership">>, <<"This agent is not a member of the agent network.">>, Cors, Req)
    end;
serve(<<"POST">>, membership_proof, _Key, P, Cors, Req0) ->
    case read_body(Req0) of
        {ok, Body, Req} ->
            case catch json:decode(Body) of
                #{<<"link">> := L, <<"phone_fp">> := PF, <<"agent_fp">> := AF} ->
                    case catch eagent_membership:channel_proof(maps:get(<<"id">>, P), L, PF, AF) of
                        {ok, Item} -> json(200, #{proof => Item}, Cors, Req);
                        _ -> err(400, <<"no_proof">>, <<"No proof for that connection.">>, Cors, Req)
                    end;
                _ -> err(400, <<"bad_message">>, <<"The message could not be read.">>, Cors, Req)
            end;
        {too_large, Req} -> err(413, <<"too_large">>, <<"Too large.">>, Cors, Req)
    end;
serve(<<"GET">>, messages, #{id := KeyId}, _P, Cors, Req) ->
    Qs = cowboy_req:parse_qs(Req),
    case proplists:get_value(<<"conversation">>, Qs) of
        Conv when is_binary(Conv), Conv =/= <<>> ->
            {Rs, Cur} = eagent_averato:replies(KeyId, Conv, cursor(proplists:get_value(<<"cursor">>, Qs)), 100),
            json(200, #{replies => Rs, cursor => integer_to_binary(Cur)}, Cors, Req);
        _ -> err(400, <<"bad_message">>, <<"Which conversation?">>, Cors, Req)
    end;
serve(<<"POST">>, messages, #{id := KeyId} = Key, P, Cors, Req0) ->
    case read_body(Req0) of
        {ok, Body, Req} ->
            %% a market frame (no model call; a deal sends many) on its own budget, chat on the chat one
            Kind = case catch jsx:decode(Body, [return_maps]) of
                       #{<<"type">> := <<"market.", _/binary>>} -> market;
                       _ -> <<"POST">>
                   end,
            case limited(KeyId, Kind) of
                true -> err(429, <<"slow_down">>, <<"Too many requests; try again in a minute.">>, Cors, Req);
                false -> serve_post_messages(Key, P, Cors, Req, Body)
            end;
        {too_large, Req} -> err(413, <<"too_long">>, <<"The message is too long.">>, Cors, Req)
    end;
serve(_, _, _, _, Cors, Req) ->
    err(405, <<"method_not_allowed">>, <<"Not here.">>, Cors, Req).

serve_post_messages(Key, P, Cors, Req, Body) ->
            case catch jsx:decode(Body, [return_maps]) of
                #{<<"type">> := T, <<"conversation">> := Conv} = In
                  when T =/= <<"message">>, is_binary(Conv), Conv =/= <<>>, byte_size(Conv) =< 128 ->
                    group_event(T, Key, Conv, In, Cors, Req);
                #{<<"conversation">> := Conv, <<"message">> := #{<<"id">> := MsgId, <<"text">> := Text}} = In
                  when is_binary(Conv), Conv =/= <<>>, byte_size(Conv) =< 128,
                       is_binary(MsgId), MsgId =/= <<>>, byte_size(MsgId) =< 128, is_binary(Text) ->
                    case string:length(Text) > ?MAX_TEXT of
                        true -> err(413, <<"too_long">>, <<"The message is too long (at most 8000 characters).">>, Cors, Req);
                        false -> message(Key, P, Conv, MsgId, Text, from_of(In), Cors, Req)
                    end;
                _ -> err(400, <<"bad_message">>, <<"The message could not be read.">>, Cors, Req)
            end.

%% Version 2.1 (groups and calls), from the companion: a group's members,
%% listening started or stopped, a sentence of the call (transcript), the
%% owner's decision on a proposal.
group_event(<<"members">>, #{id := KeyId}, Conv, In, Cors, Req) ->
    Members = [M || #{<<"id">> := _} = M <- maps:get(<<"members">>, In, [])],
    %% the agent's scope in the group (2.2 §8.4), kept with the group
    Group0 = case maps:get(<<"group">>, In, #{}) of G when is_map(G) -> G; _ -> #{} end,
    Group = case maps:get(<<"scope">>, In, none) of
                #{} = Sc -> Group0#{<<"scope">> => maps:with([<<"read">>, <<"answer">>], Sc)};
                _ -> Group0
            end,
    ok = eagent_averato:set_members(KeyId, Conv, Group, Members, maps:get(<<"owner">>, In, null)),
    json(200, #{replies => []}, Cors, Req);
group_event(<<"listening">>, #{id := KeyId}, Conv, In, Cors, Req) ->
    ok = eagent_averato:listening(KeyId, Conv, maps:get(<<"on">>, In, false) =:= true, name_of(maps:get(<<"by">>, In, #{}))),
    json(200, #{replies => []}, Cors, Req);
group_event(<<"transcript">>, #{id := KeyId}, Conv, #{<<"segment">> := #{<<"id">> := Sid, <<"text">> := Text} = Seg}, Cors, Req)
  when is_binary(Sid), is_binary(Text) ->
    case eagent_averato:seen(KeyId, Conv, <<"t:", Sid/binary>>) of
        new when Text =/= <<>> -> eagent_averato:heard(KeyId, Conv, name_of(maps:get(<<"from">>, Seg, #{})), Text);
        _ -> ok
    end,
    json(200, #{replies => []}, Cors, Req);
group_event(<<"decision">>, #{id := KeyId}, Conv, #{<<"proposal">> := ApprId, <<"action">> := A} = In, Cors, Req)
  when A =:= <<"approve">>; A =:= <<"reject">> ->
    Before = eagent_averato:last_seq(KeyId, Conv),
    Item = case maps:get(<<"item">>, In, none) of M when is_map(M) -> M; _ -> none end,
    case eagent_averato:decide(KeyId, Conv, ApprId, binary_to_existing_atom(A), name_of(maps:get(<<"by">>, In, #{})), Item) of
        {ok, _} ->
            {Rs, Cur} = eagent_averato:replies(KeyId, Conv, Before, 100),
            json(200, #{replies => Rs, cursor => integer_to_binary(Cur)}, Cors, Req);
        {error, {not_pending, _}} -> json(200, #{replies => []}, Cors, Req);       %% decided already (a retry)
        {error, unsigned_decision} ->
            err(403, <<"unsigned_decision">>, <<"This agent acts only on a decision signed by its approver.">>, Cors, Req);
        {error, not_found} -> err(404, <<"no_such_proposal">>, <<"There is no such proposal waiting here.">>, Cors, Req);
        {error, _} -> err(403, <<"decision_refused">>, <<"The decision's signature was not accepted.">>, Cors, Req)
    end;
%% Version 2.3 §9.3: something only the agent's chain key may sign. The
%% answer, market.signed, is a frame for the companion to send back; a
%% refusal sends nothing (it is in the agent's log).
%% Version 2.3 §9.1: an offer the owner forwarded, and a seller's answer to
%% the agent's purchase; checked and kept by eagent_market (a refusal is in
%% the agent's log). Their follow-ups go out as frames in "market".
%% The market is a domain of its own (app market): a node without it refuses its frames.
group_event(<<"market.", _/binary>> = T, Ctx, Conv, In, Cors, Req) ->
    case market_served() of
        true -> market_event(T, Ctx, Conv, In, Cors, Req);
        false ->
            logger:warning("[averato] ~s: a ~s frame refused: the market is not in this release",
                           [maps:get(instance, Ctx, <<"?">>), T]),
            json(200, #{replies => []}, Cors, Req)
    end;
group_event(_, _, _, _, Cors, Req) ->
    err(400, <<"bad_message">>, <<"The message could not be read.">>, Cors, Req).

market_event(<<"market.offer">>, #{instance := I, id := KeyId}, _Conv, In, Cors, Req) ->
    _ = (catch eagent_market:offer_in(I, KeyId, In)),
    json(200, #{replies => []}, Cors, Req);
market_event(<<"market.purchase-in">>, #{instance := I, id := KeyId}, _Conv, In, Cors, Req) ->
    _ = (catch eagent_market:purchase_in(I, KeyId, In)),
    json(200, #{replies => []}, Cors, Req);
market_event(<<"market.deal">>, #{instance := I, id := KeyId}, _Conv, In, Cors, Req) ->
    _ = (catch eagent_market:deal_in(I, KeyId, In)),
    json(200, #{replies => []}, Cors, Req);
market_event(<<"market.answer">>, #{instance := I}, _Conv, In, Cors, Req) ->
    _ = (catch eagent_market:answer_in(I, In)),
    json(200, #{replies => []}, Cors, Req);
%% Version 2.3 §9.3, bridge-out: the owner (over the paired channel) asks for part of the
%% agent's AVERa back as AVER; the step is kept, and the phone is asked to prepare it
%% (market.step, queued in "market" as every step is: the companion sends a reply's
%% frames only when they are market.signed). The signature then comes only for exactly
%% that amount (market.sign).
market_event(<<"market.bring-back">>, #{instance := I, id := KeyId}, _Conv, In, Cors, Req) ->
    _ = (catch eagent_market:bring_back(I, KeyId, In)),
    json(200, #{replies => []}, Cors, Req);
market_event(<<"market.sign">>, #{instance := I}, _Conv, In, Cors, Req) ->
    case catch eagent_market:sign(I, In) of
        {ok, Frame} -> json(200, #{replies => [], frames => [Frame]}, Cors, Req);
        {error, _} -> json(200, #{replies => [], frames => []}, Cors, Req);
        Crash ->
            logger:error("[market] ~s: market.sign failed: ~0p", [I, Crash]),
            json(200, #{replies => [], frames => []}, Cors, Req)
    end;
market_event(_, _, _, _, Cors, Req) ->
    err(400, <<"bad_message">>, <<"The message could not be read.">>, Cors, Req).

%% Is the market (app market) in this release?
market_served() ->
    case code:ensure_loaded(eagent_market) of
        {module, _} -> true;
        _ -> false
    end.

from_of(In) -> maps:get(<<"from">>, In, #{}).

%% Does the agent answer in this group? Not when its scope says answer:
%% false (2.2 §8.4): it reads only. The phone enforces this too.
answers(Ctx) -> eagent_averato:answers(Ctx).

name_of(#{<<"name">> := N}) when is_binary(N), N =/= <<>> -> N;
name_of(_) -> <<"someone">>.

%% In a group, is this message for the agent? Its id, a tag in its name (a
%% word with a digit, such as P-301), its name, or the word agent.
addressed(Text, #{<<"id">> := I} = P) ->
    T = string:lowercase(Text),
    Name = string:lowercase(maps:get(<<"name">>, P, <<>>)),
    Tags = [W || W <- string:lexemes(Name, " ()/,"), byte_size(W) >= 3,
                 re:run(W, "[0-9]") =/= nomatch],
    lists:any(fun(W) -> binary:match(T, W) =/= nomatch end,
              [string:lowercase(I), <<"agent">>, <<"@">> | Tags] ++ [Name || Name =/= <<>>]).

%% A message from the phone: run once, answered now if quick, else later. In a
%% group, answered only when addressed; otherwise heard (the agent may weigh in).
message(#{id := KeyId} = Key, #{<<"id">> := I} = P, Conv, MsgId, Text0, From, Cors, Req) ->
    Ctx = eagent_averato:context(KeyId, Conv),
    Group = maps:get(members, Ctx, []) =/= [],
    case eagent_averato:seen(KeyId, Conv, MsgId) of
        seen -> json(200, #{replies => []}, Cors, Req);
        %% the owner's /notify, in their own chat only (eagent_averato: in a group anyone writes)
        new when not Group ->
            case eagent_averato:parse_notify(Text0) of
                not_command -> message1(Key, I, Conv, Text0, Cors, Req);
                _ ->
                    Before = eagent_averato:last_seq(KeyId, Conv),
                    {ok, Answer} = eagent_averato:notify_command(KeyId, Conv, Text0),
                    _ = eagent_averato:add_reply(KeyId, Conv, Answer),
                    {Rs, Cur} = eagent_averato:replies(KeyId, Conv, Before, 100),
                    json(200, #{replies => Rs, cursor => integer_to_binary(Cur)}, Cors, Req)
            end;
        new when Group ->
            case answers(Ctx) andalso addressed(Text0, P) of
                true -> message1(Key, I, Conv, in_group(Text0, From, Ctx), Cors, Req);
                false ->
                    eagent_averato:heard(KeyId, Conv, name_of(From), Text0),
                    json(200, #{replies => []}, Cors, Req)
            end
    end.

%% A group message for the agent, with who wrote it and what was said before.
in_group(Text, From, Ctx) ->
    Recent = lists:sublist(lists:reverse(maps:get(heard, Ctx, [])), 15),
    iolist_to_binary(["[A message in the group chat \"", maps:get(<<"name">>, maybe_map(maps:get(group, Ctx, #{})), <<"">>),
                      "\", from ", name_of(From), ". Everyone in the group sees your answer, on their phones: "
                      "answer in plain text, briefly, without Markdown or JSON. ",
                      case Recent of [] -> ""; _ -> ["Said before, most recent last:\n",
                          [[F, ": ", T, "\n"] || #{from := F, text := T} <- lists:reverse(Recent)]] end,
                      "]\n\n", name_of(From), ": ", Text]).

maybe_map(M) when is_map(M) -> M;
maybe_map(_) -> #{}.

message1(#{id := KeyId} = Key, I, Conv, Text, Cors, Req) ->
    Before = eagent_averato:last_seq(KeyId, Conv),
    Person = maps:get(person, Key, <<"owner">>),
    Opts = #{conversation => <<"averato:", KeyId/binary, ":", Conv/binary>>,
             requester => <<"averato:", Person/binary>>},
    Run = fun() ->
              R = (catch eagent_chat:chat(I, Text, Opts)),
              _ = eagent_averato:add_reply(KeyId, Conv, answer(R)),
              R
          end,
    case eagent_jobs:start(I, <<"averato:", KeyId/binary>>, Run,
                           #{requester => Opts, averato => #{conversation => Conv}}) of
        {ok, Job} ->
            _ = wait(I, <<"averato:", KeyId/binary>>, Job, ?WAIT_MS div 50),
            {Rs, Cur} = eagent_averato:replies(KeyId, Conv, Before, 100),
            json(200, #{replies => Rs, cursor => integer_to_binary(Cur)}, Cors, Req);
        {error, busy} ->
            err(429, <<"slow_down">>, <<"The agent is busy; try again in a minute.">>, Cors, Req)
    end.

answer({ok, #{reply := R}}) when is_binary(R) -> R;
answer({ok, R}) when is_binary(R) -> R;
answer(Other) ->
    logger:notice("[averato] a message was not answered: ~0p", [Other]),
    <<"Sorry, I couldn't answer that just now. Please try again.">>.

wait(_, _, _, 0) -> timeout;
wait(I, Owner, Job, N) ->
    case eagent_jobs:get(I, Owner, Job) of
        {ok, #{status := running}} -> timer:sleep(50), wait(I, Owner, Job, N - 1);
        _ -> done
    end.

%% The key, if it is one of Agent's.
key(Agent, Req) when is_binary(Agent) ->
    case cowboy_req:header(<<"authorization">>, Req) of
        <<"Bearer ", K/binary>> -> eagent_averato:check_key(Agent, string:trim(K));
        _ -> error
    end;
key(_, _) -> error.

%% A request count per key and minute: POSTs and polls apart.
limited(KeyId, Method) ->
    Max = case Method of <<"POST">> -> ?POSTS_PER_MIN; market -> ?MARKET_PER_MIN; _ -> ?GETS_PER_MIN end,
    Minute = erlang:system_time(second) div 60,
    K = {KeyId, Method, Minute},
    N = ets:update_counter(?RATE, K, 1, {K, 0}),      %% the table is eagent_averato's
    case N rem 50 of 1 -> prune_rate(Minute); _ -> ok end,
    N > Max.

prune_rate(Minute) ->
    ets:select_delete(?RATE, [{{{'_', '_', '$1'}, '_'}, [{'<', '$1', Minute}], [true]}]).

cursor(undefined) -> undefined;
cursor(<<"r-", N/binary>>) -> cursor(N);
cursor(B) -> try binary_to_integer(B) catch _:_ -> undefined end.

description(P) ->
    case maps:get(<<"description">>, P, undefined) of
        D when is_binary(D), D =/= <<>> -> D;
        _ -> iolist_to_binary(["The owner agent of ", maps:get(<<"name">>, P, maps:get(<<"id">>, P)), "."])
    end.

%% -- the owner's keys --------------------------------------------------------------------

create_key(Id, Req0) ->
    case catch device_profiles:get_profile(Id) of
        {ok, _} ->
            {In, Req} = case read_body(Req0) of
                {ok, B, R} when B =/= <<>> -> {case catch jsx:decode(B, [return_maps]) of M when is_map(M) -> M; _ -> #{} end, R};
                {_, _, R} -> {#{}, R};
                {too_large, R} -> {#{}, R}
            end,
            Person = case maps:get(<<"person">>, In, undefined) of
                P when is_binary(P), P =/= <<>>, byte_size(P) =< 64 -> P;
                _ -> default_person(Req)
            end,
            Notify = maps:get(<<"notify">>, In, true) =/= false,
            %% the notifications of other instances too (eagent_averato:create_key/4)
            case notify_for(maps:get(<<"notify_for">>, In, [])) of
                {error, Why} -> json(400, #{error => Why}, Req);
                {ok, For} ->
                    case maps:get(<<"pairing_code">>, In, undefined) of
                        undefined -> new_key(Id, Person, Notify, #{notify_for => For}, Req);
                        Code -> pair(Id, Code, Person, Notify, #{notify_for => For}, Req)
                    end
            end;
        _ -> json(404, #{error => <<"no such instance">>}, Req0)
    end.

%% notify_for: instances (at most 50) that exist, or ["*"]: every instance.
notify_for([<<"*">>]) -> {ok, [<<"*">>]};
notify_for(L) when is_list(L), length(L) =< 50 ->
    case [I || I <- L, not (is_binary(I) andalso element(1, catch device_profiles:get_profile(I)) =:= ok)] of
        [] -> {ok, L};
        [Bad | _] -> {error, iolist_to_binary([<<"notify_for: no such instance: ">>, io_lib:format("~0p", [Bad])])}
    end;
notify_for(_) -> {error, <<"notify_for is a list of instances (at most 50)">>}.

pair(Id, Code, Person, Notify, Opts, Req) ->
    case eagent_averato:pair(Id, Code, Person, Notify, Opts) of
        {ok, Info} ->
            json(201, #{paired => Info, agent => Id,
                        note => <<"Paired. The companion (eagent-peer) connects this instance to the phone; "
                                  "it shows in the messenger as online while the companion runs.">>}, Req);
        {error, bad_code} ->
            json(400, #{error => <<"not a pairing code: it looks like AV2-XXXX-XXXX-XXXX-XXXX-XXXX-XXXX-XX">>}, Req)
    end.

new_key(Id, Person, Notify, Opts, Req) ->
            {ok, Key, Info} = eagent_averato:create_key(Id, Person, Notify, Opts),
            json(201, #{key => Key, key_info => Info, agent => Id, service_address => service_address(Req),
                        note => <<"Enter the service address, the agent name and this key in the Averato Messenger "
                                  "(Chats, AI agent). The key is shown only now.">>}, Req).

default_person(Req) ->
    case nova_auth:person(Req) of
        P when is_binary(P) -> P;
        _ -> <<"owner">>
    end.

%% The address the phone reaches eagent at: EAGENT_AVERATO_URL, else
%% EAGENT_PUBLIC_URL; it must be https for the messenger.
service_address(_Req) ->
    case [V || E <- ["EAGENT_AVERATO_URL", "EAGENT_PUBLIC_URL"], V <- [os:getenv(E)], is_list(V), V =/= ""] of
        [U | _] -> string:trim(list_to_binary(U), trailing, "/");
        [] -> null
    end.

%% -- plumbing ---------------------------------------------------------------------------------

-spec origins() -> [binary()].
origins() ->
    case os:getenv("EAGENT_AVERATO_ORIGINS") of
        V when is_list(V), V =/= "" -> [list_to_binary(O) || O <- string:lexemes(V, " ,")];
        _ -> [<<"https://averato.com">>, <<"https://test-city.averato.com">>]
    end.

cors(Req) ->
    case cowboy_req:header(<<"origin">>, Req) of
        O when is_binary(O) ->
            case lists:member(O, origins()) of
                true -> #{<<"access-control-allow-origin">> => O,
                          <<"access-control-allow-methods">> => <<"GET, POST, OPTIONS">>,
                          <<"access-control-allow-headers">> => <<"Authorization, Content-Type">>,
                          <<"vary">> => <<"Origin">>};
                false -> #{<<"vary">> => <<"Origin">>}
            end;
        _ -> #{}
    end.

read_body(Req0) -> read_body(Req0, <<>>).
read_body(Req0, Acc) ->
    case cowboy_req:read_body(Req0, #{length => ?MAX_BODY}) of
        {ok, B, Req} when byte_size(Acc) + byte_size(B) =< ?MAX_BODY -> {ok, <<Acc/binary, B/binary>>, Req};
        {more, B, Req} when byte_size(Acc) + byte_size(B) =< ?MAX_BODY -> read_body(Req, <<Acc/binary, B/binary>>);
        {_, _, Req} -> {too_large, Req}
    end.

err(Code, E, Msg, Cors, Req) -> json(Code, #{error => E, message => Msg}, Cors, Req).

json(Code, Body, Req) -> json(Code, Body, #{}, Req).
json(Code, Body, Extra, Req) ->
    cowboy_req:reply(Code, Extra#{<<"content-type">> => <<"application/json">>, <<"cache-control">> => <<"no-store">>},
                     jsx:encode(Body), Req).

catch_list(F) -> try F() of L when is_list(L) -> L; _ -> [] catch _:_ -> [] end.

catch_map(F) -> case catch F() of M when is_map(M) -> M; _ -> #{} end.
