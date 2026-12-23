%% eagent_templates.erl — instance templates and fleets: many instances
%% (a fleet of vending machines) made from one template, seen together,
%% and what one of them learns offered to the others.
%%
%% A template: #{id, description, profile, created_at, updated_at}. Its
%% profile is an instance profile whose strings may hold placeholders:
%% {id} (the instance id), {name} and any {var} given per instance. A
%% client's templates have ids with its prefix, like its instances.
%%
%% instantiate/3 makes (or updates) each instance from the template with
%% its vars; the profile records "template". When a procedure of a fleet
%% member becomes committed, its siblings get a copy (offer/1): the steps
%% with the sibling's own device, as a progenitor, so it still needs one
%% confirmed model run there (fast_path) before it answers on its own.
-module(eagent_templates).
-behaviour(gen_server).

-export([start_link/0, put_template/2, get/1, list/1, delete/1, instantiate/3, fleet/1, offer/1]).
-export([fill/2]).   %% pure, for tests
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).
-compile({no_auto_import, [get/1]}).

-define(TAB, eagent_templates).
-define(MAX_BATCH, 200).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

-spec put_template(binary(), map()) -> {ok, map()} | {error, term()}.
put_template(Id, #{<<"profile">> := P} = Spec) when is_map(P) ->
    case device_metrics:valid_name(Id) of
        false -> {error, {invalid, <<"id">>, <<"use 1-128 of A-Z a-z 0-9 _ . : -">>}};
        true ->
            %% the profile must be valid once filled in
            Probe = fill(P#{<<"id">> => <<"{id}">>}, maps:merge(placeholder_vars(P), #{<<"id">> => <<"probe-x">>})),
            case Probe of
                {ok, Filled} ->
                    case device_profiles:validate(Filled#{<<"id">> => <<"probe-x">>}) of
                        {ok, _} ->
                            T = #{<<"id">> => Id, <<"profile">> => maps:remove(<<"id">>, P),
                                  <<"description">> => maps:get(<<"description">>, Spec, null)},
                            gen_server:call(?MODULE, {put, T});
                        {error, {invalid, F, Why}} -> {error, {invalid, <<"profile.", F/binary>>, Why}}
                    end;
                Err -> Err
            end
    end;
put_template(_, _) ->
    {error, {invalid, <<"profile">>, <<"a profile (object) with {placeholders}">>}}.

-spec get(binary()) -> {ok, map()} | not_found.
get(Id) ->
    case ets:lookup(?TAB, Id) of [{_, T}] -> {ok, T}; [] -> not_found end.

%% Templates whose id starts with Prefix (<<>>: all).
-spec list(binary()) -> [map()].
list(Prefix) ->
    lists:sort(fun(A, B) -> maps:get(<<"id">>, A) =< maps:get(<<"id">>, B) end,
               [T || {Id, T} <- catch_tab(), prefixed(Id, Prefix)]).

-spec delete(binary()) -> ok | not_found.
delete(Id) -> gen_server:call(?MODULE, {delete, Id}).

%% Make or update instances from template Tid: Items [#{<<"id">>, <<"vars">>?}].
%% Check(Profile) -> ok | {error, Field, Why} is applied to each (a client's
%% limits). Results per instance: #{id, status (created | updated | error), ...}.
-spec instantiate(binary(), [map()], fun((map()) -> ok | {error, binary(), binary()})) ->
    {ok, [map()]} | {error, term()}.
instantiate(Tid, Items, Check) when is_list(Items), length(Items) =< ?MAX_BATCH ->
    case get(Tid) of
        not_found -> {error, not_found};
        {ok, #{<<"profile">> := P}} ->
            {ok, [one(Tid, P, Item, Check) || Item <- Items]}
    end;
instantiate(_, _, _) ->
    {error, {invalid, <<"instances">>, <<"a list of at most 200 {id, vars}">>}}.

one(Tid, P, #{<<"id">> := Id} = Item, Check) when is_binary(Id) ->
    Vars0 = case maps:get(<<"vars">>, Item, #{}) of V when is_map(V) -> V; _ -> #{} end,
    Vars = maps:merge(#{<<"name">> => Id}, Vars0#{<<"id">> => Id}),
    Existed = element(1, catch device_profiles:get_profile(Id)) =:= ok,
    case fill(P, Vars) of
        {ok, Filled} ->
            Profile = Filled#{<<"id">> => Id, <<"template">> => Tid},
            case Check(Profile) of
                {error, F, Why} -> #{id => Id, status => error, field => F, reason => Why};
                ok ->
                    case device_profiles:put_profile(Profile) of
                        {ok, _} -> #{id => Id, status => case Existed of true -> updated; false -> created end};
                        {error, {invalid, F, Why}} -> #{id => Id, status => error, field => F, reason => Why};
                        {error, R} -> #{id => Id, status => error, reason => fmt(R)}
                    end
            end;
        {error, {missing_vars, Ms}} ->
            #{id => Id, status => error, field => <<"vars">>, reason => <<"missing: ", (join(Ms))/binary>>}
    end;
one(_, _, Item, _) ->
    #{id => null, status => error, reason => <<"each item needs an id">>, item => Item}.

%% The fleet: each instance made from Tid with its health and figures.
-spec fleet(binary()) -> [map()].
fleet(Tid) ->
    Stats = case catch eagent_stats:summary(#{window_ms => 86_400_000}) of
        #{instances := L} -> maps:from_list([{I, S} || #{id := I} = S <- L]);
        _ -> #{}
    end,
    [begin
         S = maps:get(Id, Stats, #{}),
         #{id => Id, name => maps:get(<<"name">>, P, Id),
           health => catch_map(fun() -> eagent_owners:health(Id) end),
           runs_24h => maps:get(runs, S, 0), local_share => maps:get(local_share, S, null),
           procedures => maps:get(procedures, S, #{}),
           metrics => [maps:with([metric, last_value, last_ts], M)
                       || M <- catch_list(fun() -> device_metrics:list_metrics(Id) end)]}
     end || #{<<"id">> := Id} = P <- members(Tid)].

%% A procedure became committed: offer it to the instance's siblings.
-spec offer(map()) -> [binary()].
offer(#{<<"instance">> := Inst, <<"kind">> := <<"steps">>, <<"steps">> := Steps} = Proc) ->
    case catch device_profiles:get_profile(Inst) of
        {ok, #{<<"template">> := Tid}} ->
            [Sib || #{<<"id">> := Sib} <- members(Tid), Sib =/= Inst,
                    fast_path:adopt(Sib, Proc#{<<"steps">> => [retarget(S, Inst, Sib) || S <- Steps]}, Inst) =:= ok];
        _ -> []
    end;
offer(_) ->
    [].

%% -- pure -----------------------------------------------------------------------

%% Fill the placeholders of every string in a profile: {ok, Profile} or
%% {error, {missing_vars, Names}}.
-spec fill(term(), map()) -> {ok, term()} | {error, {missing_vars, [binary()]}}.
fill(Term, Vars) ->
    Missing = lists:usort([V || V <- placeholders(Term), not maps:is_key(V, Vars)]),
    case Missing of
        [] -> {ok, subst(Term, Vars)};
        _ -> {error, {missing_vars, Missing}}
    end.

placeholders(B) when is_binary(B) ->
    case re:run(B, <<"\\{([a-z_][a-z0-9_]*)\\}">>, [global, {capture, [1], binary}]) of
        {match, Ms} -> [M || [M] <- Ms];
        nomatch -> []
    end;
placeholders(M) when is_map(M) -> lists:append([placeholders(V) || V <- maps:values(M)]);
placeholders(L) when is_list(L) -> lists:append([placeholders(V) || V <- L]);
placeholders(_) -> [].

subst(B, Vars) when is_binary(B) ->
    maps:fold(fun(K, V, Acc) -> binary:replace(Acc, <<"{", K/binary, "}">>, to_bin(V), [global]) end, B, Vars);
subst(M, Vars) when is_map(M) -> maps:map(fun(_, V) -> subst(V, Vars) end, M);
subst(L, Vars) when is_list(L) -> [subst(V, Vars) || V <- L];
subst(X, _) -> X.

placeholder_vars(P) -> maps:from_list([{V, <<"x">>} || V <- placeholders(P)]).

%% -- gen_server -------------------------------------------------------------------

init([]) ->
    process_flag(trap_exit, true),
    Dir = ets_snapshot:usable_dir(eagent_stats:dir()),
    _ = ets_snapshot:restore(?TAB, Dir, fun() -> ets:new(?TAB, [named_table, set, protected, {read_concurrency, true}]) end),
    {ok, #{dir => Dir}}.

handle_call({put, #{<<"id">> := Id} = T}, _From, S) ->
    Now = erlang:system_time(millisecond),
    Created = case ets:lookup(?TAB, Id) of [{_, #{<<"created_at">> := C}}] -> C; [] -> Now end,
    T1 = T#{<<"created_at">> => Created, <<"updated_at">> => Now},
    ets:insert(?TAB, {Id, T1}),
    save(S),
    {reply, {ok, T1}, S};
handle_call({delete, Id}, _From, S) ->
    case ets:member(?TAB, Id) of
        true -> ets:delete(?TAB, Id), save(S), {reply, ok, S};
        false -> {reply, not_found, S}
    end;
handle_call(_, _, S) -> {reply, {error, unknown_request}, S}.

handle_cast(_, S) -> {noreply, S}.
handle_info(_, S) -> {noreply, S}.
terminate(_, S) -> save(S).
code_change(_, S, _) -> {ok, S}.

%% -- internal ---------------------------------------------------------------------

members(Tid) ->
    [P || #{<<"id">> := Id} <- catch_list(fun device_profiles:list_profiles/0),
          {ok, #{<<"template">> := T} = P} <- [catch device_profiles:get_profile(Id)], T =:= Tid].

%% a step of one member, for another: its own device id wherever the
%% first one's appears in the arguments
retarget(#{<<"args">> := A} = S, From, To) ->
    S#{<<"args">> => maps:map(fun(_, V) when V =:= From -> To; (_, V) -> V end, A)}.

prefixed(_, <<>>) -> true;
prefixed(I, P) -> byte_size(I) > byte_size(P) andalso binary:part(I, 0, byte_size(P)) =:= P.

to_bin(V) when is_binary(V) -> V;
to_bin(V) when is_integer(V) -> integer_to_binary(V);
to_bin(V) when is_float(V) -> float_to_binary(V, [short]);
to_bin(V) -> iolist_to_binary(io_lib:format("~0p", [V])).

join(L) -> iolist_to_binary(lists:join(<<", ">>, L)).
fmt(T) -> iolist_to_binary(io_lib:format("~0P", [T, 6])).
catch_tab() -> try ets:tab2list(?TAB) catch _:_ -> [] end.
catch_list(F) -> try F() of L when is_list(L) -> L; _ -> [] catch _:_ -> [] end.
catch_map(F) -> try F() of M when is_map(M) -> M; _ -> #{} catch _:_ -> #{} end.

save(#{dir := undefined}) -> ok;
save(#{dir := Dir}) -> _ = ets_snapshot:save([?TAB], Dir), ok.
