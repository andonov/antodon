%% eagent_sessions.erl — browser sessions of people signed in with Gitea
%% (auth_handler), and the one-time states of sign-ins in progress.
%%
%% A session: an id (the eagent_session cookie, 32 random bytes) -> an
%% identity as nova_auth uses them ({person, Name} or {client, C}) until it
%% expires (12 h). Sessions are kept in eagent's store (ets_snapshot), so a
%% restart signs nobody out; stored are only the id's SHA-256 and who it is
%% ({person, Name} or {team_person, Team, Name}, looked up again on each
%% request), so the store and its backups hold no usable cookie. Sign-in
%% states live 10 minutes and stay in memory.
-module(eagent_sessions).
-behaviour(gen_server).

-export([start_link/0, create/1, lookup/1, delete/1, new_state/1, take_state/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-define(TAB, eagent_sessions).        %% {SessionHash, Stored, ExpiresAt}
-define(STATES, eagent_signin_states). %% {State, ReturnTo, ExpiresAt}
-define(SESSION_MS, 12 * 3_600_000).
-define(STATE_MS, 10 * 60_000).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

-spec create(term()) -> binary().
create(Identity) ->
    Id = binary:encode_hex(crypto:strong_rand_bytes(32), lowercase),
    ok = gen_server:call(?MODULE, {put, hash(Id), stored(Identity), now_ms() + ?SESSION_MS}),
    Id.

-spec lookup(binary() | undefined) -> term() | none.
lookup(Id) when is_binary(Id) ->
    case catch ets:lookup(?TAB, hash(Id)) of
        [{_, Who, Exp}] -> case Exp > now_ms() of true -> identity(Who); false -> none end;
        _ -> none
    end;
lookup(_) -> none.

-spec delete(binary() | undefined) -> ok.
delete(Id) when is_binary(Id) -> gen_server:call(?MODULE, {delete, hash(Id)});
delete(_) -> ok.

%% A sign-in starts: a one-time state carrying where to return to.
-spec new_state(binary()) -> binary().
new_state(ReturnTo) ->
    S = binary:encode_hex(crypto:strong_rand_bytes(16), lowercase),
    ets:insert(?STATES, {S, ReturnTo, now_ms() + ?STATE_MS}),
    S.

%% The callback: the state's return path, once.
-spec take_state(binary() | undefined) -> {ok, binary()} | error.
take_state(S) when is_binary(S) ->
    case catch ets:take(?STATES, S) of
        [{_, Ret, Exp}] -> case Exp > now_ms() of true -> {ok, Ret}; false -> error end;
        _ -> error
    end;
take_state(_) -> error.

init([]) ->
    process_flag(trap_exit, true),
    ets:new(?STATES, [named_table, public, set]),
    Dir = ets_snapshot:usable_dir(eagent_stats:dir()),
    _ = ets_snapshot:restore(?TAB, Dir, fun() -> ets:new(?TAB, [named_table, protected, set, {read_concurrency, true}]) end),
    erlang:send_after(60_000, self(), sweep),
    {ok, #{dir => Dir}}.

handle_call({put, H, Who, Exp}, _From, S) ->
    ets:insert(?TAB, {H, Who, Exp}),
    save(S),
    {reply, ok, S};
handle_call({delete, H}, _From, S) ->
    ets:delete(?TAB, H),
    save(S),
    {reply, ok, S};
handle_call(_, _, S) -> {reply, {error, unknown_request}, S}.

handle_info(sweep, S) ->
    Now = now_ms(),
    ets:select_delete(?STATES, [{{'_', '_', '$1'}, [{'<', '$1', Now}], [true]}]),
    case ets:select_delete(?TAB, [{{'_', '_', '$1'}, [{'<', '$1', Now}], [true]}]) of
        0 -> ok;
        _ -> save(S)
    end,
    erlang:send_after(60_000, self(), sweep),
    {noreply, S};
handle_info(_, S) -> {noreply, S}.

handle_cast(_, S) -> {noreply, S}.
terminate(_, S) -> save(S).

%% Who a session is, as stored: no team's settings, only its name.
stored({client, #{name := Team, person := Name}}) -> {team_person, Team, Name};
stored({person, _} = P) -> P.

identity({team_person, Team, Name}) -> nova_auth:team_person(Team, Name);
identity({person, _} = P) -> P;
identity(_) -> none.

hash(Id) -> crypto:hash(sha256, Id).

save(#{dir := undefined}) -> ok;
save(#{dir := Dir}) -> _ = ets_snapshot:save([?TAB], Dir), ok.

now_ms() -> erlang:system_time(millisecond).
