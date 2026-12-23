%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% ocsf_validate.erl — checks an event against the OCSF schema snapshot
%% in priv/ocsf-1.9.0.json (the classes and objects Antodon uses, without
%% profiles): the class exists, required attributes are there, every
%% attribute belongs to its class or object, enum ids are valid, scalar
%% types match, type_uid and category_uid agree with class and activity.
%% Used by the tests, and available for debugging at run time.
-module(ocsf_validate).

-export([validate/1, schema/0]).

-spec validate(map()) -> ok | {error, [term()]}.
validate(E) ->
    #{<<"classes">> := Classes} = Schema = schema(),
    Uid = maps:get(<<"class_uid">>, E, undefined),
    case [{N, C} || {N, #{<<"uid">> := U} = C} <- maps:to_list(Classes), U =:= Uid] of
        [{_Name, Class}] ->
            Errors = class_errors(E, Class, Schema) ++ object_errors([], E, maps:get(<<"attributes">>, Class), Schema),
            case Errors of [] -> ok; _ -> {error, Errors} end;
        [] -> {error, [{unknown_class, Uid}]}
    end.

schema() ->
    case persistent_term:get({?MODULE, schema}, undefined) of
        undefined ->
            Path = filename:join(code:priv_dir(ocsf), "ocsf-1.9.0.json"),
            {ok, Bin} = file:read_file(Path),
            S = json:decode(Bin),
            persistent_term:put({?MODULE, schema}, S),
            S;
        S -> S
    end.

class_errors(E, #{<<"uid">> := Uid, <<"category_uid">> := Cat, <<"attributes">> := Attrs}, _Schema) ->
    Act = maps:get(<<"activity_id">>, E, undefined),
    Missing = [{missing, K} || {K, #{<<"requirement">> := <<"required">>}} <- maps:to_list(Attrs),
                               not maps:is_key(K, E)],
    TypeUid = [{type_uid, maps:get(<<"type_uid">>, E, undefined), Uid * 100 + Act}
               || is_integer(Act), maps:get(<<"type_uid">>, E, undefined) =/= Uid * 100 + Act],
    Category = [{category_uid, maps:get(<<"category_uid">>, E, undefined), Cat}
                || maps:get(<<"category_uid">>, E, undefined) =/= Cat],
    Missing ++ TypeUid ++ Category.

%% Every attribute of a map, against the attribute definitions it should follow.
object_errors(Path, M, Attrs, Schema) ->
    lists:append([attr_errors(Path ++ [K], V, maps:get(K, Attrs, undefined), Schema) || {K, V} <- maps:to_list(M)]).

attr_errors(Path, _V, undefined, _Schema) ->
    [{unknown_attribute, Path}];
attr_errors(Path, V, #{<<"is_array">> := true} = Def, Schema) ->
    case is_list(V) of
        true -> lists:append([attr_errors(Path, X, maps:remove(<<"is_array">>, Def), Schema) || X <- V]);
        false -> [{not_an_array, Path}]
    end;
attr_errors(Path, V, #{<<"type">> := <<"object_t">>} = Def, #{<<"objects">> := Objects} = Schema) ->
    case {is_map(V), maps:get(<<"object_type">>, Def, undefined)} of
        {false, _} -> [{not_an_object, Path}];
        {true, <<"object">>} -> [];                       %% free-form (unmapped)
        {true, Obj} ->
            case maps:get(Obj, Objects, undefined) of
                undefined -> [];                           %% not in the snapshot: not checked deeper
                #{<<"attributes">> := OAttrs} ->
                    Missing = [{missing, Path ++ [K]} || {K, #{<<"requirement">> := <<"required">>}} <- maps:to_list(OAttrs),
                                                         not maps:is_key(K, V)],
                    Missing ++ object_errors(Path, V, OAttrs, Schema)
            end
    end;
attr_errors(Path, V, #{<<"type">> := T} = Def, _Schema) ->
    TypeOk = scalar_ok(T, V),
    EnumOk = case maps:get(<<"enum">>, Def, undefined) of
        undefined -> true;
        Enum -> lists:member(V, Enum)
    end,
    [{bad_type, Path, T, V} || not TypeOk] ++ [{not_in_enum, Path, V} || TypeOk, not EnumOk].

scalar_ok(T, V) when T =:= <<"integer_t">>; T =:= <<"long_t">>; T =:= <<"timestamp_t">>; T =:= <<"port_t">> ->
    is_integer(V);
scalar_ok(<<"float_t">>, V) -> is_number(V);
scalar_ok(<<"boolean_t">>, V) -> is_boolean(V);
scalar_ok(<<"json_t">>, _V) -> true;
scalar_ok(_, V) -> is_binary(V).
