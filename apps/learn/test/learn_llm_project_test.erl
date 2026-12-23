-module(learn_llm_project_test).
-include_lib("eunit/include/eunit.hrl").

%% learn's model calls name their project, as the instances' do: pearl keys
%% them by it, and a token scoped to the instances' root admits them.
project_line_test_() ->
    {setup,
     fun() -> Old = os:getenv("EAGENT_INSTANCES_ROOT"), Old end,
     fun(false) -> os:unsetenv("EAGENT_INSTANCES_ROOT");
        (Old) -> os:putenv("EAGENT_INSTANCES_ROOT", Old)
     end,
     fun() ->
         os:putenv("EAGENT_INSTANCES_ROOT", "/home/x/instances/"),
         ?assertEqual(<<"Working directory: /home/x/instances/_learn\n">>, learn_llm:project_line()),
         os:unsetenv("EAGENT_INSTANCES_ROOT"),
         application:unset_env(agents, instances_root),
         ?assertEqual(<<>>, learn_llm:project_line())
     end}.
