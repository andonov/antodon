%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% antodon_templates.erl — the component templates Antodon ships (spec
%% §5.2; R0 W8.1): priv/templates/<id>.json, one per component agent of R0
%% (ssh, accounts, os-linux, network, firewall, packages).
%%
%%   #{"id", "version", "profile", "seeds", "golden"}
%%
%% profile   the agent's profile (device_profiles): metrics with their
%%           normal ranges (the signals detect_signals writes for the
%%           component), tools, criticality, exposure, response_policy,
%%           depends_on, monitor (routine checks), explanations (the
%%           template path when there is no model)
%% seeds     shipped procedures (fast_path:seed/2), read-only steps that
%%           answer the routine checks and common questions without a model
%% golden    golden cases (eagent_golden) the agent's answers are held to
%%
%% The profile records "template": "<id>@<version>"; seeds get the source
%% "template:<id>@<version>". A higher version replaces a lower one when
%% the agent is set up again (antodon_setup).
-module(antodon_templates).

-export([ids/0, all/0, get/1, profile/1, seeds/1, golden/1, dir/0]).
-compile({no_auto_import, [get/1]}).

-define(IDS, [<<"ssh">>, <<"accounts">>, <<"os-linux">>, <<"network">>, <<"firewall">>, <<"packages">>]).

%% The R0 components, in the order setup creates them.
-spec ids() -> [binary()].
ids() -> ?IDS.

-spec all() -> [map()].
all() -> [T || Id <- ?IDS, {ok, T} <- [get(Id)]].

-spec get(binary()) -> {ok, map()} | {error, term()}.
get(Id) ->
    case lists:member(Id, ?IDS) of
        false -> {error, unknown_template};
        true ->
            File = filename:join(dir(), binary_to_list(Id) ++ ".json"),
            case file:read_file(File) of
                {ok, B} ->
                    case catch json:decode(B) of
                        #{<<"id">> := Id, <<"version">> := V, <<"profile">> := #{<<"id">> := Id}} = T
                          when is_integer(V), V >= 1 -> {ok, T};
                        _ -> {error, {bad_template, File}}
                    end;
                {error, Why} -> {error, {Why, File}}
            end
    end.

%% The profile to install, marked with its template.
-spec profile(map()) -> map().
profile(#{<<"id">> := Id, <<"version">> := V, <<"profile">> := P}) ->
    P#{<<"template">> => tag(Id, V)}.

-spec seeds(map()) -> [map()].
seeds(#{<<"id">> := Id, <<"version">> := V} = T) ->
    [S#{<<"source">> => <<"template:", (tag(Id, V))/binary>>} || S <- maps:get(<<"seeds">>, T, [])].

-spec golden(map()) -> [map()].
golden(T) -> maps:get(<<"golden">>, T, []).

-spec dir() -> string().
dir() ->
    case code:priv_dir(antodon) of
        {error, _} -> filename:join([filename:dirname(code:which(?MODULE)), "..", "priv", "templates"]);
        P -> filename:join(P, "templates")
    end.

tag(Id, V) -> <<Id/binary, "@", (integer_to_binary(V))/binary>>.
