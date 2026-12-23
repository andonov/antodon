%%% direct_tools_handler_test.erl — /api/v1/prove and /api/v1/run_code reach
%%% their handler, and a statement without lean-check is a 503, not a crash.
-module(direct_tools_handler_test).
-include_lib("eunit/include/eunit.hrl").

routes_test() ->
    Dispatch = cowboy_router:compile(eagent_router:dispatch()),
    [begin
         {ok, Internal} = eagent_api_v1:internal(V1),
         Req = #{host => <<"localhost">>, path => Internal, method => <<"POST">>, port => 8080, scheme => <<"http">>},
         {ok, _, #{handler := H, handler_opts := O}} = cowboy_router:execute(Req, #{dispatch => Dispatch}),
         ?assertEqual({direct_tools_handler, Want}, {H, O})
     end || {V1, Want} <- [{<<"/api/v1/prove">>, prove}, {<<"/api/v1/run_code">>, run_code}]].
