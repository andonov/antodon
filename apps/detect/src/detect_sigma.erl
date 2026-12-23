%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% detect_sigma.erl — Sigma rules compiled to matchers over OCSF events
%% (spec FR-DE-03, R0 W5.2).
%%
%% Rules arrive as JSON with Sigma's structure (the content pipeline turns
%% SigmaHQ's YAML into JSON before signing a bundle, so the node needs no
%% YAML parser). The R0 subset:
%%   detection   selections: a map (all fields must match) or a list of maps
%%               (any); a list of plain values: keywords in the message
%%   values      a value or a list (any; all with |all); strings compare
%%               case-insensitively with Sigma's * and ? wildcards (\* and
%%               \? literal); numbers and booleans exactly; null: absent
%%   modifiers   contains startswith endswith re cidr all exists gt gte lt lte
%%   condition   and or not ( ) "1 of X*" "all of X*" "1 of them" "all of them"
%%   fields      OCSF paths (src_endpoint.ip) or Sigma names mapped through
%%               priv/sigma_ocsf_map.json
%%   logsource   mapped to a component and/or OCSF classes (same file)
%% Anything else refuses the rule with a reason. Correlation rules
%% (event_count) are W5.3.
%%
%%   {ok, Rule} = detect_sigma:compile(RuleMap), true = detect_sigma:match(Rule, Event)
-module(detect_sigma).

-export([stage/1, compile/1, response/1, compile/2, match/2, mapping/0, parse_condition/1]).

-define(MODIFIERS, [<<"contains">>, <<"startswith">>, <<"endswith">>, <<"re">>, <<"cidr">>, <<"all">>,
                    <<"exists">>, <<"gt">>, <<"gte">>, <<"lt">>, <<"lte">>]).
-define(LEVELS, [<<"informational">>, <<"low">>, <<"medium">>, <<"high">>, <<"critical">>]).

-type rule() :: #{id := binary(), title := binary(), level := binary(), tags := [binary()],
                  name := binary() | null, logsource := term(), detection := term(), raw := map()}.
-export_type([rule/0]).

-spec compile(map()) -> {ok, rule()} | {error, binary()}.
compile(R) -> compile(R, mapping()).

