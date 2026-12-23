%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% antodon_owner.erl — the owner's sign-in (spec FR-UI-01, FR-SP-02; R0
%% W9.1): a password and a one-time code from an authenticator app.
%%
%% Kept in <ANTODON_OWNER_DIR, else the stats directory>/owner.term (mode
%% 0600, Erlang's binary term format: it holds raw key bytes, which text
%% written with ~p does not always read back): the name, the password as PBKDF2-HMAC-SHA256 (600,000 rounds,
%% 16-byte salt), the TOTP secret, the last code's time step (a code is
%% good once).
%%
%% Setting it up is two steps, so a secret typed wrongly into the app
%% cannot lock the owner out: begin/2 checks the password and returns a
%% new secret (held in memory only); confirm/1 takes a code from the app
%% made with it, and only then is anything saved. Changing the password or
%% the app later is the same two steps (the token holder's, i.e. root's).
%%
%% Sign-in: five failures in a row lock it for 15 minutes (a lock is not
%% kept over a restart: a restart needs root). The password is checked in
%% full even without an owner or with a wrong name, so timing tells
%% nothing. Every sign-in, failure, lock and change goes to the audit log.
-module(antodon_owner).
-behaviour(gen_server).

-export([start_link/0, start_link/1, configured/0, status/0, begin_setup/2, confirm/1, login/3]).
-export([hash_password/2, password_ok/2, encode/1, decode/1]).   %% for tests
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(ROUNDS, 600_000).
-define(MIN_PASSWORD, 12).
-define(MAX_FAILURES, 5).
-define(LOCK_MS, 15 * 60_000).
-define(PENDING_MS, 15 * 60_000).

