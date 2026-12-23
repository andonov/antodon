%% eagent_keyd: eagent's side of the key process, averato-pq-keyd (the
%% component shared with the Averato team, native/averato_pq/keyd).
%%
%% The key process holds every private key of this node's hybrid keys
%% (Ed25519 or P-256, with ML-DSA-65) and signs statements. It runs as its
%% own OS process, started and watched from here: the keys never enter the
%% Erlang VM, so no crash dump can hold them, and a crash in the crypto never
%% stops the node. Its keys directory and files are 0700/0600 and its socket
%% 0600: only this user can ask it. It never exports or overwrites a key.
%%
%% One JSON request per line, one JSON answer per line, over a Unix socket:
%% new (a key), pub (its public keys), sign (a statement, with its tag as the
%% ML-DSA context).
-module(eagent_keyd).
-behaviour(gen_server).

-export([start_link/0, start_link/1, new/2, pub/1, sign/2, feed/3, stop/0]).
-export([chain_new/1, chain_pub/1, chain_sign_text/2, chain_sign_tx/3]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-define(TIMEOUT, 15000).

start_link() -> start_link(#{}).
start_link(Opts) -> gen_server:start_link({local, ?MODULE}, ?MODULE, Opts, []).
stop() -> gen_server:stop(?MODULE).

%% new(Name, ed25519 | ecdsa_p256) -> {ok, Pub, Id}: a new hybrid key, kept by
%% the key process. Refused if a key of that name exists (never overwritten).
new(Name, Alg) -> call({new, Name, Alg}).
pub(Name) -> call({pub, Name}).
%% sign(Name, Statement) -> {ok, #{classical, pq}}: both signatures.
sign(Name, Statement) -> call({sign, Name, Statement}).

%% feed(Name, Add, ValidFor) -> {ok, FeedItem}: the next version of this
%% issuer key's revocation feed, kept by the key process beside the key and
%% only ever extended. Add: [#{subject, kind, reason}]; [] re-signs it fresh.
feed(Name, Add, ValidFor) -> call({feed, Name, Add, ValidFor}).

%% An agent's chain key (an Aeternity account, protocol 2.3 §9.3), apart from
%% its network key: <name>.chain.key in the keys directory. The key process is
%% the boundary: it signs only the Ledger's account-opening text, and only a
%% transaction it decodes itself and finds to be exactly the step given, on
%% the contracts pinned in <keys dir>/chain.json.
%% chain_new(Name) -> {ok, Account} (never overwrites); chain_pub(Name) -> {ok, Account}
chain_new(Name) -> call({chain_new, Name}).
chain_pub(Name) -> call({chain_pub, Name}).
%% chain_sign_text(Name, Text) -> {ok, SignatureHex}
chain_sign_text(Name, Text) -> call({chain_sign_text, Name, Text}).
%% chain_sign_tx(Name, Tx, Step) -> {ok, #{signature, sign_bytes}} (both hex).
%% Step from eagent's own records: #{step, ref, seller_account, relay_account,
%% price, fee, lock_ms} | #{step := pay, ref, amount} | ... (strings).
chain_sign_tx(Name, Tx, Step) -> call({chain_sign_tx, Name, Tx, Step}).

call(Req) ->
    try gen_server:call(?MODULE, Req, ?TIMEOUT)
    catch exit:{noproc, _} -> {error, no_keyd}
    end.

init(Opts) ->
    process_flag(trap_exit, true),
    Bin = maps:get(bin, Opts, filename:join(code:priv_dir(agents), "averato-pq-keyd")),
    Dir = maps:get(dir, Opts, default_dir()),
    Sock = maps:get(socket, Opts, Dir ++ ".sock"),
    case filelib:is_regular(Bin) of
        false -> {stop, {no_keyd_binary, Bin}};
        true ->
            _ = file:delete(Sock),
            Port = open_port({spawn_executable, Bin},
                             [{args, [Dir, Sock]}, exit_status, stderr_to_stdout, binary]),
            case connect(Sock, 50) of
                {ok, S} -> {ok, #{port => Port, sock => S, path => Sock}};
                {error, Why} -> catch port_close(Port), {stop, {keyd_not_ready, Why}}
            end
    end.

default_dir() ->
    Data = os:getenv("AGENTS_DATA_DIR", "data"),
    filename:join(Data, "keys").

connect(_Sock, 0) -> {error, timeout};
connect(Sock, N) ->
    case gen_tcp:connect({local, Sock}, 0, [local, binary, {packet, line}, {active, false},
                                            {buffer, 1 bsl 20}, {recbuf, 1 bsl 20}]) of
        {ok, S} -> {ok, S};
        {error, _} -> timer:sleep(100), connect(Sock, N - 1)
    end.

handle_call(Req, _From, #{sock := S} = St) ->
    case request(Req) of
        {error, _} = E -> {reply, E, St};
        Json ->
            Reply = case gen_tcp:send(S, [json:encode(Json), $\n]) of
                        ok ->
                            case gen_tcp:recv(S, 0, ?TIMEOUT) of
                                {ok, Line} -> answer(Req, json:decode(string:trim(Line)));
                                {error, Why} -> {error, {keyd, Why}}
                            end;
                        {error, Why} -> {error, {keyd, Why}}
                    end,
            {reply, Reply, St}
    end.

request({new, Name, Alg}) ->
    with_name(Name, fun() -> #{op => new, key => Name, kind => kind(Alg)} end);
request({pub, Name}) ->
    with_name(Name, fun() -> #{op => pub, key => Name} end);
request({feed, Name, Add, ValidFor}) when is_list(Add), is_integer(ValidFor) ->
    with_name(Name, fun() -> #{op => feed, key => Name, add => Add, valid_for => ValidFor} end);
request({sign, Name, Statement}) when is_binary(Statement) ->
    with_name(Name, fun() -> #{op => sign, key => Name, statement => Statement} end);
request({chain_new, Name}) ->
    with_name(Name, fun() -> #{op => <<"chain-new">>, key => Name} end);
request({chain_pub, Name}) ->
    with_name(Name, fun() -> #{op => <<"chain-pub">>, key => Name} end);
request({chain_sign_text, Name, Text}) when is_binary(Text) ->
    with_name(Name, fun() -> #{op => <<"chain-sign-text">>, key => Name, text => Text} end);
request({chain_sign_tx, Name, Tx, Step}) when is_binary(Tx), is_map(Step) ->
    with_name(Name, fun() -> #{op => <<"chain-sign-tx">>, key => Name, tx => Tx, step => Step} end).

%% Key names: letters, digits, '.', '_', '-' (a file name in the keys directory).
with_name(Name, F) when is_binary(Name) ->
    case re:run(Name, <<"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$">>) of
        nomatch -> {error, {bad_key_name, Name}};
        _ -> F()
    end;
with_name(Name, _) ->
    {error, {bad_key_name, Name}}.

kind(ed25519) -> <<"ed25519">>;
kind(ecdsa_p256) -> <<"ecdsa-p256">>.

alg(<<"ed25519">>) -> ed25519;
alg(<<"ecdsa-p256">>) -> ecdsa_p256.

answer({feed, _, _, _}, #{<<"ok">> := true, <<"feed">> := F}) ->
    {ok, F};
answer({C, _}, #{<<"ok">> := true, <<"account">> := A}) when C =:= chain_new; C =:= chain_pub ->
    {ok, A};
answer({chain_sign_text, _, _}, #{<<"ok">> := true, <<"signature">> := S}) ->
    {ok, S};
answer({chain_sign_tx, _, _, _}, #{<<"ok">> := true, <<"signature">> := S, <<"sign_bytes">> := B}) ->
    {ok, #{signature => S, sign_bytes => B}};
answer({sign, _, _}, #{<<"ok">> := true, <<"classical_sig">> := C, <<"ml_dsa_sig">> := Q}) ->
    {ok, #{classical => binary:decode_hex(C), pq => binary:decode_hex(Q)}};
answer(_, #{<<"ok">> := true, <<"kind">> := K, <<"classical_pub">> := C, <<"ml_dsa_pub">> := Q, <<"id">> := Id}) ->
    {ok, #{classical => {alg(K), binary:decode_hex(C)}, pq => binary:decode_hex(Q)}, Id};
answer(_, #{<<"ok">> := false, <<"error">> := E}) ->
    {error, {keyd, E}};
answer(_, Other) ->
    {error, {keyd_unexpected, Other}}.

handle_cast(_, St) -> {noreply, St}.

handle_info({Port, {exit_status, Status}}, #{port := Port} = St) ->
    {stop, {keyd_exited, Status}, St};
handle_info({Port, {data, Out}}, #{port := Port} = St) ->
    logger:warning("[keyd] ~ts", [Out]),
    {noreply, St};
handle_info(_, St) ->
    {noreply, St}.

terminate(_, #{port := Port, sock := S, path := Path}) ->
    catch gen_tcp:close(S),
    case erlang:port_info(Port, os_pid) of
        {os_pid, Pid} -> os:cmd("kill " ++ integer_to_list(Pid));
        _ -> ok
    end,
    catch port_close(Port),
    _ = file:delete(Path),
    ok;
terminate(_, _) ->
    ok.
