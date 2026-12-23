%% stem_agent_app.erl — the STEM pieces eagent uses: the phase-status
%% tracker (eagent_pipeline reports each run's phases) and the tools'
%% circuit breaker (stem_agent_sup).
-module(stem_agent_app).
-behaviour(application).
-export([start/2, stop/1]).

start(_Type, _Args) ->
    stem_agent_sup:start_link().

stop(_State) ->
    ok.
