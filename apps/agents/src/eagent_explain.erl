%% eagent_explain.erl — the template path: a prepared explanation when the
%% model cannot be asked (none configured, or the call failed).
%%
%% The pipeline (eagent_pipeline) takes this path where it would otherwise
%% go deep: a replay that found something abnormal or failed a step, or a
%% request no learned procedure answers. The reply is a filled template,
%% never a guess: what was read, what it means, what to check.
%%
%% Templates, first match wins:
%%   1. the procedure's "explanations" (a seed procedure knows its case)
%%   2. the profile's "explanations" (the component template's)
%%   3. the built-in defaults below
%% each a map of key => text; within a source the most specific key wins.
%% Keys, most specific first:
%%   abnormal:<metric>, abnormal        a value outside its normal range
%%   step_failed:<tool>, step_failed    a step of the routine check failed
%%   escalated                          any other reason a replay gave way
%%   no_procedure                       nothing learned answers the request
%% Placeholders ({name}): instance, name, message, metric, value, unit,
%% range, tool, procedure, readings (what the replay read, one per line),
%% known (the requests the instance can answer). Unknown placeholders are
%% left as they are.
-module(eagent_explain).

-export([explain/4, keys/1, fill/2]).

-type situation() :: {escalated, term(), map() | undefined} | no_procedure.
-type cause() :: {no_model, binary()} | {model_failed, term()}.
-export_type([situation/0, cause/0]).

%% Context: #{readings => [binary()]} (optional).
-spec explain(map(), binary(), situation(), #{cause := cause(), readings => [binary()]}) ->
    #{reply := binary(), key := binary(), source := procedure | profile | default}.
explain(Profile, Message, Situation, Context) ->
    Proc = case Situation of {escalated, _, P} when is_map(P) -> P; _ -> undefined end,
    Keys = keys(Situation),
    {Key, Source, Text} = lookup(Keys, [{procedure, explanations(Proc)},
                                        {profile, explanations(Profile)},
                                        {default, defaults()}]),
    Vars = vars(Profile, Message, Situation, Proc, maps:get(readings, Context, [])),
    Reply = iolist_to_binary([fill(Text, Vars), footer(maps:get(cause, Context))]),
    #{reply => Reply, key => Key, source => Source}.

%% The template keys for a situation, most specific first.
-spec keys(situation()) -> [binary()].
keys({escalated, {abnormal, #{metric := M}}, _}) -> [<<"abnormal:", (bin(M))/binary>>, <<"abnormal">>];
keys({escalated, {step_failed, Tool, _}, _})     -> [<<"step_failed:", (bin(Tool))/binary>>, <<"step_failed">>];
keys({escalated, _, _})                          -> [<<"escalated">>];
keys(no_procedure)                               -> [<<"no_procedure">>].

%% Replace each {name} whose name is in Vars; leave the others.
-spec fill(binary(), #{binary() => term()}) -> binary().
fill(Text, Vars) ->
    re:replace(Text, <<"\\{([a-z_][a-z0-9_]*)\\}">>,
               fun(Whole, [Name]) ->
                   case maps:find(Name, Vars) of
                       {ok, V} -> bin(V);
                       error -> Whole
                   end
               end, [global, {return, binary}]).

%% -- Internal -----------------------------------------------------------------

lookup(Keys, Sources) ->
    %% source first (the procedure knows its case best), then the most
    %% specific key within it
    case [{K, S, T} || {S, Ts} <- Sources, K <- Keys, T <- [maps:get(K, Ts, undefined)], is_binary(T)] of
        [First | _] -> First;
        [] -> {<<"escalated">>, default, maps:get(<<"escalated">>, defaults())}
    end.

explanations(#{<<"explanations">> := E}) when is_map(E) -> E;
explanations(_) -> #{}.

vars(Profile, Message, Situation, Proc, Readings) ->
    Base = #{<<"instance">> => maps:get(<<"id">>, Profile, <<>>),
             <<"name">> => maps:get(<<"name">>, Profile, maps:get(<<"id">>, Profile, <<>>)),
             <<"message">> => Message,
             <<"procedure">> => case Proc of #{<<"example">> := Ex} -> Ex; _ -> <<>> end,
             <<"readings">> => readings(Readings),
             <<"known">> => known(Profile)},
    maps:merge(Base, situation_vars(Situation, Profile)).

situation_vars({escalated, {abnormal, #{metric := M, value := V}}, _}, Profile) ->
    Range = [R || #{<<"name">> := N} = R <- maps:get(<<"metrics">>, Profile, []), N =:= M],
    #{<<"metric">> => M, <<"value">> => num(V),
      <<"unit">> => case Range of [#{<<"unit">> := U}] -> <<" ", U/binary>>; _ -> <<>> end,
      <<"range">> => case Range of [R] -> range_text(R); _ -> <<"not set">> end};
situation_vars({escalated, {step_failed, Tool, _}, _}, _) ->
    #{<<"tool">> => bin(Tool)};
situation_vars(_, _) ->
    #{}.

readings([]) -> <<>>;
readings(Lines) -> iolist_to_binary([<<"\n\nWhat the routine check read:">>, [[<<"\n- ">>, L] || L <- Lines]]).

%% What the instance can answer without a model: its trusted procedures.
known(#{<<"id">> := Id}) ->
    Examples = try [Ex || #{<<"example">> := Ex, <<"status">> := S} <- procedure_store:list(Id),
                          lists:member(S, [<<"committed">>, <<"mature">>])]
               catch _:_ -> []
               end,
    case lists:usort(Examples) of
        [] -> <<>>;
        Ex -> iolist_to_binary([<<"\n\nIt can answer, for example:">>,
                                [[<<"\n- ">>, E] || E <- lists:sublist(Ex, 10)]])
    end;
known(_) -> <<>>.

footer({no_model, _})     -> <<"\n\n(Prepared explanation: no model is configured.)">>;
footer({model_failed, _}) -> <<"\n\n(Prepared explanation: the model could not be asked.)">>.

defaults() ->
    #{<<"abnormal">> =>
          <<"{name}: {metric} is {value}{unit}, outside its normal range ({range}).{readings}\n\n"
            "Check what changed on {name} recently and how the components it depends on are doing.">>,
      <<"step_failed">> =>
          <<"{name}: the routine check for this request could not finish: its {tool} step failed."
            "{readings}\n\nThe data it needs may be missing, or its source may be down.">>,
      <<"escalated">> =>
          <<"{name}: the routine answer to this request did not apply this time.{readings}">>,
      <<"no_procedure">> =>
          <<"{name} has no learned answer to this request yet.{known}">>}.

range_text(R) ->
    case {maps:get(<<"min">>, R, undefined), maps:get(<<"max">>, R, undefined)} of
        {undefined, undefined} -> <<"not set">>;
        {undefined, Hi} -> <<"at most ", (num(Hi))/binary>>;
        {Lo, undefined} -> <<"at least ", (num(Lo))/binary>>;
        {Lo, Hi}        -> <<(num(Lo))/binary, " to ", (num(Hi))/binary>>
    end.

num(N) when is_integer(N) -> integer_to_binary(N);
num(N) when is_float(N) -> float_to_binary(N, [{decimals, 3}, compact]);
num(N) -> bin(N).

bin(B) when is_binary(B) -> B;
bin(A) when is_atom(A) -> atom_to_binary(A);
bin(N) when is_number(N) -> num(N);
bin(L) when is_list(L) -> try unicode:characters_to_binary(L) catch _:_ -> iolist_to_binary(io_lib:format("~0p", [L])) end;
bin(T) -> iolist_to_binary(io_lib:format("~0p", [T])).
