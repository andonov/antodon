%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% antodon_setup.erl — the component agents, made from the shipped
%% templates (spec FR-IN-03; R0 W8.2). Runs at every start:
%%
%%   missing, never created       created: profile, seeds, golden cases
%%   made from an older template  updated to the new one, keeping what the
%%                                owner set (owner, approval,
%%                                response_policy, criticality, exposure,
%%                                metric ranges the owner changed); seeds
%%                                of the new version
%%   made from this version       seeds again (a no-op unless the owner
%%                                retired one: that stays retired)
%%   made by the owner (no
%%   template), or deleted by the
%%   owner after setup made it    left alone
%%
%% What setup created is remembered (antodon_setup.term in the stats
%% directory), so a component the owner deleted is not brought back.
%% Creations and updates go to the audit log. depends_on comes from the
%% templates (ssh -> firewall, network; accounts, packages -> os-linux;
%% network -> firewall).
-module(antodon_setup).

-export([run/0, run/1, state_file/0]).

%% Fields of a template's profile the owner may change; an update keeps
%% the owner's value.
-define(OWNER_FIELDS, [<<"owner">>, <<"approval">>, <<"response_policy">>, <<"criticality">>, <<"exposure">>,
                       <<"fast_path">>, <<"fast_path_writes">>, <<"model">>]).

-spec run() -> {ok, map()}.
run() -> run(antodon_templates:all()).

%% Templates as antodon_templates:all/0 gives them (tests pass their own).
-spec run([map()]) -> {ok, #{atom() => [binary()]}}.
run(Templates) ->
    File = state_file(),
    Created0 = created(File),
    {Result, Created} = lists:foldl(fun(T, {R, C}) -> one(T, R, C) end,
                                    {#{created => [], updated => [], current => [], left_alone => [], failed => []},
                                     Created0}, Templates),
    Created =:= Created0 orelse save(File, Created),
    R1 = maps:map(fun(_, L) -> lists:reverse(L) end, Result),
    logger:notice("[antodon_setup] created ~0p, updated ~0p, current ~0p, left alone ~0p, failed ~0p",
                  [maps:get(K, R1) || K <- [created, updated, current, left_alone, failed]]),
    {ok, R1}.

one(#{<<"id">> := Id, <<"version">> := V} = T, R, Created) ->
    New = antodon_templates:profile(T),
    case {device_profiles:get_profile(Id), lists:member(Id, Created)} of
        {{error, not_found}, true} ->
            {add(left_alone, Id, R), Created};                %% the owner deleted it
        {{error, not_found}, false} ->
            install(created, Id, New, T, R, [Id | Created]);
        {{ok, Old}, _} ->
            case version(Old, Id) of
                none -> {add(left_alone, Id, R), Created};    %% the owner's own agent
                V -> seed(Id, T), {add(current, Id, R), mark(Id, Created)};
                Older when Older < V -> install(updated, Id, merge(Old, New), T, R, mark(Id, Created));
                _Newer -> {add(left_alone, Id, R), Created}   %% from a newer template than this package
            end
    end.

install(How, Id, Profile, T, R, Created) ->
    case device_profiles:put_profile(Profile) of
        {ok, _} ->
            seed(Id, T),
            [catch eagent_golden:put_case(Id, C) || C <- antodon_templates:golden(T), whereis(eagent_golden) =/= undefined],
            _ = audit_log:append(<<"antodon">>, <<"setup.component_", (atom_to_binary(How))/binary>>, Id,
                                 #{template => maps:get(<<"template">>, Profile)}),
            {add(How, Id, R), Created};
        {error, Why} ->
            logger:error("[antodon_setup] cannot ~s ~s: ~0p", [How, Id, Why]),
            {add(failed, Id, R), Created}
    end.

seed(Id, T) ->
    case fast_path:seed(Id, antodon_templates:seeds(T)) of
        {ok, #{skipped := []}} -> ok;
        {ok, #{skipped := S}} -> logger:warning("[antodon_setup] ~s: seeds skipped: ~0p", [Id, S])
    end.

%% The new template's profile with the owner's choices kept.
merge(Old, New) ->
    Kept = maps:with(?OWNER_FIELDS, Old),
    Ranges = maps:from_list([{N, M} || #{<<"name">> := N} = M <- maps:get(<<"metrics">>, Old, [])]),
    Metrics = [case maps:find(N, Ranges) of
                   {ok, OldM} -> maps:merge(M, maps:with([<<"min">>, <<"max">>], OldM));
                   error -> M
               end || #{<<"name">> := N} = M <- maps:get(<<"metrics">>, New, [])],
    maps:merge(New#{<<"metrics">> => Metrics}, Kept).

%% The template version an agent was made from: "<id>@<v>"; none.
version(P, Id) ->
    case maps:get(<<"template">>, P, undefined) of
        <<Id:(byte_size(Id))/binary, "@", V/binary>> ->
            try binary_to_integer(V) catch _:_ -> none end;
        _ -> none
    end.

mark(Id, Created) ->
    case lists:member(Id, Created) of true -> Created; false -> [Id | Created] end.

add(K, Id, R) -> maps:update_with(K, fun(L) -> [Id | L] end, R).

-spec state_file() -> string().
state_file() -> filename:join(eagent_stats:dir(), "antodon_setup.term").

created(File) ->
    case file:consult(File) of
        {ok, [#{created := L}]} when is_list(L) -> L;
        _ -> []
    end.

save(File, Created) ->
    ok = filelib:ensure_dir(File),
    Tmp = File ++ ".tmp",
    ok = file:write_file(Tmp, unicode:characters_to_binary(
                                io_lib:format("%% -*- coding: utf-8 -*-~n~0tp.~n", [#{created => lists:sort(Created)}]))),
    ok = file:rename(Tmp, File).
