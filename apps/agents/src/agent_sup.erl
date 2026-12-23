%% agent_sup.erl
%% Root supervisor for the agents application.
-module(agent_sup).
-behaviour(supervisor).

-export([start_link/0]).
-export([init/1]).

start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    ok = eagent_ext:load(),
    SupFlags = #{
        strategy  => one_for_one,
        intensity => 10,
        period    => 60
    },

    ChildSpecs = [
        %% the durable store, before every table it keeps (AGENTS_DB_FILE;
        %% without it the tables are saved as files)
        #{id => eagent_db, start => {eagent_db, start_link, []},
          restart => permanent, shutdown => 10000, type => worker, modules => [eagent_db]},

        #{id => agent_tools,
          start => {agent_tools, start_link, [#{}]},
          restart => permanent, shutdown => 5000,
          type => worker, modules => [agent_tools]},

        #{id => agent_registry,
          start => {agent_registry, start_link, [#{}]},
          restart => permanent, shutdown => 5000,
          type => worker, modules => [agent_registry]},

        #{id => agent_supervisor,
          start => {agent_supervisor, start_link, []},
          restart => permanent, shutdown => infinity,
          type => supervisor, modules => [agent_supervisor]},

        #{id => vector_knowledge_store,
          start => {vector_knowledge_store, start_link, []},
          restart => permanent, shutdown => 5000,
          type => worker, modules => [vector_knowledge_store]},

        %% documents kept whole, with their versions; indexed into the store above
        #{id => eagent_docs,
          start => {eagent_docs, start_link, []},
          restart => permanent, shutdown => 5000,
          type => worker, modules => [eagent_docs]},

        %% knowledge triples, beside the documents (the paper's semantic memory)
        #{id => eagent_triples, start => {eagent_triples, start_link, []},
          restart => permanent, shutdown => 5000, type => worker, modules => [eagent_triples]},

        %% after vector_knowledge_store: procedures index their examples there
        #{id => procedure_store,
          start => {procedure_store, start_link, []},
          restart => permanent, shutdown => 5000,
          type => worker, modules => [procedure_store]},

        %% the dashboard's run log (eagent_pipeline records into it)
        #{id => eagent_stats,
          start => {eagent_stats, start_link, []},
          restart => permanent, shutdown => 5000,
          type => worker, modules => [eagent_stats]},

        %% questions instances asked themselves for later (follow_up)
        #{id => eagent_followups,
          start => {eagent_followups, start_link, []},
          restart => permanent, shutdown => 5000,
          type => worker, modules => [eagent_followups]},

        %% the other eagent nodes, their load, where work goes (eagent_cluster)
        #{id => eagent_cluster,
          start => {eagent_cluster, start_link, []},
          restart => permanent, shutdown => 5000,
          type => worker, modules => [eagent_cluster]},

        %% owners asking each other (open questions: cycles, depth)
        #{id => eagent_owners,
          start => {eagent_owners, start_link, []},
          restart => permanent, shutdown => 5000,
          type => worker, modules => [eagent_owners]},

        %% decisions waiting for an instance's owner (writes, procedures)
        #{id => eagent_approvals,
          start => {eagent_approvals, start_link, []},
          restart => permanent, shutdown => 5000,
          type => worker, modules => [eagent_approvals]},

        %% proactive monitoring: checks each instance on a schedule
        #{id => eagent_monitor,
          start => {eagent_monitor, start_link, []},
          restart => permanent, shutdown => 5000,
          type => worker, modules => [eagent_monitor]},

        %% what happens to instances: timeline, webhooks, the URLs clients may call
        #{id => eagent_events, start => {eagent_events, start_link, []},
          restart => permanent, shutdown => 5000, type => worker, modules => [eagent_events]},
        #{id => eagent_webhooks, start => {eagent_webhooks, start_link, []},
          restart => permanent, shutdown => 5000, type => worker, modules => [eagent_webhooks]},
        #{id => eagent_client_urls, start => {eagent_client_urls, start_link, []},
          restart => permanent, shutdown => 5000, type => worker, modules => [eagent_client_urls]},

        #{id => eagent_limits, start => {eagent_limits, start_link, []},
          restart => permanent, shutdown => 5000, type => worker, modules => [eagent_limits]},
        %% what eagent learns about each caller (the Caller Profiler)
        #{id => eagent_callers, start => {eagent_callers, start_link, []},
          restart => permanent, shutdown => 5000, type => worker, modules => [eagent_callers]},
        #{id => eagent_notify, start => {eagent_notify, start_link, []},
          restart => permanent, shutdown => 5000, type => worker, modules => [eagent_notify]},
        #{id => eagent_templates, start => {eagent_templates, start_link, []},
          restart => permanent, shutdown => 5000, type => worker, modules => [eagent_templates]},

        %% the weekly learning report (and GET /api/v1/learning/report)
        #{id => eagent_learning_report, start => {eagent_learning_report, start_link, []},
          restart => permanent, shutdown => 5000, type => worker, modules => [eagent_learning_report]},

        %% golden sets: questions with checked answers, per instance
        #{id => eagent_golden,
          start => {eagent_golden, start_link, []},
          restart => permanent, shutdown => 5000,
          type => worker, modules => [eagent_golden]},

        #{id => device_metrics,
          start => {device_metrics, start_link, []},
          restart => permanent, shutdown => 5000,
          type => worker, modules => [device_metrics]},

        %% after agent_tools and device_metrics: profiles validate tool names
        #{id => device_profiles,
          start => {device_profiles, start_link, []},
          restart => permanent, shutdown => 5000,
          type => worker, modules => [device_profiles]},

        %% the one-command setup's assistant, made once (EAGENT_ASSISTANT=true)
        #{id => eagent_assistant,
          start => {eagent_assistant, start_link, []},
          restart => temporary, shutdown => 5000,
          type => worker, modules => [eagent_assistant]},

        %% counters and histograms for GET /metrics
        #{id => eagent_metrics,
          start => {eagent_metrics, start_link, []},
          restart => permanent, shutdown => 5000,
          type => worker, modules => [eagent_metrics]}
        %% model selection and local runtimes: the optional model_select app
    ],

    %% the domains' processes (eagent_ext: the Averato network's, commerce's, ...): the core
    %% names none of them, and starts those the release has, after its own
    {ok, {SupFlags, lists:flatten(ChildSpecs) ++ eagent_ext:children()}}.
