-module(eagent_ext_averato).
-behaviour(eagent_ext).
-export([extension/0]).

%% The Averato network as an extension of eAgent's core (eagent_ext): the Messenger's API
%% (averato_handler), the agent network (a2a), memberships, pairings and their keys. Its
%% processes run only with Averato's key backend (pq_backend eagent_pq_averato), except
%% the messenger's own (eagent_averato).
extension() ->
    W = fun(M) -> #{id => M, start => {M, start_link, []}, restart => permanent, shutdown => 5000, type => worker, modules => [M]} end,
    #{tools => [{N, S, {eagent_averato_tools, tool}} || N := S <- eagent_averato_tools:schemas()],
      %% the agent network's agents it may ask (call_agent)
      profile_sections => [{<<"a2a_targets">>, {eagent_averato_tools, valid_targets},
                            <<"a list (at most 20) of {name, id: did:fvllmp:<64 hex>, url: http(s)://...}">>}],
      routes =>
          [{"/averato-agent/v1/agents/:agent",              averato_handler, agent},
           {"/averato-agent/v1/agents/:agent/messages",     averato_handler, messages},
           {"/averato-agent/v1/agents/:agent/membership",   averato_handler, membership},
           {"/averato-agent/v1/agents/:agent/membership/proof", averato_handler, membership_proof},
           %% agent to agent between members of the agent network (the core's A2A handler)
           {"/averato-agent/v1/agents/:agent/a2a",          a2a_handler,     {network, eagent_a2a_net}},
           {"/api/profiles/:id/membership",                 averato_handler, membership_admin},
           {"/api/profiles/:id/membership/public",          averato_handler, public_profile_admin},
           {"/api/profiles/:id/membership/witness",         averato_handler, witness_admin},
           {"/api/profiles/:id/publication",                averato_handler, publication_admin},
           {"/api/profiles/:id/averato-keys",               averato_handler, keys},
           {"/api/profiles/:id/averato-keys/:key",          averato_handler, keys},
           {"/api/averato/pairings",                        averato_handler, pairings}],
      %% the Messenger's API takes its own keys, which averato_handler checks
      public_prefixes => [<<"/averato-agent/">>],
      v1_paths => [{<<"averato">>, <<"/api/averato">>}],
      %% events to the owners' phones, and a follow-up's answer into its conversation
      event_handlers => [{eagent_averato, event}],
      notify_channels => [{averato, {eagent_averato, followup_answer}}],
      children =>
          [W(M) || application:get_env(agents, pq_backend, eagent_pq_none) =:= eagent_pq_averato,
                   M <- [eagent_keyd, eagent_revocations, eagent_a2a_net, eagent_upkeep]]
          ++ [W(eagent_averato)]}.
