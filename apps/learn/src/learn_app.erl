%% learn_app.erl — OTP Application callback
-module(learn_app).
-behaviour(application).

-export([start/2, stop/1]).

start(_StartType, _StartArgs) ->
    learn_sup:start_link().

stop(_State) ->
    ok.
