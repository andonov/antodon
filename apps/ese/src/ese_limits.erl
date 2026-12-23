%% ese_limits.erl
%% The limits every owner checks its state against, shared by all of them in
%% persistent_term (read without copying, so a million owners do not each
%% hold a copy): the engine's own (max_active_alerts) and its domain's
%% (ese_entity's limit_defaults/0), overridden by the app env `limits`.
-module(ese_limits).

-export([load/0, get/0, defaults/0]).

-define(KEY, {?MODULE, limits}).

defaults() ->
    maps:merge(#{max_active_alerts => 8}, (ese_entity:module()):limit_defaults()).

load() ->
    persistent_term:put(?KEY, maps:merge(defaults(), application:get_env(ese, limits, #{}))).

get() -> persistent_term:get(?KEY, defaults()).
