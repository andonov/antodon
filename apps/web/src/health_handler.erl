%% health_handler.erl
%% Lightweight health endpoint - no dependencies on other handlers or gen_servers.
%% Always responds 200 as long as the BEAM and Cowboy are alive.
%% Exposed at: GET /api/health
-module(health_handler).
-export([init/2]).

init(Req0, State) ->
    Method = cowboy_req:method(Req0),
    Req = handle(Method, Req0),
    {ok, Req, State}.

handle(<<"GET">>, Req) ->
    %% Gather basic runtime stats - all calls are pure BIFs, never crash.
    {TotalMem, _}  = {erlang:memory(total), ok},
    ProcMem        = erlang:memory(processes),
    ProcCount      = erlang:system_info(process_count),
    ProcLimit      = erlang:system_info(process_limit),
    OtpRelease     = list_to_binary(erlang:system_info(otp_release)),
    Uptime         = element(1, erlang:statistics(wall_clock)),  %% ms

    %% with a product's model policy (models:endpoint/2): whether it gives a
    %% model now; never where (no token here)
    Model = case catch models:policy() of
        {_, _} -> #{<<"model">> => #{<<"configured">> =>
                                         case catch models:endpoint(chat, #{}) of {ok, _} -> true; _ -> false end}};
        _ -> #{}
    end,
    Body = jsx:encode(Model#{
        <<"status">>       => <<"ok">>,
        <<"node">>         => erlang:atom_to_binary(node(), utf8),
        <<"otp_release">>  => OtpRelease,
        <<"uptime_ms">>    => Uptime,
        <<"memory">> => #{
            <<"total_bytes">>   => TotalMem,
            <<"process_bytes">> => ProcMem
        },
        <<"processes">> => #{
            <<"count">> => ProcCount,
            <<"limit">> => ProcLimit
        }
    }),
    cowboy_req:reply(200, #{
        <<"content-type">>                 => <<"application/json">>,
        <<"access-control-allow-origin">>  => <<"*">>
    }, Body, Req);

handle(<<"OPTIONS">>, Req) ->
    cowboy_req:reply(204, #{
        <<"access-control-allow-origin">>  => <<"*">>,
        <<"access-control-allow-methods">> => <<"GET, OPTIONS">>,
        <<"access-control-allow-headers">> => <<"content-type">>
    }, Req);

handle(_, Req) ->
    cowboy_req:reply(405, #{}, <<"Method not allowed">>, Req).
