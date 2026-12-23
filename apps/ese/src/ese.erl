%% ese.erl
%% The entities of one eSE node: starting their owners, finding them, counting them.
%%
%% Entities are spread over the partitions (app env `partitions`) by a hash
%% of their id. Each partition has its own supervisor (ese_part_sup), so no
%% single process supervises or restarts all of them (§5.3, §16.2). The id ->
%% pid lookup is one ETS table written by each owner itself when it starts,
%% so a restarted owner is found again without asking anyone; each partition
%% also has its own table of its members, which its stepper (ese_stepper)
%% walks on every clock step.
-module(ese).

-export([start_entity/1, whereis/1, register/2, forget/1, count/0, partition/1, partitions/0, members/1]).
-export([cache_names/0, store_table/1]).

-define(TAB, ese_owners).

%% Start the owner of one entity: an ese_owner of the domain's entity
%% (ese_entity:module/0), from the domain's Spec with its id.
-spec start_entity(map()) -> {ok, pid()} | {error, term()}.
start_entity(#{id := Id} = Spec) ->
    ese_keeper:start_owner(partition(Id), Spec).

-spec whereis(binary()) -> pid() | undefined.
whereis(Id) ->
    %% undefined too when the swarm is not running (a stopped run: no table)
    case catch ets:lookup(?TAB, Id) of
        [{_, Pid}] -> Pid;
        _ -> undefined
    end.

%% Called by an owner as it starts (and starts again). One live owner per id:
%% a second one is refused; a restarted owner replaces its dead predecessor.
register(Id, Pid) ->
    Free = case ets:insert_new(?TAB, {Id, Pid}) of
        true -> true;
        false ->
            case ets:lookup(?TAB, Id) of
                [{_, Pid}] -> true;
                [{_, Old}] -> not is_process_alive(Old);
                [] -> true
            end
    end,
    case Free of
        true ->
            ets:insert(?TAB, {Id, Pid}),
            ets:insert(members(partition(Id)), {Id, Pid}),
            ok;
        false ->
            {error, already_running}
    end.

%% An entity that no longer exists (a provisioning rolled back): out of the
%% lookup, the members and the store.
forget(Id) ->
    ets:delete(?TAB, Id),
    ets:delete(members(partition(Id)), Id),
    ese_store:delete(Id).

%% The ETS table of a partition's members, {Id, Pid}.
members(N) -> element(N + 1, element(1, names())).

%% A partition's store table (ese_store).
store_table(N) -> element(N + 1, element(2, names())).

%% The partition count and the tables' names, computed once when the application
%% starts (ese_sup), not on every call on the hot paths.
-define(NAMES, {?MODULE, names}).
cache_names() ->
    P = application:get_env(ese, partitions, 64),
    T = fun(Prefix) -> list_to_tuple([list_to_atom(Prefix ++ integer_to_list(N)) || N <- lists:seq(0, P - 1)]) end,
    persistent_term:put(?NAMES, {T("ese_members_"), T("ese_store_"), P}).

names() ->
    case persistent_term:get(?NAMES, undefined) of
        undefined -> cache_names(), persistent_term:get(?NAMES);
        Names -> Names
    end.

count() -> ets:info(?TAB, size).

partition(Id) -> erlang:phash2(Id, partitions()).

partitions() -> element(3, names()).