-spec compile(map(), map()) -> {ok, rule()} | {error, binary()}.
compile(R, Map) when is_map(R) ->
    try
        maps:is_key(<<"correlation">>, R) andalso throw(<<"correlation rules are not supported yet">>),
        Id = req_bin(<<"id">>, R),
        Title = req_bin(<<"title">>, R),
        Level = maps:get(<<"level">>, R, <<"medium">>),
        lists:member(Level, ?LEVELS) orelse throw(<<"unknown level: ", (to_bin(Level))/binary>>),
        Det = maps:get(<<"detection">>, R, undefined),
        is_map(Det) orelse throw(<<"detection must be an object">>),
        Cond = maps:get(<<"condition">>, Det, undefined),
        is_binary(Cond) orelse throw(<<"detection.condition must be one string">>),
        Selections = maps:map(fun(Name, S) -> selection(Name, S, Map) end, maps:remove(<<"condition">>, Det)),
        Ast = resolve(parse_condition(Cond), Selections),
        {ok, #{id => Id, title => Title, level => Level, tags => maps:get(<<"tags">>, R, []),
               name => maps:get(<<"name">>, R, null), description => maps:get(<<"description">>, R, <<>>),
               logsource => logsource(maps:get(<<"logsource">>, R, #{}), Map), detection => Ast,
               response => response(R), stage => stage(R), raw => R}}
    catch throw:Why when is_binary(Why) -> {error, Why}
    end;
compile(_, _) ->
    {error, <<"a rule must be an object">>}.

%% What a rule's finding proposes doing (Antodon's own field, as Sigma
%% allows): "x-antodon-response": {"action": "block_ip", "hours": 24}. The
%% address is the finding's; respond_policy decides whether it runs or
%% waits for the owner. Only block_ip in R0; anything else refuses the rule.
-spec response(map()) -> null | #{action := binary(), hours := pos_integer()}.
response(#{<<"x-antodon-response">> := #{<<"action">> := <<"block_ip">>} = X}) ->
    case maps:get(<<"hours">>, X, 24) of
        H when is_integer(H), H >= 1, H =< 720 -> #{action => <<"block_ip">>, hours => H};
        _ -> throw(<<"x-antodon-response.hours: 1 to 720">>)
    end;
response(#{<<"x-antodon-response">> := _}) ->
    throw(<<"x-antodon-response: {\"action\": \"block_ip\", \"hours\": N} is the only response in R0">>);
response(_) -> null.

%% -- Matching -----------------------------------------------------------------

-spec match(rule(), map()) -> boolean().
match(#{logsource := LS, detection := Ast}, E) ->
    source_ok(LS, E) andalso eval(Ast, E).

source_ok(#{component := Cs, class_uid := Cls, activity_id := Acts}, E) ->
    in(Cs, get_in([<<"unmapped">>, <<"antodon">>, <<"component">>], E))
        andalso in(Cls, maps:get(<<"class_uid">>, E, undefined))
        andalso in(Acts, maps:get(<<"activity_id">>, E, undefined)).

in(any, _) -> true;
in(L, V) -> lists:member(V, L).

eval({'and', L}, E) -> lists:all(fun(X) -> eval(X, E) end, L);
eval({'or', L}, E) -> lists:any(fun(X) -> eval(X, E) end, L);
eval({'not', X}, E) -> not eval(X, E);
eval({field, Path, Test}, E) -> test(Test, get_in(Path, E));
eval({keywords, Tests}, E) ->
    Msg = maps:get(<<"message">>, E, <<>>),
    lists:any(fun(T) -> one(T, Msg) end, Tests).

%% One field against its values.
test({exists, Want}, V) -> (V =/= undefined) =:= Want;
test({any, Vs}, V) -> lists:any(fun(T) -> one(T, V) end, Vs);
test({every, Vs}, V) -> lists:all(fun(T) -> one(T, V) end, Vs).

one(_, undefined) -> false;
one(null, _) -> false;
one(T, L) when is_list(L) -> lists:any(fun(X) -> one(T, X) end, L);   %% arrays: any element
one({eq, N}, V) when is_number(N) -> is_number(V) andalso V == N;
one({eq, B}, V) when is_boolean(B) -> V =:= B;
one({glob, Re}, V) -> re_match(Re, V);
one({contains, S}, V) -> binary:match(lower(text(V)), S) =/= nomatch;
one({startswith, S}, V) -> T = lower(text(V)), byte_size(T) >= byte_size(S) andalso binary:part(T, 0, byte_size(S)) =:= S;
one({endswith, S}, V) -> T = lower(text(V)), byte_size(T) >= byte_size(S) andalso binary:part(T, byte_size(T), -byte_size(S)) =:= S;
one({re, Re}, V) -> re_match(Re, V);
one({cidr, Net, Bits, Fam}, V) -> cidr_match(Net, Bits, Fam, V);
one({cmp, Op, N}, V) when is_number(V) ->
    case Op of gt -> V > N; gte -> V >= N; lt -> V < N; lte -> V =< N end;
one(_, _) -> false.

re_match(Re, V) ->
    case text(V) of
        <<>> when not is_binary(V) -> false;
        T -> re:run(T, Re, [{capture, none}]) =:= match
    end.

%% -- Compiling selections ------------------------------------------------------

selection(Name, Keywords, _Map) when is_list(Keywords), Keywords =/= [], not is_map(hd(Keywords)) ->
    %% a list of plain values: keywords anywhere in the message
    {keywords, [value(Name, K, [<<"contains">>]) || K <- Keywords]};
selection(Name, Maps, Map) when is_list(Maps), Maps =/= [] ->
    {'or', [selection(Name, M, Map) || M <- Maps]};
selection(Name, Fields, Map) when is_map(Fields), map_size(Fields) > 0 ->
    {'and', [field(Name, K, V, Map) || {K, V} <- lists:sort(maps:to_list(Fields))]};
selection(Name, _, _) ->
    throw(<<"selection ", Name/binary, " is empty or not an object or list">>).

field(Sel, Key, V, Map) ->
    [Field | Mods] = binary:split(Key, <<"|">>, [global]),
    [lists:member(M, ?MODIFIERS) orelse throw(<<"unsupported modifier in ", Sel/binary, ": ", M/binary>>) || M <- Mods],
    Path = path(Field, Map),
    Test = case lists:member(<<"exists">>, Mods) of
        true ->
            is_boolean(V) orelse throw(<<"exists takes true or false in ", Sel/binary>>),
            {exists, V};
        false ->
            Values = [value(Sel, X, Mods) || X <- case V of L when is_list(L) -> L; X1 -> [X1] end],
            Values =/= [] orelse throw(<<"no value for ", Key/binary, " in ", Sel/binary>>),
            case lists:member(<<"all">>, Mods) of
                true -> {every, Values};
                false -> {any, Values}
            end
    end,
    {field, Path, Test}.

value(_Sel, null, _Mods) -> null;
value(Sel, V, Mods) ->
    Cmp = [M || M <- Mods, lists:member(M, [<<"gt">>, <<"gte">>, <<"lt">>, <<"lte">>])],
    Str = [M || M <- Mods, lists:member(M, [<<"contains">>, <<"startswith">>, <<"endswith">>, <<"re">>, <<"cidr">>])],
    case {Cmp, Str, V} of
        {[C], [], N} when is_number(N) -> {cmp, binary_to_atom(C), N};
        {[_], _, _} -> throw(<<"gt/gte/lt/lte take one number, alone, in ", Sel/binary>>);
        {[], [], N} when is_number(N) -> {eq, N};
        {[], [], B} when is_boolean(B) -> {eq, B};
        {[], [], S} when is_binary(S) -> {glob, glob(S)};
        {[], [<<"contains">>], S} when is_binary(S) -> {contains, lower(S)};
        {[], [<<"startswith">>], S} when is_binary(S) -> {startswith, lower(S)};
        {[], [<<"endswith">>], S} when is_binary(S) -> {endswith, lower(S)};
        {[], [<<"re">>], S} when is_binary(S) ->
            case re:compile(S, [unicode]) of
                {ok, Re} -> {re, Re};
                {error, _} -> throw(<<"bad regular expression in ", Sel/binary>>)
            end;
        {[], [<<"cidr">>], S} when is_binary(S) -> cidr(Sel, S);
        {_, [_, _ | _], _} -> throw(<<"one of contains/startswith/endswith/re/cidr at a time in ", Sel/binary>>);
        _ -> throw(<<"a value of the wrong type in ", Sel/binary>>)
    end.

%% Sigma wildcards: * any run, ? one character, \* \? \\ literal; whole value,
%% case-insensitive.
glob(S) ->
    Re = glob(S, []),
    {ok, C} = re:compile(<<"^", Re/binary, "$">>, [caseless, unicode, dotall]),
    C.

glob(<<>>, Acc) -> iolist_to_binary(lists:reverse(Acc));
glob(<<"\\*", R/binary>>, Acc) -> glob(R, ["\\*" | Acc]);
glob(<<"\\?", R/binary>>, Acc) -> glob(R, ["\\?" | Acc]);
glob(<<"\\\\", R/binary>>, Acc) -> glob(R, ["\\\\" | Acc]);
glob(<<"*", R/binary>>, Acc) -> glob(R, [".*" | Acc]);
glob(<<"?", R/binary>>, Acc) -> glob(R, ["." | Acc]);
glob(<<C/utf8, R/binary>>, Acc) -> glob(R, [escape(<<C/utf8>>) | Acc]).

escape(<<C>> = B) when C =:= $.; C =:= $^; C =:= $$; C =:= $|; C =:= $(; C =:= $); C =:= $[; C =:= $];
                       C =:= ${; C =:= $}; C =:= $+; C =:= 92; C =:= $/ -> <<"\\", B/binary>>;
escape(B) -> B.

cidr(Sel, S) ->
    [A | P] = binary:split(S, <<"/">>),
    case inet:parse_address(binary_to_list(A)) of
        {ok, Ip} ->
            Fam = tuple_size(Ip),
            Max = case Fam of 4 -> 32; 8 -> 128 end,
            Bits = case P of [] -> Max; [B] -> binary_to_integer(B) end,
            (Bits >= 0 andalso Bits =< Max) orelse throw(<<"bad cidr in ", Sel/binary>>),
            {cidr, ip_int(Ip), Bits, Fam};
        _ -> throw(<<"bad cidr in ", Sel/binary>>)
    end.

cidr_match(Net, Bits, Fam, V) ->
    case inet:parse_address(binary_to_list(text(V))) of
        {ok, Ip} when tuple_size(Ip) =:= Fam ->
            Max = case Fam of 4 -> 32; 8 -> 128 end,
            ip_int(Ip) bsr (Max - Bits) =:= Net bsr (Max - Bits);
        _ -> false
    end.

ip_int({A, B, C, D}) -> (A bsl 24) bor (B bsl 16) bor (C bsl 8) bor D;
ip_int(T) when tuple_size(T) =:= 8 -> lists:foldl(fun(W, Acc) -> (Acc bsl 16) bor W end, 0, tuple_to_list(T)).

%% A Sigma field name or an OCSF path → a path of keys.
path(Field, #{<<"fields">> := Fields}) ->
    P = maps:get(Field, Fields, Field),
    Parts = binary:split(P, <<".">>, [global]),
    lists:all(fun(X) -> re:run(X, <<"^[a-z][a-z0-9_]*$">>, [{capture, none}]) =:= match end, Parts)
        orelse throw(<<"unknown field: ", Field/binary>>),
    Parts.

%% A logsource → its component and class constraints (first match wins).
logsource(LS, #{<<"logsources">> := Sources}) ->
    case [S || #{<<"match">> := M} = S <- Sources, maps:with(maps:keys(M), LS) =:= M] of
        [S | _] ->
            #{component => maps:get(<<"component">>, S, any), class_uid => maps:get(<<"class_uid">>, S, any),
              activity_id => maps:get(<<"activity_id">>, S, any)};
        [] -> throw(<<"unsupported logsource: ", (iolist_to_binary(json:encode(LS)))/binary>>)
    end.

%% -- The condition --------------------------------------------------------------

%% "sel and not (f1 or f2)", "1 of sel*", "all of them" → a tree with
%% {sel, Name}, {one_of, Pattern}, {all_of, Pattern} leaves.
-spec parse_condition(binary()) -> term().
parse_condition(Cond) ->
    Tokens = tokens(Cond),
    case expr_or(Tokens) of
        {Ast, []} -> Ast;
        {_, Rest} -> throw(<<"condition: unexpected ", (hd(Rest))/binary>>)
    end.

tokens(C) ->
    Spaced = re:replace(C, <<"([()])">>, <<" \\1 ">>, [global, {return, binary}]),
    [string:lowercase(T) || T <- binary:split(Spaced, [<<" ">>, <<"\t">>, <<"\n">>], [global, trim_all])].

expr_or(T) ->
    {L, R} = expr_and(T),
    case R of
        [<<"or">> | R1] -> {Rhs, R2} = expr_or(R1), {{'or', [L, Rhs]}, R2};
        _ -> {L, R}
    end.

expr_and(T) ->
    {L, R} = expr_not(T),
    case R of
        [<<"and">> | R1] -> {Rhs, R2} = expr_and(R1), {{'and', [L, Rhs]}, R2};
        _ -> {L, R}
    end.

expr_not([<<"not">> | R]) -> {X, R1} = expr_not(R), {{'not', X}, R1};
expr_not(T) -> atom_(T).

atom_([<<"(">> | R]) ->
    case expr_or(R) of
        {X, [<<")">> | R1]} -> {X, R1};
        _ -> throw(<<"condition: missing )">>)
    end;
atom_([<<"1">>, <<"of">>, P | R]) -> {{one_of, P}, R};
atom_([<<"any">>, <<"of">>, P | R]) -> {{one_of, P}, R};
atom_([<<"all">>, <<"of">>, P | R]) -> {{all_of, P}, R};
atom_([Name | R]) when Name =/= <<")">>, Name =/= <<"and">>, Name =/= <<"or">> -> {{sel, Name}, R};
atom_(_) -> throw(<<"condition: incomplete">>).

%% Leaves → the compiled selections. Selection names are case-insensitive
%% in the condition (tokens are lowercased).
resolve({'and', L}, S) -> {'and', [resolve(X, S) || X <- L]};
resolve({'or', L}, S) -> {'or', [resolve(X, S) || X <- L]};
resolve({'not', X}, S) -> {'not', resolve(X, S)};
resolve({sel, Name}, S) ->
    case [V || {K, V} <- maps:to_list(S), string:lowercase(K) =:= Name] of
        [V] -> V;
        [] -> throw(<<"condition names an unknown selection: ", Name/binary>>)
    end;
resolve({Q, Pattern}, S) ->
    Matching = [V || {K, V} <- lists:sort(maps:to_list(S)), name_match(Pattern, string:lowercase(K))],
    Matching =/= [] orelse throw(<<"condition: nothing matches ", Pattern/binary>>),
    case Q of one_of -> {'or', Matching}; all_of -> {'and', Matching} end.

name_match(<<"them">>, _) -> true;
name_match(Pattern, Name) ->
    re:run(Name, glob(Pattern), [{capture, none}]) =:= match.

%% -- Helpers ------------------------------------------------------------------

-spec mapping() -> map().
mapping() ->
    case persistent_term:get({?MODULE, mapping}, undefined) of
        undefined ->
            {ok, B} = file:read_file(filename:join(code:priv_dir(detect), "sigma_ocsf_map.json")),
            M = json:decode(B),
            persistent_term:put({?MODULE, mapping}, M),
            M;
        M -> M
    end.

req_bin(K, M) ->
    case maps:get(K, M, undefined) of
        V when is_binary(V), V =/= <<>> -> V;
        _ -> throw(<<"missing ", K/binary>>)
    end.

get_in([], V) -> V;
get_in([K | Rest], M) when is_map(M) ->
    case maps:find(K, M) of {ok, V} -> get_in(Rest, V); error -> undefined end;
get_in(_, _) -> undefined.

text(B) when is_binary(B) -> B;
text(N) when is_integer(N) -> integer_to_binary(N);
text(N) when is_float(N) -> float_to_binary(N, [short]);
text(A) when is_atom(A) -> atom_to_binary(A);
text(_) -> <<>>.

lower(B) ->
    case unicode:characters_to_binary(B) of
        U when is_binary(U) -> string:lowercase(U);
        _ -> B
    end.

to_bin(B) when is_binary(B) -> B;
to_bin(T) -> iolist_to_binary(io_lib:format("~0p", [T])).

%% "x-antodon-stage": shadow (it only records what it would do, detect_stage)
%% or active (the default).
-spec stage(map()) -> shadow | active.
stage(#{<<"x-antodon-stage">> := <<"shadow">>}) -> shadow;
stage(_) -> active.
