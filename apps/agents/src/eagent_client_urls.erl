%% eagent_client_urls.erl — the URLs client teams may have eagent call: an
%% instance's api_base_url (device_api) and their webhooks.
%%
%% Allowed: a URL under a prefix the operator set (AGENTS_CLIENT_API_URLS,
%% comma-separated, all clients) or approved for that client (a proposal
%% decided on the dashboard: propose/3, eagent_approvals kind api_url).
%% Approved prefixes are kept in an ETS table snapshotted with the stats.
-module(eagent_client_urls).
-behaviour(gen_server).

-export([start_link/0, allowed/2, list/1, propose/3, approve/2, revoke/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(TAB, eagent_client_urls).   %% {{Client, Prefix}, #{by, at, approval}}

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% May Client (its name; operator = undefined) have eagent call Url?
-spec allowed(binary() | undefined, binary()) -> boolean().
allowed(undefined, _Url) -> true;
allowed(Client, Url) when is_binary(Url) ->
    lists:any(fun(P) -> string:prefix(Url, P) =/= nomatch end, prefixes(Client));
allowed(_, _) -> false.

%% Client's prefixes: [#{prefix, source (env | approved), by, at}]
-spec list(binary()) -> [map()].
list(Client) ->
    [#{prefix => P, source => env} || P <- env()] ++
    [M#{prefix => P, source => approved} || {{C, P}, M} <- catch_tab(), C =:= Client].

%% A client asks for a URL prefix: an approval request for the operator
%% (for Inst, the instance it is meant for). {ok, already_allowed} when it is.
-spec propose(binary(), binary(), binary()) -> {ok, already_allowed | map()} | {error, term()}.
propose(Client, Inst, Url) ->
    case {allowed(Client, Url), valid_prefix(Url)} of
        {true, _} -> {ok, already_allowed};
        {_, false} -> {error, {invalid, <<"api_base_url">>, <<"an http(s) URL with a host">>}};
        {false, true} ->
            eagent_approvals:request(#{instance => Inst, kind => api_url, client => Client, url => Url,
                                       summary => <<Client/binary, " asks to call ", Url/binary>>})
    end.

%% The operator approved a proposal: Client may call URLs under Prefix.
-spec approve(binary(), binary()) -> ok.
approve(Client, Prefix) -> gen_server:call(?MODULE, {approve, Client, Prefix}).

-spec revoke(binary(), binary()) -> ok.
revoke(Client, Prefix) -> gen_server:call(?MODULE, {revoke, Client, Prefix}).

%% -- gen_server ------------------------------------------------------------------

init([]) ->
    process_flag(trap_exit, true),
    Dir = ets_snapshot:usable_dir(eagent_stats:dir()),
    _ = ets_snapshot:restore(?TAB, Dir, fun() -> ets:new(?TAB, [named_table, set, protected, {read_concurrency, true}]) end),
    {ok, #{dir => Dir}}.

handle_call({approve, Client, Prefix}, _From, S) ->
    ets:insert(?TAB, {{Client, Prefix}, #{at => erlang:system_time(millisecond)}}),
    save(S),
    {reply, ok, S};
handle_call({revoke, Client, Prefix}, _From, S) ->
    ets:delete(?TAB, {Client, Prefix}),
    save(S),
    {reply, ok, S};
handle_call(_, _, S) -> {reply, {error, unknown_request}, S}.

handle_cast(_, S) -> {noreply, S}.
handle_info(_, S) -> {noreply, S}.
terminate(_, S) -> save(S).
code_change(_, S, _) -> {ok, S}.

%% -- internal ----------------------------------------------------------------------

prefixes(Client) ->
    env() ++ [P || {{C, P}, _} <- catch_tab(), C =:= Client].

env() ->
    [list_to_binary(string:trim(U)) || U <- string:split(os:getenv("AGENTS_CLIENT_API_URLS", ""), ",", all),
                                       string:trim(U) =/= ""].

valid_prefix(Url) ->
    case uri_string:parse(Url) of
        #{scheme := S, host := H} when (S =:= <<"http">> orelse S =:= <<"https">>), H =/= <<>> -> true;
        _ -> false
    end.

catch_tab() -> try ets:tab2list(?TAB) catch _:_ -> [] end.

save(#{dir := undefined}) -> ok;
save(#{dir := Dir}) -> _ = ets_snapshot:save([?TAB], Dir), ok.
