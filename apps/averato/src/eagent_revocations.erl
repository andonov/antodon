%% eagent_revocations: the revocation feeds this node holds (the agent
%% network's formats v0.1 §3).
%%
%% A feed is one issuer's append-only, signed list of revocations: an
%% operator's (its agents, grants, delegations), an attestation issuer's, the
%% Charter authority's (governance, honoured only if this verifier chooses).
%% A copy is valid by its signature, wherever it came from: a mirror (anyone
%% may run one), an agent, a client. This cache keeps the newest valid version
%% of each feed it watches, and accepts a newer one only if it EXTENDS the one
%% held (the chain, every entry kept), so nobody can roll a feed back or drop
%% an entry, not even after a restart: the feeds are kept on disk.
%%
%% The membership check (averato_pq:check_bundle/2) is given feeds() and
%% decides freshness: privileged requests need a feed younger than 15
%% minutes, display 24 hours; without one, privileged requests are refused.
-module(eagent_revocations).
-behaviour(gen_server).

-export([start_link/0, start_link/1, stop/0, watch/1, offer/1, feeds/0, held/1, refresh/0]).
-export([offer_fresh/1, fresh/0]).
-export([check_feed/1, extends/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(INTERVAL, 5 * 60 * 1000).

start_link() -> start_link(#{}).
start_link(Opts) -> gen_server:start_link({local, ?MODULE}, ?MODULE, Opts, []).
stop() -> gen_server:stop(?MODULE).

%% watch(IssuerIds): fetch these issuers' feeds from the mirrors, from now on.
watch(Issuers) -> gen_server:call(?MODULE, {watch, Issuers}).
%% offer(FeedItem) -> ok | {error, Why}: a feed from anywhere (a peer, a client).
offer(Item) -> gen_server:call(?MODULE, {offer, Item}).
%% feeds() -> [FeedItem]: what this node holds, for the membership check.
feeds() -> gen_server:call(?MODULE, feeds).
held(Issuer) -> gen_server:call(?MODULE, {held, Issuer}).
%% refresh() -> ok: ask the mirrors now.
refresh() -> gen_server:call(?MODULE, refresh, 60000).

%% Freshness by independent witnesses (formats v0.2 §3, as built with the
%% Averato team): an old feed counts for privileged acts when witnesses the
%% operator delegated (fvllmp-feed-freshness, offline) vouch that it is still
%% the newest (fvllmp-revocations-fresh, every few minutes). The verifier
%% (averato_pq) decides; this keeps the newest statement per issuer and
%% witness, from the mirrors (GET /feeds/<issuer hash>/fresh) or offered.
%% offer_fresh(#{<<"delegation">>, <<"statement">>}) -> ok | {error, Why}
offer_fresh(Pair) -> gen_server:call(?MODULE, {offer_fresh, Pair}).
%% fresh() -> [#{<<"delegation">>, <<"statement">>}], for the policy's "fresh".
fresh() -> gen_server:call(?MODULE, fresh).

%% ── The server ──────────────────────────────────────────────────────────────

init(Opts) ->
    Dir = maps:get(dir, Opts, filename:join(os:getenv("AGENTS_DATA_DIR", "data"), "feeds")),
    ok = filelib:ensure_path(Dir),
    Mirrors = maps:get(mirrors, Opts, mirrors_from_env()),
    Interval = maps:get(interval, Opts, ?INTERVAL),
    Held = load(Dir),
    _ = erlang:send_after(1000, self(), tick),
    {ok, #{dir => Dir, mirrors => Mirrors, interval => Interval, held => Held,
           watched => lists:usort(maps:keys(Held)), fresh => #{}}}.

mirrors_from_env() ->
    case os:getenv("EAGENT_REVOCATION_MIRRORS") of
        false -> application:get_env(agents, revocation_mirrors, []);
        S -> [list_to_binary(string:trim(M)) || M <- string:split(S, ",", all), string:trim(M) =/= ""]
    end.

handle_call({watch, Issuers}, _From, #{watched := W} = St) ->
    {reply, ok, St#{watched := lists:usort(W ++ Issuers)}};
handle_call({offer, Item}, _From, St) ->
    {Reply, St1} = take(Item, St),
    {reply, Reply, St1};
handle_call(feeds, _From, #{held := H} = St) ->
    {reply, [Item || _ := {Item, _} <- H], St};
handle_call({held, Issuer}, _From, #{held := H} = St) ->
    {reply, case H of #{Issuer := {Item, _}} -> Item; _ -> none end, St};
handle_call({offer_fresh, Pair}, _From, St) ->
    {Reply, St1} = take_fresh(Pair, St),
    {reply, Reply, St1};
handle_call(fresh, _From, #{fresh := F} = St) ->
    {reply, [P || _ := {P, _} <- F], St};
handle_call(refresh, _From, St) ->
    {reply, ok, fetch_all(St)}.

handle_cast(_, St) -> {noreply, St}.

handle_info(tick, #{interval := I} = St) ->
    St1 = fetch_all(St),
    _ = erlang:send_after(I, self(), tick),
    {noreply, St1};
handle_info(_, St) ->
    {noreply, St}.

%% A feed offered: kept if it checks and extends what is held (the same
%% version again is fine).
take(Item, #{held := H, dir := Dir} = St) ->
    case check_feed(Item) of
        {ok, #{issuer := Is} = New} ->
            case H of
                #{Is := {_, #{sha := Sha}}} when Sha =:= map_get(sha, New) -> {ok, St};
                #{Is := {_, Old}} ->
                    case extends(Old, New) of
                        true -> {ok, keep(Is, Item, New, St)};
                        false ->
                            logger:warning("[revocations] a feed of ~s that doesn't extend the one held (seq ~p, offered ~p): refused",
                                           [Is, map_get(seq, Old), map_get(seq, New)]),
                            {{error, does_not_extend}, St}
                    end;
                _ ->
                    _ = Dir,
                    {ok, keep(Is, Item, New, St)}
            end;
        {error, _} = E -> {E, St}
    end.

keep(Issuer, Item, Feed, #{held := H, dir := Dir} = St) ->
    File = filename:join(Dir, binary_to_list(eagent_membership:id_hash(Issuer)) ++ ".json"),
    Tmp = File ++ ".tmp",
    ok = file:write_file(Tmp, json:encode(Item)),
    ok = file:rename(Tmp, File),
    St#{held := H#{Issuer => {Item, Feed}}}.

load(Dir) ->
    maps:from_list(
      [{I, {Item, F}} || File <- filelib:wildcard(filename:join(Dir, "*.json")),
                         {ok, B} <- [file:read_file(File)],
                         Item <- [catch json:decode(B)], is_map(Item),
                         {ok, #{issuer := I} = F} <- [check_feed(Item)]]).

fetch_all(#{mirrors := []} = St) -> St;
fetch_all(#{mirrors := Ms, watched := W} = St) ->
    lists:foldl(fun({M, I}, Acc) ->
                    Acc1 = case fetch(M, I) of
                               {ok, Item} -> element(2, take(Item, Acc));
                               _ -> Acc
                           end,
                    case fetch(M, I, "/fresh") of
                        {ok, #{<<"fresh">> := L}} when is_list(L) ->
                            lists:foldl(fun(P, A) -> element(2, take_fresh(P, A)) end, Acc1, L);
                        _ -> Acc1
                    end
                end, St, [{M, I} || I <- W, M <- Ms]).

%% A witness's statement: both items signed as they say, the statement by the
%% witness the delegation names, for that issuer; kept if newer than that
%% witness's last one. Whether it makes a feed fresh is the verifier's call.
take_fresh(#{<<"delegation">> := D, <<"statement">> := S} = P, #{fresh := F} = St) ->
    case {eagent_proposals:check_item(D, <<"fvllmp-feed-freshness">>),
          eagent_proposals:check_item(S, <<"fvllmp-revocations-fresh">>)} of
        {{ok, Issuer, [Issuer, Witness, _, _]}, {ok, Witness, [Issuer, _Seq, _Sha, Witness, At]}} ->
            Key = {Issuer, Witness},
            case F of
                #{Key := {_, Old}} when Old >= At -> {ok, St};
                _ -> {ok, St#{fresh := F#{Key => {maps:with([<<"delegation">>, <<"statement">>], P), At}}}}
            end;
        _ -> {{error, bad_freshness}, St}
    end;
take_fresh(_, St) -> {{error, bad_freshness}, St}.

fetch(Mirror, Issuer) -> fetch(Mirror, Issuer, "").

fetch(Mirror, Issuer, Suffix) ->
    Url = binary_to_list(iolist_to_binary([string:trim(Mirror, trailing, "/"), "/feeds/",
                                           eagent_membership:id_hash(Issuer), Suffix])),
    case httpc:request(get, {Url, []}, [{timeout, 10000}, {connect_timeout, 5000}],
                       [{body_format, binary}]) of
        {ok, {{_, 200, _}, _, Body}} when byte_size(Body) < 4000000 ->
            try {ok, json:decode(Body)} catch _:_ -> {error, bad_json} end;
        {ok, {{_, Code, _}, _, _}} -> {error, {http, Code}};
        {error, Why} -> {error, Why}
    end.

%% ── Checking a feed (as the shared verifier's check_feed and feed_extends) ──

%% check_feed(Item) -> {ok, #{issuer, seq, sha, previous, issued_at,
%% valid_until, entries}} | {error, Why}.
check_feed(#{<<"statement">> := St, <<"signer">> := Signer, <<"classical">> := C,
             <<"classical_pub">> := CP, <<"ml_dsa_pub">> := QP,
             <<"classical_sig">> := CS, <<"ml_dsa_sig">> := QS, <<"body">> := Body}) when is_map(Body) ->
    try
        Pub = #{classical => {alg(C), base64:decode(CP)}, pq => base64:decode(QP)},
        [Tag | Fields] = binary:split(St, <<"|">>, [global]),
        [Issuer, SeqB, Sha, IssuedAt, ValidUntil] = Fields,
        <<"fvllmp-revocations">> = Tag,
        Signer = eagent_sig:id(Pub),
        ok = eagent_sig:verify(Tag, Fields, Pub, #{classical => base64:decode(CS), pq => base64:decode(QS)}),
        Sha = eagent_jcs:sha256_hex(Body),
        Signer = Issuer,
        #{<<"issuer">> := Signer, <<"seq">> := Seq, <<"entries">> := Entries} = Body,
        Seq = binary_to_integer(SeqB),
        true = Seq >= 1,
        Previous = maps:get(<<"previous_sha256">>, Body, none),
        true = (Seq > 1) =:= (Previous =/= none),
        Es = [begin #{<<"n">> := N, <<"subject">> := S, <<"kind">> := K} = E, N = I, {S, K} end
              || {I, E} <- lists:zip(lists:seq(1, length(Entries)), Entries)],
        {ok, #{issuer => Issuer, seq => Seq, sha => Sha, previous => Previous, entries => Es,
               issued_at => time(IssuedAt), valid_until => time(ValidUntil)}}
    catch
        _:{badmatch, {error, Why}} -> {error, {bad_feed, Why}};
        _:_ -> {error, bad_feed}
    end;
check_feed(_) ->
    {error, bad_feed}.

%% A newer version must extend the one held: the same issuer, a higher seq, the
%% chain (when it is the next one), and every entry kept, in order.
extends(#{issuer := I, seq := S0, sha := Sha0, entries := E0},
        #{issuer := I, seq := S1, previous := P1, entries := E1}) ->
    S1 > S0 andalso (S1 =/= S0 + 1 orelse P1 =:= Sha0)
        andalso length(E1) >= length(E0) andalso lists:sublist(E1, length(E0)) =:= E0;
extends(_, _) ->
    false.

alg(<<"ed25519">>) -> ed25519;
alg(<<"ecdsa-p256">>) -> ecdsa_p256.

time(T) -> calendar:rfc3339_to_system_time(binary_to_list(T)).
