%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% respond_policy.erl — run now or wait for the owner (FR-RE-03).
%%
%% The owner's own requests (CLI, UI) run: the owner is the approver. An
%% agent's or a detection's request runs automatically only when the
%% component's profile lists the action under response_policy.automatic
%% and it is T1, e.g.
%%     "response_policy": {"automatic": ["block_ip"]}
%% Everything else waits for approval. T2 always waits; T2i also needs the
%% explicit no-rollback acknowledgement (R1).
-module(respond_policy).

-export([decide/4]).

-spec decide(binary(), map(), owner | agent | detect | system, map()) -> {run | approval, binary()}.
decide(_Inst, _Action, owner, _Profile) ->
    {run, <<"requested by the owner">>};
decide(_Inst, #{tier := Tier, name := Name}, _Origin, Profile) ->
    Auto = case maps:get(<<"response_policy">>, Profile, #{}) of
        #{<<"automatic">> := L} when is_list(L) -> L;
        _ -> []
    end,
    case {Tier, lists:member(Name, Auto)} of
        {t1, true} -> {run, <<"automatic for this component (response_policy)">>};
        {t1, false} -> {approval, <<"T1 actions wait for the owner unless made automatic">>};
        _ -> {approval, <<"T2 actions always wait for the owner">>}
    end.
