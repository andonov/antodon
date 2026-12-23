%% eagent_router.erl — every route the one listener serves (nova_frontend_sup).
%% Every path needs a token (nova_auth) except /health and /api/health.
%% /api/v1/... reaches these same routes (eagent_api_v1 rewrites it first).
-module(eagent_router).
-export([dispatch/0, routes/0]).

-spec dispatch() -> list().
dispatch() ->
    [{'_', routes()}].

-spec routes() -> list().
routes() ->
    %% the domains' routes first (eagent_ext: the Averato network's, the market's,
    %% commerce's): each is more specific than the core's (:action, :what)
    eagent_ext:routes() ++ pages() ++ api() ++ [%% anything else under /api: a JSON 404
                         {"/api/[...]", api_not_found_handler, []}].

%% The dashboard and the other pages (static files).
pages() ->
    [{"/",              eagent_home_handler, []}] ++
    %% the public chat (no sign-in) and the sign-in page
    [{"/public/chat/:id", cowboy_static, {priv_file, web, "static/public/index.html"}},
     {"/public/[...]", cowboy_static, {priv_dir, web, "static/public"}},
     {"/login", cowboy_static, {priv_file, web, "static/login/index.html"}},
     {"/login/[...]", cowboy_static, {priv_dir, web, "static/login"}}] ++
    lists:append([[{"/" ++ P, cowboy_static, {priv_file, web, "static/" ++ P ++ "/index.html"}},
                   {"/" ++ P ++ "/[...]", cowboy_static, {priv_dir, web, "static/" ++ P}}]
                  || P <- ["eagents", "examples", "sandbox", "ncm"]]).

api() ->
    [
     %% health (no token)
     {"/health",                                health_handler,          []},
     {"/api/health",                            health_handler,          []},

     %% signing in with Gitea (no token needed)
     {"/auth/:action",                          auth_handler,            []},

     %% the operator's maintenance (backup of the store)
     {"/api/admin/:action",                     admin_handler,           []},

     %% who the token is (operator, or a client team and its prefix)
     {"/api/whoami",                            whoami_handler,          []},
     %% the Caller Profiler's profiles (eagent_callers)
     {"/api/callers",                           callers_handler,         []},
     {"/api/callers/:id",                       callers_handler,         []},
     %% the instances as A2A agents (A2A 1.0, JSON-RPC)
     {"/.well-known/agent-card.json",           a2a_handler,             []},
     {"/a2a",                                   a2a_handler,             []},
     {"/a2a/:id",                               a2a_handler,             []},
     {"/a2a/:id/.well-known/agent-card.json",   a2a_handler,             []},

     %% Prometheus metrics (operator token or AGENTS_METRICS_TOKEN)
     {"/metrics",                               metrics_handler,         []},

     %% the API's description (OpenAPI 3)
     {"/api/v1/openapi.json",                   cowboy_static,           {priv_file, web, "openapi.json"}},

     %% instances: profiles, chat, feedback, procedures (device_profiles_handler)
     {"/api/profiles",                          device_profiles_handler, []},
     {"/api/profiles/:id",                      device_profiles_handler, []},
     {"/api/profiles/:id/:action",              device_profiles_handler, []},
     {"/api/profiles/:id/:action/:sub",         device_profiles_handler, []},

     %% metrics from devices and components
     {"/api/devices",                           device_metrics_handler,  []},
     {"/api/devices/:device/metrics",           device_metrics_handler,  []},

     %% documentation (knowledge domains)
     {"/api/knowledge/vector/index",            vector_kb_handler,       []},
     {"/api/knowledge/vector/ingest",           vector_kb_handler,       []},
     {"/api/knowledge/vector/search",           vector_kb_handler,       []},
     {"/api/knowledge/vector/domains",          vector_kb_handler,       []},
     {"/api/knowledge/vector/:domain/stats",    vector_kb_handler,       []},
     {"/api/knowledge/vector/:domain/sources",  vector_kb_handler,       []},
     {"/api/knowledge/vector/:domain/triples/:tid", vector_kb_handler,   []},
     %% documents kept whole, with versions (before :domain/:id)
     {"/api/knowledge/vector/:domain/docs",     documents_handler,       []},
     {"/api/knowledge/vector/:domain/docs/:doc", documents_handler,      []},
     {"/api/knowledge/vector/:domain/docs/:doc/:action", documents_handler, []},
     {"/api/knowledge/vector/:domain/docs/:doc/:action/:version", documents_handler, []},
     {"/api/knowledge/vector/:domain/:id",      vector_kb_handler,       []},
     {"/api/knowledge/vector/:domain",          vector_kb_handler,       []},

     %% dashboard data: statistics, alerts, approvals, runs, map, tools, examples
     {"/api/eagents/stats",                     eagent_stats_handler,    []},
     %% the eagent nodes and their load (eagent_cluster)
     {"/api/cluster",                           cluster_handler,         []},
     %% formal_check and run_code without an instance (operator level)
     {"/api/eagents/prove",                     direct_tools_handler,    prove},
     {"/api/eagents/run_code",                  direct_tools_handler,    run_code},
     {"/api/eagents/:what",                     eagent_monitor_handler,  []},
     {"/api/eagents/:what/:id/:action",         eagent_monitor_handler,  []},
     {"/api/learning",                          learning_handler,        []},
     {"/api/learning/report",                   learning_handler,        report},
     {"/api/learning/archive",                  learning_handler,        archive},

     %% webhooks: events pushed to a team's (or the operator's) endpoints
     {"/api/webhooks",                          webhooks_handler,        []},
     {"/api/webhooks/:id",                      webhooks_handler,        []},
     {"/api/webhooks/:id/:action",              webhooks_handler,        []},

     %% instance templates and fleets
     {"/api/templates",                         templates_handler,       []},
     {"/api/templates/:tid",                    templates_handler,       []},
     {"/api/templates/:tid/:action",            templates_handler,       []},

     %% NCM (local coarse-to-fine models)

     %% an instance's public chat: no sign-in, read-only (public_handler)
     {"/api/public/:id",                        public_handler,          []},
     {"/api/public/:id/:action",                public_handler,          []},
     {"/api/public/:id/:action/:job",           public_handler,          []}
    ].
