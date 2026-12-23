%% eagent_pq_none: the default ML-DSA backend, until the real one is plugged
%% in (the agents application's `pq_backend'). It refuses everything, so a
%% hybrid statement is neither signed nor accepted without ML-DSA: fail closed.
-module(eagent_pq_none).
-behaviour(eagent_pq).
-export([keygen/0, sign/3, verify/4]).

keygen() -> {error, no_ml_dsa}.
sign(_, _, _) -> {error, no_ml_dsa}.
verify(_, _, _, _) -> {error, no_ml_dsa}.
