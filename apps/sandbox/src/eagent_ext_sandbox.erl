-module(eagent_ext_sandbox).
-behaviour(eagent_ext).
-export([extension/0]).

%% The code sandbox as an extension of eAgent's core (eagent_ext): the run_code tool
%% (a short program in the sandbox, for profiles that list it) and the sandbox's web
%% socket. A release without the sandbox app has neither.
extension() ->
    #{tools => [{run_code, eagent_run_code:tool_schema(), {eagent_run_code, tool}}],
      %% it only computes, and reaches no person
      public_tools => [<<"run_code">>],
      v1_paths => [{<<"sandbox">>, <<"/api/v2/sandbox">>}, {<<"run_code">>, <<"/api/eagents/run_code">>}],
      routes => [{"/ws/sandbox", nova_sandbox_ws_handler, []},
                 %% its examples (code runs themselves: /ws/sandbox)
                 {"/api/v2/sandbox/examples",         sandbox_examples_handler, []},
                 {"/api/v2/sandbox/examples/:id",     sandbox_examples_handler, []},
                 {"/api/v2/sandbox/examples/:id/run", sandbox_examples_handler, []}]}.
