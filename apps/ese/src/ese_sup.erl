%% ese_sup.erl
%% The partitions' supervisors and steppers. It also holds the owners' lookup
%% tables, so they live as long as the application, not as long as any owner.
-module(ese_sup).
-behaviour(supervisor).

-export([start_link/0]).
-export([init/1]).

start_link() -> supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    ese:cache_names(),
    _ = ets:new(ese_owners, [named_table, public, set, {read_concurrency, true}, {write_concurrency, true}]),
    ese_limits:load(),
    ese_safety:load_policy(),
    Ns = lists:seq(0, ese:partitions() - 1),
    [ets:new(ese:members(N), [named_table, public, set, {write_concurrency, true}]) || N <- Ns],
    %% the partitions' stores when not on disk (ese_store), and the quarantine
    [ets:new(list_to_atom("ese_store_" ++ integer_to_list(N)), [named_table, public, set, {write_concurrency, true}])
     || N <- Ns, ese_store:in_memory()],
    _ = ets:new(ese_quarantine, [named_table, public, set]),
    _ = ets:new(ese_mgr_epochs, [named_table, public, set]),
    _ = ets:new(ese_mgr_goals, [named_table, public, set]),
    _ = ets:new(ese_procedure_versions, [named_table, public, set]),
    _ = ets:new(ese_procedure_stats, [named_table, public, set, {write_concurrency, true}]),
    _ = ets:new(ese_managers, [named_table, public, set, {read_concurrency, true}, {write_concurrency, true}]),
    Parts = [#{id => {partition, N}, start => {ese_part_sup, start_link, [N]}, type => supervisor} || N <- Ns]
         ++ [#{id => {keeper, N}, start => {ese_keeper, start_link, [N]}} || N <- Ns]
         ++ [#{id => {managers, N}, start => {ese_mgr_sup, start_link, [N]}, type => supervisor} || N <- Ns]
         ++ [#{id => {stepper, N}, start => {ese_stepper, start_link, [N]}} || N <- Ns]
         ++ [#{id => {safety, N}, start => {ese_safety_shard, start_link, [N]}} || N <- Ns]
         ++ [#{id => ese_model, start => {ese_model, start_link, []}},
             #{id => ese_procedures, start => {ese_procedures, start_link, []}}]
         ++ [#{id => ese_metrics, start => {ese_metrics, start_link, []}}
             || application:get_env(ese, metrics, true)],
    {ok, {#{strategy => one_for_one, intensity => 5, period => 60}, Parts}}.
