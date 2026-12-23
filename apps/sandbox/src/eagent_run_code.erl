%% eagent_run_code.erl
%% The run_code tool: an instance runs a short program in eagent's sandbox
%% (apps/sandbox: sandbox_runner) to test something in isolation before it
%% answers: a calculation, a regular expression, a parser on a sample, an
%% algorithm on a few inputs.
%%
%% Each run gets its own Linux namespaces (user, pid, net, ipc, uts), a
%% chroot into a read-only runtime root, no network (a loopback that is down),
%% a seccomp filter, resource limits (memory, CPU, processes, files, output)
%% and an empty environment: the code sees nothing of the host, eagent or the
%% instance. The sandbox's default limits apply (256 MB, 60 s, 1 MB of
%% output); the model cannot raise them.
%%
%% Languages: python, erlang (an escript), elixir, lua, shell (busybox sh).
%% An instance gets the tool by listing run_code in its profile's tools.
-module(eagent_run_code).

-export([tool/2, tool/1, tool_schema/0]).

-define(MAX_CODE, 64 * 1024).
-define(MAX_REPLY, 8000).
-define(LANGS, [<<"python">>, <<"erlang">>, <<"elixir">>, <<"lua">>, <<"shell">>]).

%% As an extension's tool (eagent_ext_sandbox): M:F(Name, Args).
tool(run_code, Args) -> tool(Args).

tool_schema() ->
    #{<<"name">> => <<"run_code">>,
      <<"description">> =>
          <<"Run a short program in an isolated sandbox and get its output: to test something before you answer "
            "(check a calculation, try a regular expression, run an algorithm on a few inputs, parse a sample). "
            "The sandbox has no network, no access to any files but its own empty work directory, and limits "
            "(256 MB, 60 s, 1 MB of output). Languages: python (3, standard library), erlang (an escript: define "
            "main(_) -> ...), elixir, lua, shell (busybox sh). Print what you need to see. Say in your answer what "
            "you ran and what it printed. To analyse your device's readings, give data (python only): the metrics' "
            "samples are then in DATA, a dict of metric -> [[unix_ms, value], ...], oldest first.">>,
      <<"parameters">> =>
          #{<<"type">> => <<"object">>,
            <<"properties">> =>
                #{<<"language">> => #{<<"type">> => <<"string">>, <<"enum">> => ?LANGS},
                  <<"code">> => #{<<"type">> => <<"string">>, <<"description">> => <<"The whole program">>},
                  <<"data">> => #{<<"type">> => <<"object">>,
                                  <<"description">> => <<"Python only: your device's samples for the program, in DATA">>,
                                  <<"properties">> => #{<<"metrics">> => #{<<"type">> => <<"array">>,
                                                                         <<"items">> => #{<<"type">> => <<"string">>}},
                                                        <<"window_minutes">> => #{<<"type">> => <<"integer">>}}}},
            <<"required">> => [<<"language">>, <<"code">>]}}.

tool(#{<<"language">> := <<"python">>, <<"code">> := Code, <<"data">> := #{} = D} = A) when is_binary(Code) ->
    case with_data(D) of
        {ok, Pre} -> tool(maps:remove(<<"data">>, A#{<<"code">> => <<Pre/binary, Code/binary>>}));
        {error, _} = E -> E
    end;
tool(#{<<"data">> := _, <<"language">> := L}) when L =/= <<"python">> ->
    {error, <<"run_code: data is for python programs">>};
tool(#{<<"language">> := L, <<"code">> := Code}) when is_binary(Code), Code =/= <<>>, byte_size(Code) =< ?MAX_CODE ->
    case lists:member(L, ?LANGS) of
        false -> {error, iolist_to_binary(["run_code: language must be one of ", lists:join(", ", ?LANGS)])};
        true ->
            Agent = case get(eagent_agent_id) of A when is_binary(A) -> A; _ -> <<"run_code">> end,
            T0 = erlang:monotonic_time(millisecond),
            R = (catch sandbox_manager:execute(Agent, binary_to_atom(L), Code)),
            Ms = erlang:monotonic_time(millisecond) - T0,
            {ok, result(R, Ms)}
    end;
tool(#{<<"code">> := Code}) when is_binary(Code), byte_size(Code) > ?MAX_CODE ->
    {error, <<"run_code: the program is longer than 64 KB">>};
tool(_) ->
    {error, <<"run_code needs {\"language\": \"python\", \"code\": \"print(1 + 1)\"}">>}.

%% The caller's own device's samples as DATA, set before the program runs:
%% the sandbox reaches nothing, so the data travels with the code.
with_data(D) ->
    Dev = case get(eagent_agent_id) of <<"profile-", Id/binary>> -> Id; _ -> undefined end,
    Win = case maps:get(<<"window_minutes">>, D, 60) of W when is_integer(W), W > 0, W =< 43200 -> W; _ -> 60 end,
    Since = erlang:system_time(millisecond) - Win * 60_000,
    Known = [maps:get(metric, M) || M <- (catch_list(fun() -> device_metrics:list_metrics(Dev) end))],
    Wanted = case maps:get(<<"metrics">>, D, []) of [] -> Known; Ms when is_list(Ms) -> Ms; _ -> Known end,
    case {Dev, [M || M <- Wanted, not lists:member(M, Known)]} of
        {undefined, _} -> {error, <<"run_code: data needs an instance with a device">>};
        {_, [_ | _] = Unknown} -> {error, iolist_to_binary(["run_code: no such metrics: ", lists:join(", ", Unknown),
                                                            "; there are: ", lists:join(", ", Known)])};
        _ ->
            Data = maps:from_list([{M, [[T, V] || {T, V} <- device_metrics:recent(Dev, M, #{since => Since, limit => 20000})]}
                                   || M <- Wanted]),
            Json = iolist_to_binary(json:encode(Data)),
            case byte_size(Json) > 1_000_000 of
                true -> {error, <<"run_code: that much data is over 1 MB: fewer metrics or a shorter window">>};
                false ->
                    B64 = base64:encode(Json),
                    {ok, <<"import json as _j, base64 as _b\nDATA = _j.loads(_b.b64decode('", B64/binary, "'))\n">>}
            end
    end.

catch_list(F) -> case catch F() of L when is_list(L) -> L; _ -> [] end.

result({ok, Out}, Ms) ->
    #{<<"exit_status">> => 0, <<"output">> => clip(Out), <<"ms">> => Ms};
result({exit, Status, Out}, Ms) ->
    #{<<"exit_status">> => Status, <<"output">> => clip(Out), <<"ms">> => Ms};
result({error, timeout}, Ms) ->
    #{<<"error">> => <<"the program ran past its time limit (60 s) and was killed">>, <<"ms">> => Ms};
result({error, {sandbox_unavailable, Why}}, _) ->
    #{<<"error">> => iolist_to_binary(io_lib:format("the sandbox is not available on this node: ~0p", [Why]))};
result({error, Why}, Ms) ->
    #{<<"error">> => iolist_to_binary(io_lib:format("~0p", [Why])), <<"ms">> => Ms};
result({'EXIT', Why}, _) ->
    #{<<"error">> => iolist_to_binary(io_lib:format("the sandbox failed: ~0p", [Why]))}.

clip(B) when is_binary(B) ->
    case byte_size(B) > ?MAX_REPLY of
        true -> <<(binary:part(B, 0, ?MAX_REPLY))/binary, "\n... (output clipped)">>;
        false -> B
    end;
clip(Other) -> iolist_to_binary(io_lib:format("~tp", [Other])).
