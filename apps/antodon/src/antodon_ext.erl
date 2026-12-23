%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% antodon_ext.erl — Antodon as an extension of eAgent's core (eagent_ext,
%% eAgent 0.6.0), listed in the agents app env `extensions`. What Antodon
%% patched into eAgent's core until 0.6.0 comes in through it:
%%
%%   tools             events_query, ioc_lookup, firewall_state, request_action
%%                     (antodon_tools)
%%   approval kind     action: block_ip / unblock_ip the owner decides
%%                     (approved/1, rejected/1: respond)
%%   profile sections  criticality, exposure, response_policy
%%   routes            the security console (/antodon), its API
%%                     (/api/antodon/..., and under /api/v1/: v1_paths) and the
%%                     owner's sign-in (/auth/owner/...; sign_in sends a browser there)
%%   event handlers    the audit log (FR-SP-05): approvals asked, decided and
%%                     expired; findings' verdicts; profiles changed;
%%                     instances deleted
%%
%% "/" opens the console through EAGENT_HOME (antodon-env.sh), eAgent's own
%% setting. What is still patched in eAgent's core, and why: docs/BASE.md.
-module(antodon_ext).
-behaviour(eagent_ext).

-export([extension/0, approved/1, approved/2, rejected/1, sign_in/1, event/1]).
-export([response_policy/1, criticality/1, exposure/1]).

extension() ->
    #{tools => antodon_tools:specs(),
      %% fleet: a critical asset's owner's proposal (fleet_owner carries it out)
      approval_kinds => [{<<"action">>, ?MODULE}, {<<"fleet">>, fleet_owner}],
      %% what is worth a mail or a Messenger notification (not each attacker blocked)
      notify_filters => [{antodon_notify, wanted}],
      profile_sections =>
          [{<<"criticality">>, {?MODULE, criticality}, <<"1 (most critical) to 4">>},
           {<<"exposure">>, {?MODULE, exposure}, <<"internet, internal or local">>},
           {<<"response_policy">>, {?MODULE, response_policy},
            <<"an object like {\"automatic\": [\"block_ip\"]} (action names, at most 20)">>}],
      %% (explanations: eAgent's own section since its template path, PR #148)
      routes =>
          [%% the console's page and files: Antodon's own app (priv/static/antodon)
           {"/antodon", cowboy_static, {priv_file, antodon, "static/antodon/index.html"}},
           {"/antodon/[...]", cowboy_static, {priv_dir, antodon, "static/antodon"}},
           %% the owner signs in: password + authenticator code (/auth/ needs no token)
           {"/auth/owner/:action", antodon_login_handler, []},
           %% the console's data: overview, findings, events, firewall, guard, audit, owner,
           %% netaudit (the firewall and routing audit), knock (port knocking),
           %% integrity (the file integrity checks)
           {"/api/antodon/:what", antodon_handler, []},
           {"/api/antodon/:what/:id", antodon_handler, []},
           {"/api/antodon/:what/:id/:action", antodon_handler, []}],
      %% the console's API under /api/v1/ too (/api/v1/overview, /api/v1/findings/...)
      v1_paths => [{W, <<"/api/antodon/", W/binary>>}
                   || W <- [<<"overview">>, <<"findings">>, <<"events">>, <<"firewall">>, <<"guard">>, <<"audit">>,
                            <<"owner">>, <<"netaudit">>, <<"knock">>, <<"integrity">>, <<"system">>, <<"fleet">>, <<"rules">>, <<"posture">>, <<"actors">>]],
      %% once an owner exists, a browser without a session signs in as the owner
      sign_in => {?MODULE, sign_in},
      event_handlers => [{?MODULE, event}]}.

%% -- the action approval kind ---------------------------------------------------------

%% The owner approved an action: run it (its action carries the component and
%% the details: respond:request/1). eAgent calls approved/2 with the whole
%% approval: who decided goes with the action into the audit log.
approved(Action) -> respond:execute_approved(Action).
approved(Action, Approval) ->
    respond:execute_approved(Action#{<<"decided_by">> => maps:get(decided_by, Approval, null),
                                     <<"approval">> => maps:get(id, Approval, null)}).

%% Rejected: nothing to undo, nothing ran.
rejected(_Action) -> ok.

%% -- the sign-in page --------------------------------------------------------------------

%% A browser without a session: the owner's sign-in once an owner exists, else
%% eAgent's own page (the token's).
sign_in(_Req) ->
    case catch antodon_owner:configured() of
        true -> <<"/auth/owner/login">>;
        _ -> default
    end.

%% -- the audit log ----------------------------------------------------------------------

%% Every eAgent event, in the emitter's process: the ones the audit log keeps.
event(#{type := <<"approval.", Ev/binary>>, instance := Inst, data := A}) ->
    By = case Ev of <<"decided">> -> maps:get(decided_by, A, null); _ -> <<"antodon">> end,
    _ = audit_log:append(By, <<"approval.", Ev/binary>>, maps:get(id, A, null),
                         (maps:with([kind, status, summary, action, procedure, decision, note, result], A))#{instance => Inst}),
    ok;
event(#{type := <<"alert.verdict">>, instance := Inst, data := A}) ->
    _ = audit_log:append(maps:get(verdict_by, A, null), <<"finding.verdict">>, maps:get(id, A, null),
                         #{instance => Inst, verdict => maps:get(verdict, A, null), note => maps:get(verdict_note, A, null),
                           title => maps:get(title, A, maps:get(key, A, null))}),
    ok;
event(#{type := <<"profile.changed">>, instance := Inst, data := D}) ->
    _ = audit_log:append(null, <<"profile.changed">>, Inst, D),
    ok;
event(#{type := <<"instance.deleted">>, instance := Inst, data := D}) ->
    _ = audit_log:append(null, <<"profile.deleted">>, Inst, D),
    ok;
event(_) -> ok.

%% -- the profile sections -----------------------------------------------------------------

criticality(C) -> lists:member(C, [1, 2, 3, 4]).

exposure(E) -> lists:member(E, [<<"internet">>, <<"internal">>, <<"local">>]).

%% Which actions run without the owner's approval.
response_policy(#{<<"automatic">> := L} = P) when is_list(L), length(L) =< 20 ->
    map_size(maps:remove(<<"automatic">>, P)) =:= 0 andalso
        lists:all(fun(A) -> is_binary(A) andalso re:run(A, <<"^[a-z][a-z_]{1,40}$">>, [{capture, none}]) =:= match end, L);
response_policy(P) -> P =:= #{}.
