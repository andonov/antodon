%% ese_device_api.erl
%% The entities' own API, which their eagent owners call (eagent's device_api
%% tool, api_base_url <base>/<id>), as a function: the domain serves it over
%% HTTP (on the loopback) and calls handle/4.
%%
%%   GET  <id>/status     the entity's status (its owner's)
%%   POST <id>/commands   {"type": "safe_hold" | "resume"}, or a command of the domain's
%%                        (ese_agent's api_command/3: an actuation, or something it answers itself)
%%
%% A command goes to the entity with its current state version and manager
%% epoch and a 10-minute (simulated) deadline; the entity decides with its own
%% checks, its actuations through the Safety Validator.
-module(ese_device_api).

-export([handle/4]).

%% {HttpCode, Body} for Method on <Id>/<Op> with the request's body (binary).
handle(Method, Id, Op, Raw) ->
    case {Method, Op, ese:whereis(Id)} of
        {_, _, undefined} -> {404, #{error => unknown_entity}};
        {<<"GET">>, <<"status">>, Pid} -> {200, gen_server:call(Pid, status)};
        {<<"POST">>, <<"commands">>, Pid} -> command(Pid, Id, catch json:decode(Raw));
        _ -> {404, #{error => not_found}}
    end.

command(Pid, _Id, #{<<"type">> := T}) when T =:= <<"safe_hold">>; T =:= <<"resume">> ->
    send(Pid, binary_to_atom(T), undefined);
command(Pid, Id, #{<<"type">> := _} = J) ->
    case (ese_eagent:agent()):api_command(Id, J, gen_server:call(Pid, status)) of
        {command, Type, Payload} -> send(Pid, Type, Payload);
        {reply, Code, Body} -> {Code, Body};
        {error, Msg} -> {400, #{error => Msg}}
    end;
command(_, _, _) ->
    {400, #{error => <<"a JSON object with a type">>}}.

send(Pid, Type, Payload) ->
    #{id := Id, state_version := V, manager_epoch := E, sim_ns := Now} = gen_server:call(Pid, status),
    Cmd = iolist_to_binary(io_lib:format("eagent-~s-~p", [Id, erlang:unique_integer([positive])])),
    Env = #{command_id => Cmd, idempotency_key => Cmd, type => Type, expected_state_version => V, source_epoch => E,
            deadline_sim_ns => Now + 600_000_000_000},
    case gen_server:call(Pid, {command, case Payload of undefined -> Env; _ -> Env#{payload => Payload} end}) of
        {accepted, Out} -> {200, Out};
        {S, Out} -> {409, Out#{status => S}}
    end.
