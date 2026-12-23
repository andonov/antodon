%% ese_run.erl
%% A run's clock under the application's supervisor (REC-006). With a
%% checkpoint, a clock that crashes is started again from it: the same run,
%% the next clock epoch, the committed time, every scheduled event; paused
%% until run/0 or step/1. Without a checkpoint a crashed clock could only
%% start from zero, so it is not restarted at all.
-module(ese_run).

-export([start_clock/1, stop_clock/0]).

start_clock(Opts) ->
    Restart = case maps:get(checkpoint, Opts, undefined) of
        undefined -> temporary;
        _ -> permanent
    end,
    supervisor:start_child(ese_sup, #{id => ese_clock, start => {ese_clock, start_link, [Opts]},
                                        restart => Restart, shutdown => 5000}).

stop_clock() ->
    _ = supervisor:terminate_child(ese_sup, ese_clock),
    supervisor:delete_child(ese_sup, ese_clock).
