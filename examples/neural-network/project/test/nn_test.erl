%%% nn_test.erl: the network's tests; each card adds its own.
-module(nn_test).
-include_lib("eunit/include/eunit.hrl").

%% Floats equal to within 1.0e-6.
-define(close(A, B), ?assert(abs((A) - (B)) < 1.0e-6)).
