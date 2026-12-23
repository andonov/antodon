%% eagent_webhooks.erl — events (eagent_events) pushed to HTTP endpoints, so
%% client services need not poll.
%%
%% A hook: #{id, owner (a client name, or <<"operator">>), prefix (the
%% client's instance prefix; <<>> for the operator), url, events (types, or
%% [<<"*">>]), instances ([] = all the owner may see), created_at,
%% deliveries (the last 20)}. Its secret is given once, when it is made.
%%
%% Delivery: POST url, JSON body #{id, type, instance, at, data}, headers
%%   x-eagent-event, x-eagent-delivery, x-eagent-timestamp (ms),
%%   x-eagent-signature: v1=<hex HMAC-SHA256(secret, "<timestamp>.<body>")>
%% A 2xx answer within 5 s is a success; otherwise it is tried again after
%% 1 s, 10 s, 1 min and 5 min, then given up. A client's hook gets only its
%% own instances' events, and only to URLs it may call
%% (eagent_client_urls); every URL also passes the local-only policy.
-module(eagent_webhooks).
-behaviour(gen_server).

-export([start_link/0, create/2, list/1, get/2, delete/2, test/2, notify/1, sign/3]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(TAB, eagent_webhooks).       %% {Id, Hook}
-define(SECRETS, eagent_webhook_secrets).
-define(MAX_PER_OWNER, 20).
-define(RETRIES_MS, [1_000, 10_000, 60_000, 300_000]).
-define(KEEP_DELIVERIES, 20).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% Who: #{owner, prefix}. Spec: #{<<"url">>, <<"events">>?, <<"instances">>?}.
%% {ok, Hook with its secret} | {error, {invalid, Field, Why}} | {error, too_many}.
-spec create(map(), map()) -> {ok, map()} | {error, term()}.
create(#{owner := Owner, prefix := Prefix} = Who, Spec) ->
    Url = maps:get(<<"url">>, Spec, undefined),
    Events = maps:get(<<"events">>, Spec, [<<"*">>]),
    Insts = maps:get(<<"instances">>, Spec, []),
    Client = case Owner of <<"operator">> -> undefined; C -> C end,
    Valid = [
        {<<"url">>, is_binary(Url) andalso outbound_policy:check_url(Url) =:= ok,
         <<"an http(s) URL on this host's networks">>},
        {<<"url">>, is_binary(Url) andalso eagent_client_urls:allowed(Client, Url),
         <<"a URL under a prefix allowed for your team (ask the operator)">>},
        {<<"events">>, is_list(Events) andalso Events =/= [] andalso
                       lists:all(fun(E) -> E =:= <<"*">> orelse lists:member(E, eagent_events:types()) end, Events),
         iolist_to_binary([<<"[\"*\"] or some of ">>, lists:join(<<", ">>, eagent_events:types())])},
        {<<"instances">>, is_list(Insts) andalso lists:all(fun(I) -> mine(Prefix, I) end, Insts),
         <<"instance ids starting with ", Prefix/binary>>}],
    case [{F, W} || {F, false, W} <- Valid] of
        [{F, W} | _] -> {error, {invalid, F, W}};
        [] ->
            Secret = binary:encode_hex(crypto:strong_rand_bytes(24), lowercase),
            Hook = #{id => <<"hook_", (binary:encode_hex(crypto:strong_rand_bytes(6), lowercase))/binary>>,
                     owner => Owner, prefix => Prefix, url => Url, events => Events, instances => Insts,
                     created_at => erlang:system_time(millisecond), deliveries => []},
            gen_server:call(?MODULE, {create, Who, Hook, Secret})
    end.

-spec list(map()) -> [map()].
list(#{owner := Owner}) ->
    [H || {_, #{owner := O} = H} <- catch_tab(), O =:= Owner orelse Owner =:= <<"operator">>].

-spec get(map(), binary()) -> {ok, map()} | not_found.
get(Who, Id) ->
    case [H || #{id := I} = H <- list(Who), I =:= Id] of
        [H] -> {ok, H};
        [] -> not_found
    end.

-spec delete(map(), binary()) -> ok | not_found.
delete(Who, Id) ->
    case get(Who, Id) of
        {ok, _} -> gen_server:call(?MODULE, {delete, Id});
        not_found -> not_found
    end.

%% Send a test event (type webhook.test) to the hook now; its result is in
%% the hook's deliveries.
-spec test(map(), binary()) -> ok | not_found.
test(Who, Id) ->
    case get(Who, Id) of
        {ok, #{prefix := P} = H} ->
            deliver(H, #{id => <<"ev_test">>, type => <<"webhook.test">>, instance => <<P/binary, "example">>,
                         at => erlang:system_time(millisecond), data => #{}}),
            ok;
        not_found -> not_found
    end.

%% An event happened: deliver it to the hooks that want it.
-spec notify(map()) -> ok.
notify(#{type := Type, instance := Inst} = Event) ->
    [deliver(H, Event) || {_, #{prefix := P, events := Es, instances := Is} = H} <- catch_tab(),
                          mine(P, Inst),
                          Is =:= [] orelse lists:member(Inst, Is),
                          lists:member(<<"*">>, Es) orelse lists:member(Type, Es)],
    ok.

%% The signature header value for a body sent at Ts.
-spec sign(binary(), integer(), binary()) -> binary().
sign(Secret, Ts, Body) ->
    Mac = crypto:mac(hmac, sha256, Secret, [integer_to_binary(Ts), $., Body]),
    <<"v1=", (binary:encode_hex(Mac, lowercase))/binary>>.

%% -- gen_server ------------------------------------------------------------------

init([]) ->
    process_flag(trap_exit, true),
    Dir = ets_snapshot:usable_dir(eagent_stats:dir()),
    [ets_snapshot:restore(T, Dir, fun() -> ets:new(T, [named_table, set, protected, {read_concurrency, true}]) end)
     || T <- [?TAB, ?SECRETS]],
    {ok, #{dir => Dir}}.

handle_call({create, #{owner := Owner}, #{id := Id} = Hook, Secret}, _From, S) ->
    case length([x || {_, #{owner := O}} <- ets:tab2list(?TAB), O =:= Owner]) >= ?MAX_PER_OWNER of
        true -> {reply, {error, too_many}, S};
        false ->
            ets:insert(?TAB, {Id, Hook}),
            ets:insert(?SECRETS, {Id, Secret}),
            save(S),
            {reply, {ok, Hook#{secret => Secret}}, S}
    end;
handle_call({delete, Id}, _From, S) ->
    ets:delete(?TAB, Id),
    ets:delete(?SECRETS, Id),
    save(S),
    {reply, ok, S};
handle_call(_, _, S) -> {reply, {error, unknown_request}, S}.

handle_cast({delivered, Id, D}, S) ->
    case ets:lookup(?TAB, Id) of
        [{_, #{deliveries := Ds} = H}] ->
            ets:insert(?TAB, {Id, H#{deliveries => lists:sublist([D | Ds], ?KEEP_DELIVERIES)}});
        [] -> ok
    end,
    {noreply, S};
handle_cast(_, S) -> {noreply, S}.

handle_info(_, S) -> {noreply, S}.
terminate(_, S) -> save(S).
code_change(_, S, _) -> {ok, S}.

%% -- delivery ------------------------------------------------------------------------

deliver(#{id := Id, url := Url}, Event) ->
    case ets:lookup(?SECRETS, Id) of
        [{_, Secret}] ->
            _ = spawn(fun() -> attempt(Id, Url, Secret, Event, ?RETRIES_MS, 1) end),
            ok;
        [] -> ok
    end.

attempt(HookId, Url, Secret, #{id := EvId, type := Type} = Event, Retries, N) ->
    Body = iolist_to_binary(json:encode(Event)),
    Ts = erlang:system_time(millisecond),
    Headers = [{"x-eagent-event", binary_to_list(Type)}, {"x-eagent-delivery", binary_to_list(EvId)},
               {"x-eagent-timestamp", integer_to_list(Ts)},
               {"x-eagent-signature", binary_to_list(sign(Secret, Ts, Body))},
               {"user-agent", "eagent-webhooks"}],
    Result = outbound_policy:request(post, {binary_to_list(Url), Headers, "application/json", Body},
                                     [{timeout, 5_000}, {connect_timeout, 3_000}], [{body_format, binary}]),
    Ok = case Result of {ok, {{_, Code, _}, _, _}} -> Code >= 200 andalso Code < 300; _ -> false end,
    D = #{event => EvId, type => Type, at => Ts, attempt => N, ok => Ok,
          status => case Result of {ok, {{_, C, _}, _, _}} -> C; _ -> null end,
          error => case Result of {ok, _} -> null; {error, R} -> iolist_to_binary(io_lib:format("~0P", [R, 6])) end},
    gen_server:cast(?MODULE, {delivered, HookId, D}),
    _ = catch eagent_metrics:inc(eagent_webhook_deliveries_total, [{ok, Ok}]),
    case {Ok, Retries} of
        {true, _} -> ok;
        {false, []} -> logger:warning("[webhooks] ~s: gave up on ~s (~s) after ~b attempts", [HookId, EvId, Type, N]);
        {false, [Wait | Rest]} ->
            timer:sleep(Wait),
            %% the hook may have been deleted meanwhile
            case ets:member(?TAB, HookId) of
                true -> attempt(HookId, Url, Secret, Event, Rest, N + 1);
                false -> ok
            end
    end.

%% -- internal ----------------------------------------------------------------------

mine(<<>>, _) -> true;
mine(P, I) when is_binary(I) -> byte_size(I) > byte_size(P) andalso binary:part(I, 0, byte_size(P)) =:= P;
mine(_, _) -> false.

catch_tab() -> try ets:tab2list(?TAB) catch _:_ -> [] end.

save(#{dir := undefined}) -> ok;
save(#{dir := Dir}) -> _ = ets_snapshot:save([?TAB, ?SECRETS], Dir), ok.