start_link() -> start_link(#{}).
start_link(Opts) -> gen_server:start_link({local, ?MODULE}, ?MODULE, Opts, []).

-spec configured() -> boolean().
configured() ->
    case whereis(?MODULE) of
        undefined -> false;
        _ -> maps:get(configured, status())
    end.

-spec status() -> map().
status() -> gen_server:call(?MODULE, status).

%% Name and password for the owner: {ok, #{secret (base32), uri}} to put
%% into the authenticator app; nothing is saved yet.
-spec begin_setup(binary(), binary()) -> {ok, map()} | {error, binary()}.
begin_setup(Name, Password) -> gen_server:call(?MODULE, {begin_setup, Name, Password}, 30_000).

%% A code from the app with the new secret: saved, the owner is set.
-spec confirm(binary()) -> ok | {error, binary()}.
confirm(Code) -> gen_server:call(?MODULE, {confirm, Code}, 30_000).

-spec login(binary(), binary(), binary()) -> {ok, binary()} | {error, bad_credentials | {locked, pos_integer()} | not_configured}.
login(Name, Password, Code) -> gen_server:call(?MODULE, {login, Name, Password, Code}, 30_000).

%% -- password hashing -------------------------------------------------------------

-spec hash_password(binary(), pos_integer()) -> map().
hash_password(Password, Rounds) ->
    Salt = crypto:strong_rand_bytes(16),
    #{alg => pbkdf2_sha256, rounds => Rounds, salt => Salt,
      hash => crypto:pbkdf2_hmac(sha256, Password, Salt, Rounds, 32)}.

-spec password_ok(binary(), map()) -> boolean().
password_ok(Password, #{alg := pbkdf2_sha256, rounds := R, salt := Salt, hash := H}) ->
    crypto:hash_equals(crypto:pbkdf2_hmac(sha256, Password, Salt, R, 32), H).

%% -- gen_server -------------------------------------------------------------------

init(Opts) ->
    Dir = maps:get(dir, Opts, dir()),
    File = case Dir of undefined -> undefined; _ -> filename:join(Dir, "owner.term") end,
    Owner = case File =/= undefined andalso file:read_file(File) of
        {ok, Bin} ->
            case decode(Bin) of
                {ok, O} -> O;
                error -> logger:error("[antodon_owner] ~s cannot be read: no owner until set up again", [File]),
                         undefined
            end;
        _ -> undefined
    end,
    Rounds = maps:get(rounds, Opts, application:get_env(antodon, password_rounds, ?ROUNDS)),
    %% a dummy hash for checking passwords in full when there is no owner
    %% clock: ms since the epoch (tests step it)
    Clock = maps:get(clock, Opts, fun() -> erlang:system_time(millisecond) end),
    {ok, #{file => File, owner => Owner, pending => undefined, failures => 0, locked_until => 0, clock => Clock,
           rounds => Rounds, dummy => hash_password(<<"no owner">>, Rounds)}}.

handle_call(status, _From, #{owner := O, locked_until := L} = S) ->
    {reply, #{configured => O =/= undefined, name => case O of #{name := N} -> N; _ -> null end,
              locked => L > now_ms(S), since => case O of #{set_at := T} -> T; _ -> null end}, S};

handle_call({begin_setup, Name, Password}, _From, #{rounds := R} = S) ->
    case valid_name(Name) andalso valid_password(Password) of
        true ->
            Secret = antodon_totp:new_secret(),
            Pending = #{name => Name, password => hash_password(Password, R), secret => Secret,
                        until => now_ms(S) + ?PENDING_MS},
            {reply, {ok, #{secret => antodon_totp:base32(Secret),
                           uri => antodon_totp:uri(Secret, <<Name/binary, "@", (host())/binary>>, <<"Antodon">>)}},
             S#{pending := Pending}};
        false ->
            {reply, {error, iolist_to_binary(io_lib:format(
                "a name of letters, digits, . _ - (1 to 64) and a password of at least ~b characters", [?MIN_PASSWORD]))}, S}
    end;

handle_call({confirm, Code}, _From, #{pending := #{until := U, secret := Sec} = P} = S) ->
    Now = now_ms(S),
    case U > Now andalso antodon_totp:check(Sec, Code, Now div 1000, -1) of
        {ok, Step} ->
            Owner = #{name => maps:get(name, P), password => maps:get(password, P), totp => Sec,
                      last_step => Step, set_at => Now},
            case save(S, Owner) of
                ok ->
                    _ = audit_log:append(maps:get(name, P), <<"owner.set">>, maps:get(name, P),
                                         #{replaced => maps:get(owner, S) =/= undefined}),
                    {reply, ok, S#{owner := Owner, pending := undefined, failures := 0, locked_until := 0}};
                {error, Why} ->
                    {reply, {error, iolist_to_binary(io_lib:format("cannot save: ~0p", [Why]))}, S}
            end;
        false -> {reply, {error, <<"the setup expired: begin again">>}, S#{pending := undefined}};
        error -> {reply, {error, <<"that code does not fit the new secret: check the app and try the next code">>}, S}
    end;
handle_call({confirm, _}, _From, S) ->
    {reply, {error, <<"begin the setup first">>}, S};

handle_call({login, Name, Password, Code}, _From, #{locked_until := L} = S) ->
    Now = now_ms(S),
    case L > Now of
        true -> {reply, {error, {locked, (L - Now) div 1000 + 1}}, S};
        false -> login(Name, Password, Code, S#{locked_until := 0})
    end;
handle_call(_Req, _From, S) ->
    {reply, {error, unknown_request}, S}.

handle_cast(_Msg, S) -> {noreply, S}.
handle_info(_Msg, S) -> {noreply, S}.
terminate(_Reason, _S) -> ok.
code_change(_Old, S, _Extra) -> {ok, S}.

%% -- Internal -----------------------------------------------------------------

login(Name, Password, Code, #{owner := undefined, dummy := D} = S) ->
    _ = password_ok(Password, D),
    _ = Name, _ = Code,
    {reply, {error, not_configured}, S};
login(Name, Password, Code, #{owner := #{name := N, password := PW, totp := Sec, last_step := Last} = O} = S) ->
    PassOk = password_ok(Password, PW),                       %% always in full
    NameOk = crypto:hash_equals(crypto:hash(sha256, Name), crypto:hash(sha256, N)),
    Now = now_ms(S),
    CodeOk = case PassOk andalso NameOk of
        true -> antodon_totp:check(Sec, Code, Now div 1000, Last);
        false -> error
    end,
    case CodeOk of
        {ok, Step} ->
            O1 = O#{last_step => Step},
            _ = save(S, O1),
            _ = audit_log:append(N, <<"owner.login">>, N, #{}),
            {reply, {ok, N}, S#{owner := O1, failures := 0}};
        error ->
            F = maps:get(failures, S) + 1,
            Why = case {PassOk andalso NameOk, Code} of
                {true, _} -> <<"wrong or used code">>;
                _ -> <<"wrong name or password">>
            end,
            case F >= ?MAX_FAILURES of
                true ->
                    _ = audit_log:append(null, <<"owner.login_locked">>, null, #{failures => F, minutes => ?LOCK_MS div 60_000}),
                    logger:warning("[antodon_owner] ~b failed sign-ins: locked for ~b minutes", [F, ?LOCK_MS div 60_000]),
                    {reply, {error, bad_credentials}, S#{failures := 0, locked_until := Now + ?LOCK_MS}};
                false ->
                    _ = audit_log:append(null, <<"owner.login_failed">>, null, #{reason => Why, failures => F}),
                    {reply, {error, bad_credentials}, S#{failures := F}}
            end
    end.

%% The owner file's contents.
-spec encode(map()) -> binary().
encode(Owner) -> term_to_binary(Owner).

-spec decode(binary()) -> {ok, map()} | error.
decode(Bin) ->
    Term = try binary_to_term(Bin, [safe])
           catch _:_ ->
               %% the first format: an Erlang term as text
               case erl_scan:string(binary_to_list(Bin)) of
                   {ok, Toks, _} -> case erl_parse:parse_term(Toks) of {ok, T} -> T; _ -> bad end;
                   _ -> bad
               end
           end,
    case Term of
        #{name := _, password := _, totp := _} = O -> {ok, O};
        _ -> error
    end.

valid_name(N) when is_binary(N) ->
    byte_size(N) >= 1 andalso byte_size(N) =< 64 andalso
        re:run(N, <<"^[A-Za-z0-9._-]+$">>, [{capture, none}]) =:= match;
valid_name(_) -> false.

valid_password(P) when is_binary(P) -> string:length(P) >= ?MIN_PASSWORD andalso byte_size(P) =< 1024;
valid_password(_) -> false.

save(#{file := undefined}, _) -> ok;
save(#{file := File}, Owner) ->
    Tmp = File ++ ".tmp",
    try
        ok = filelib:ensure_dir(File),
        ok = file:write_file(Tmp, <<>>),
        %% 0600 where allowed; in the node's unit file:change_mode fails
        %% (it also calls chown, which the system call filter refuses):
        %% the umask's 0640 stays, _antodon's own, in a 0750 directory
        _ = file:change_mode(Tmp, 8#600),
        ok = file:write_file(Tmp, encode(Owner)),
        ok = file:rename(Tmp, File)
    catch _:E -> {error, E}
    end.

dir() ->
    case [V || E <- ["ANTODON_OWNER_DIR", "AGENTS_STATS_DIR"], V <- [os:getenv(E)], is_list(V), V =/= ""] of
        [D | _] -> D;
        [] -> undefined
    end.

host() -> list_to_binary(element(2, inet:gethostname())).

now_ms(#{clock := C}) -> C().
