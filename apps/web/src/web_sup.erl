%% web_sup.erl — the one HTTP/WebSocket listener (nova_frontend_sup) and the
%% Gitea sign-in sessions it checks (eagent_sessions).
-module(web_sup).
-behaviour(supervisor).
-export([start_link/0, init/1]).

start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    {ok, {#{strategy => one_for_one, intensity => 3, period => 30},
          [#{id => eagent_jobs, start => {eagent_jobs, start_link, []},
             restart => permanent, shutdown => 5000, type => worker, modules => [eagent_jobs]},
           #{id => eagent_sessions, start => {eagent_sessions, start_link, []},
             restart => permanent, shutdown => 5000, type => worker, modules => [eagent_sessions]},
           #{id => nova_frontend_sup, start => {nova_frontend_sup, start_link, []},
             restart => permanent, shutdown => infinity, type => supervisor,
             modules => [nova_frontend_sup]}]}}.
