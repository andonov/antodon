-module(eagent_ext).
-include_lib("agents/include/agent_logging.hrl").
-export([load/0, register/1, modules/0]).
-export([tools/0, tool/1, approval_kind/1, profile_sections/0, routes/0, public_prefixes/0, client_paths/0,
         children/0, event_handlers/0, notify_channel/1, notify_wanted/1, operator_sections/0, public_tools/0, read_only_tools/0, sign_in/1, v1_paths/0]).

%% eAgent's extension points: what a domain brings to the core, so that the core names
%% none of them. A domain (commerce, the market, the Averato network, a security
%% product's own) is a module with the behaviour below; the core asks this registry,
%% never the domain.
%%
%% An extension module is listed in the app env `agents`, `extensions`, or registered at
%% run time (register/1). A listed module that is not in the release (its app left out)
%% is skipped, with a line in the log: a release has the domains it includes.
%%
%% extension() returns a map, each key optional:
%%   tools            [{Name :: atom(), Schema :: map(), Run :: {M, F}}], or with a fourth
%%                    element #{read_only => true}: a tool for the instances, its schema in
%%                    the built-in tools' form; M:F(Name, Args) runs it, in the caller; a
%%                    read-only one may be learned by the fast path
%%   approval_kinds   [{Kind :: binary(), Module}]: an approval of that kind, decided:
%%                    Module:approved(Action) -> {Status, Out}, Module:rejected(Action)
%%   profile_sections [{Section :: binary(), {M, F}, Description :: binary()}]: a profile's
%%                    section, valid when M:F(Value) is true (as the built-in sections);
%%                    Description says what it takes, for the refusal
%%   operator_sections [Section :: binary()]: profile sections only the operator sets: a
%%                    client token's save keeps the stored value, and a client's template
%%                    may not carry one (what reaches beyond its instances, e.g. the node's directories)
%%   routes           [{Path, Handler, Opts}]: web routes, matched before the core's
%%   public_prefixes  [binary()]: paths that need no token (the handler checks its own)
%%   client_paths     [{[binary()], [Method :: binary()]}]: paths, as their first segments,
%%                    a client token may use with those methods (its own instances only:
%%                    the handler keeps to its prefix)
%%   children         [supervisor:child_spec()]: started under agents' supervisor
%%   public_tools     [Name :: binary()]: its tools that a public chat may use (they only read
%%                    and reach no person)
%%   event_handlers   [{M, F}]: M:F(Event) for every event eAgent emits (eagent_events),
%%                    in the emitter's process: keep it short, or hand it on
%%   notify_channels  [{Channel :: atom(), {M, F}}]: where a follow-up's answer goes when
%%                    its notify is {Channel, ...}: M:F(Notify, Answer) (eagent_followups)
%%   notify_filters   [{M, F}]: is an event worth telling the owner (by mail, in the
%%                    Averato Messenger)? M:F(Event) -> boolean(); every filter must say
%%                    true. A product with many routine alerts (a blocked attacker each)
%%                    keeps its owners' phones for what needs them
%%   sign_in          {M, F}: the sign-in page for a browser without a session, M:F(Req) ->
%%                    a path, or default (the token's page, /login); the first that answers
%%   v1_paths         [{Top :: binary(), Internal :: binary()}]: /api/v1/<Top> is the handlers'
%%                    Internal path (eagent_api_v1)
%% Approval kinds: Module:approved/2 and rejected/2, given the whole approval as the second
%% argument, are used when exported; an {error, Text} from approved is the result as given.
%%
%% Routes and children are read when the node starts; tools, approval kinds and profile
%% sections may also be registered later (register/1).

-callback extension() -> map().

-define(KEY, {?MODULE, registry}).
-define(DEFAULT, [eagent_ext_averato, eagent_ext_market, eagent_ext_commerce, eagent_ext_files, eagent_ext_sandbox, eagent_ext_ncm]).

%% The listed extensions, read once (agent_sup, before its children).
load() ->
    persistent_term:put(?KEY, #{modules => [], map => #{}}),
    lists:foreach(fun register/1, application:get_env(agents, extensions, ?DEFAULT)),
    ok.

%% One extension more: its tools, approval kinds and profile sections take effect at
%% once; routes and children only when the node starts again.
register(Mod) ->
    _ = code:ensure_loaded(Mod),
    case erlang:function_exported(Mod, extension, 0) of
        false ->
            ?LOG_NOTICE("[ext] ~p is not in this release: skipped", [Mod]),
            {error, not_loaded};
        true ->
            #{modules := Ms, map := M} = registry(),
            case lists:member(Mod, Ms) of
                true -> ok;
                false ->
                    E = maps:map(fun(sign_in, {_, _} = MF) -> [MF]; (_, V) -> V end, Mod:extension()),
                    persistent_term:put(?KEY, #{modules => Ms ++ [Mod],
                                                map => maps:merge_with(fun(_, A, B) -> A ++ B end, M, E)}),
                    ?LOG_INFO("[ext] ~p: ~p", [Mod, maps:keys(E)]),
                    ok
            end
    end.

modules() -> maps:get(modules, registry()).

tools() -> part(tools).

%% The registered tool of that name: {Schema, {M, F}}, or none.
tool(Name) ->
    N = to_atom(Name),
    case [{S, R} || T0 <- tools(), {T, S, R} <- [{element(1, T0), element(2, T0), element(3, T0)}], T =:= N] of
        [X | _] -> X;
        [] -> none
    end.

%% The module that carries out a decided approval of that kind, or none.
approval_kind(Kind) ->
    case lists:keyfind(Kind, 1, part(approval_kinds)) of
        {_, Mod} -> Mod;
        false -> none
    end.

profile_sections() -> part(profile_sections).
operator_sections() -> part(operator_sections).
routes() -> part(routes).
public_prefixes() -> part(public_prefixes).
client_paths() -> part(client_paths).
children() -> part(children).
event_handlers() -> part(event_handlers).
public_tools() -> part(public_tools).

%% The tools an extension says only read (the fast path may learn from them).
read_only_tools() ->
    [atom_to_binary(N) || {N, _, _, #{read_only := true}} <- tools()].

%% A browser without a session: an extension's sign-in page for it, or default.
sign_in(Req) ->
    lists:foldl(fun({M, F}, default) -> case catch M:F(Req) of P when is_binary(P) -> P; _ -> default end;
                   (_, Found) -> Found
                end, default, [MF || MF <- part(sign_in)]).

v1_paths() -> part(v1_paths).

%% Is the event worth a notification? Every notify filter must say so; a filter that
%% fails says yes (a lost alert is worse than an extra one).
-spec notify_wanted(map()) -> boolean().
notify_wanted(Event) ->
    lists:all(fun({M, F}) ->
                  try M:F(Event) of
                      false -> false;
                      _ -> true
                  catch C:E ->
                      logger:warning("[eagent_ext] notify filter ~s:~s failed: ~0p:~0p", [M, F, C, E]),
                      true
                  end
              end, part(notify_filters)).

%% The handler of a follow-up's notify channel, or none.
notify_channel(Channel) ->
    case lists:keyfind(Channel, 1, part(notify_channels)) of
        {_, MF} -> MF;
        false -> none
    end.

part(K) -> maps:get(K, maps:get(map, registry()), []).

registry() ->
    case persistent_term:get(?KEY, undefined) of
        undefined -> load(), persistent_term:get(?KEY);
        R -> R
    end.

to_atom(N) when is_atom(N) -> N;
to_atom(N) when is_binary(N) ->
    try binary_to_existing_atom(N) catch error:badarg -> undefined end.
