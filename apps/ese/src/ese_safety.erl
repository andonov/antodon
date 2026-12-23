%% ese_safety.erl
%% The Safety Validator's decision (specification §12): a pure, deterministic
%% function of a command, a snapshot of the entity's state and a versioned
%% policy. The same inputs give the same decision on every run and node.
%% What holds for every kind of entity is here; the rules particular to a kind
%% are its ese_rules module (the app env `safety_rules`, which the domain's
%% application sets; for a satellite's burns, sat_rules).
%%
%% validate(Request, Policy) with Request:
%%   command_id, sat_id (the entity's id), type, payload,
%%   expected_state_version, source_epoch, deadline_sim_ns,
%%   state #{version, epoch, lifecycle, sim_ns, last_telemetry_ns, and the domain's own}
%% returns #{decision, reason_codes, policy_version, command_id, sat_id,
%%           sim_ns, input_state_version, figures (the domain's)}
%% with decision (§12.3):
%%   approved    every check passes
%%   rejected    a deterministic check fails (a stale version, an obsolete
%%               epoch, a malformed command, or one of the domain's rules)
%%   cancelled   the command expired
%%   safe_hold   the entity is in safe_hold: no actuation
%%   deferred    data the decision needs are stale (telemetry older than
%%               telemetry_max_age_s): decide again when they are fresh
-module(ese_safety).

-export([validate/2, policy/0, load_policy/0, default_policy/0, rules/0]).

-define(KEY, {?MODULE, policy}).

%% The domain's rules (an ese_rules module).
rules() ->
    case application:get_env(ese, safety_rules) of
        {ok, M} -> M;
        undefined -> error({ese_not_configured, safety_rules})
    end.

default_policy() ->
    maps:merge(#{telemetry_max_age_s => undefined,           %% undefined: no telemetry freshness check
                 deferred_max_pending => 1000,               %% per shard (SAFE-008)
                 deferred_max_age_s => 600},
               (rules()):default_policy()).

load_policy() ->
    persistent_term:put(?KEY, maps:merge(default_policy(), application:get_env(ese, safety_policy, #{}))).

policy() -> persistent_term:get(?KEY, default_policy()).

validate(#{command_id := Cmd, sat_id := Sat, state := St} = Req, #{version := PV} = P) ->
    Base = #{command_id => Cmd, sat_id => Sat, policy_version => PV,
             sim_ns => maps:get(sim_ns, St, null), input_state_version => maps:get(version, St, null)},
    Rules = rules(),
    case Rules:schema(Req, P) of
        {error, Why} -> Base#{decision => rejected, reason_codes => Why, figures => #{}};
        {ok, Args} -> checks(Rules, Req, St, Args, P, Base)
    end;
validate(Req, #{version := PV}) ->
    #{command_id => maps:get(command_id, Req, null), sat_id => maps:get(sat_id, Req, null), policy_version => PV,
      decision => rejected, reason_codes => [malformed], figures => #{}}.

checks(Rules, Req, St, Args, P, Base) ->
    Now = maps:get(sim_ns, St),
    {Own, Figures} = Rules:checks(Req, St, Args, P),
    Stale = case maps:get(telemetry_max_age_s, P) of
        undefined -> false;
        MaxAge -> Now - maps:get(last_telemetry_ns, St, 0) > MaxAge * 1_000_000_000
    end,
    Reject = [R || {R, true} <- [
        {stale_state_version, maps:get(expected_state_version, Req, undefined) =/= maps:get(version, St, undefined)},
        {obsolete_epoch, maps:get(source_epoch, Req, 0) < maps:get(epoch, St, 0)}]] ++ Own,
    {Decision, Reasons} = if
        Now > map_get(deadline_sim_ns, Req) -> {cancelled, [command_expired]};
        map_get(lifecycle, St) =:= safe_hold -> {safe_hold, [safe_hold]};
        Reject =/= [] -> {rejected, Reject};
        Stale -> {deferred, [stale_telemetry]};
        true -> {approved, []}
    end,
    Base#{decision => Decision, reason_codes => Reasons, figures => Figures}.
