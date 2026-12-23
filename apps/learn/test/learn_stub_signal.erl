-module(learn_stub_signal).
-behaviour(learn_signal).
-include("learn.hrl").
-export([evaluate/1]).

evaluate(#trace{final_output = undefined}) ->
    #outcome{status = failure, score = 0.0, signal_source = <<"stub">>};
evaluate(#trace{final_output = <<>>}) ->
    #outcome{status = failure, score = 0.0, signal_source = <<"stub">>};
evaluate(_Trace) ->
    #outcome{status = success, score = 0.9, signal_source = <<"stub">>,
             reasoning = <<"stub always succeeds">>}.
