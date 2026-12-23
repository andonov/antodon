%% eagent_quality.erl — signals about one answer, from what the run did
%% (eagent_pipeline records them with the run; eagent_stats sums them):
%%
%%   read_data        it read the target (device_metrics, device_api)
%%   used_docs        it searched the documentation
%%   cited_source     it used the documentation and the answer names a
%%                    source it found (null when it did not use it)
%%   unfounded_value  it states a value of one of the profile's metrics
%%                    (a number with the metric's unit, or the metric's name
%%                    and a number) without having read the target; the
%%                    metric's normal-range limits do not count
%%   said_unknown     it says it does not know or the information is not there
%%
%% Heuristics, meant to show trends per instance on the dashboard, not to
%% judge a single answer.
-module(eagent_quality).

-export([signals/3]).

%% Reply, the tool calls of the run ([#{tool, result}], or steps
%% [#{tool}] for a replay), the instance's profile.
-spec signals(binary() | term(), [map()], map()) -> map() | null.
signals(Reply, Calls, Profile) when is_binary(Reply) ->
    Tools = [tool(C) || C <- Calls],
    Read = lists:member(<<"device_metrics">>, Tools) orelse lists:member(<<"device_api">>, Tools),
    Docs = lists:member(<<"knowledge_base_retrieval">>, Tools),
    Lower = string:lowercase(Reply),
    #{read_data => Read,
      used_docs => Docs,
      cited_source => case Docs of
                          false -> null;
                          true -> lists:any(fun(S) -> mentions(Lower, S) end, sources(Calls))
                      end,
      unfounded_value => not Read andalso states_value(Lower, maps:get(<<"metrics">>, Profile, [])),
      said_unknown => said_unknown(Lower)};
signals(_, _, _) ->
    null.

tool(#{tool := T}) -> T;
tool(#{<<"tool">> := T}) -> T;
tool(_) -> <<>>.

%% the source names in the documentation results of the run
sources(Calls) ->
    lists:usort([S || #{tool := <<"knowledge_base_retrieval">>, result := {ok, R}} <- Calls, is_binary(R),
                      {match, Ms} <- [re:run(R, <<"\"source\":\"([^\"]{3,200})\"">>, [global, {capture, [1], binary}])],
                      [S] <- Ms]).

%% "VM-300 service manual.md" is named as "service manual" or the file name
mentions(Lower, Source) ->
    S = string:lowercase(Source),
    Base = re:replace(S, <<"\\.[a-z0-9]{1,5}$">>, <<>>, [{return, binary}]),
    binary:match(Lower, S) =/= nomatch orelse
        (byte_size(Base) >= 4 andalso binary:match(Lower, Base) =/= nomatch).

states_value(Lower, Metrics) ->
    Numbers = numbers(Lower),
    lists:any(fun(M) -> stated(Lower, Numbers, M) end, Metrics).

stated(Lower, Numbers, #{<<"name">> := Name} = M) ->
    Limits = [float(V) || K <- [<<"min">>, <<"max">>], V <- [maps:get(K, M, null)], is_number(V)],
    Values = [N || N <- Numbers, not lists:any(fun(L) -> L == N end, Limits)],
    ByUnit = case maps:get(<<"unit">>, M, null) of
        U when is_binary(U), U =/= <<>> ->
            Unit = re:replace(string:lowercase(U), <<"[^\\p{L}\\p{N}%°]"/utf8>>, <<>>, [global, unicode, {return, binary}]),
            Unit =/= <<>> andalso
                case re:run(Lower, <<"(\\d+(?:[.,]\\d+)?)\\s?", (re_escape(Unit))/binary, "(?![\\p{L}])">>,
                            [global, unicode, ucp, {capture, [1], binary}]) of
                    {match, Hits} -> lists:any(fun([H]) -> lists:member(to_num(H), Values) end, Hits);
                    nomatch -> false
                end;
        _ -> false
    end,
    ByName = binary:match(Lower, string:lowercase(Name)) =/= nomatch andalso Values =/= [],
    ByUnit orelse ByName;
stated(_, _, _) ->
    false.

said_unknown(Lower) ->
    re:run(Lower, <<"i (do not|don't|cannot|can't) (know|tell|find|say)|not (covered|documented|available) in|"
                    "no (information|data|documentation) (about|on|for)|could not find|couldn't find|"
                    "does not (say|mention|cover)|doesn't (say|mention|cover)">>, [unicode]) =/= nomatch.

numbers(Text) ->
    case re:run(Text, <<"\\d+(?:[.,]\\d+)?">>, [global, {capture, first, binary}]) of
        {match, Ms} -> [N || [M] <- Ms, N <- [to_num(M)], is_float(N)];
        nomatch -> []
    end.

to_num(B) ->
    B1 = binary:replace(B, <<",">>, <<".">>),
    try binary_to_float(B1) catch _:_ ->
        try float(binary_to_integer(B1)) catch _:_ -> undefined end
    end.

re_escape(B) ->
    re:replace(B, <<"[.^$|()\\[\\]{}*+?\\\\]">>, <<"\\\\&">>, [global, {return, binary}]).
