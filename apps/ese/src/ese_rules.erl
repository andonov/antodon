%% ese_rules.erl
%% The rules an entity kind's actuations are judged by: the behaviour a domain
%% implements for eSE's Safety Validator (ese_safety). The validator keeps
%% what holds for every kind, in this order: an expired command is cancelled,
%% an entity in safe_hold is not actuated, a stale state version or an
%% obsolete manager epoch is rejected with the domain's own rejections, and
%% stale telemetry defers the decision. The domain gives:
%%
%%   default_policy()               its policy's own limits (merged with the validator's:
%%                                  version, telemetry_max_age_s, deferred_max_pending, deferred_max_age_s)
%%   schema(Request, Policy)        {ok, Args} for a well-formed actuation, or {error, ReasonCodes}
%%   checks(Request, State, Args, Policy)
%%                                  {ReasonCodes, Figures}: what it rejects, in a fixed order, and the
%%                                  figures the decision was made on (Δv, energy, ...)
%%   violations()                   the reason codes that are safety violations when a procedure's
%%                                  action causes them (ese_procedures disables such a version)
%%
%% A rule is a pure, deterministic function of the request, the state snapshot
%% and the policy: the same inputs give the same decision on every run and node.
-module(ese_rules).

-callback default_policy() -> map().
-callback schema(Request :: map(), Policy :: map()) -> {ok, term()} | {error, [atom()]}.
-callback checks(Request :: map(), State :: map(), Args :: term(), Policy :: map()) -> {[atom()], map()}.
-callback violations() -> [atom()].
