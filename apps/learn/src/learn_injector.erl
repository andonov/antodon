%% learn_injector.erl — Injector behaviour
%%
%% Mirrors: agentlearn/injector/base.py  (Python Protocol)

-module(learn_injector).
-export([is_injector/1]).

-callback inject(
    TaskInput      :: binary(),
    StorePid       :: pid()
) -> learn:injection_result().

-spec is_injector(module()) -> boolean().
is_injector(Mod) ->
    Exports = Mod:module_info(exports),
    lists:member({inject, 2}, Exports).
