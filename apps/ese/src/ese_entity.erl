%% ese_entity.erl
%% What an entity kind gives eSE: the behaviour a domain implements so that
%% ese_owner can own one of its entities (a satellite, a drone, a robot).
%%
%% ese_owner keeps what every owned entity has: its state version and manager
%% epoch, commands at the current version, deadline and epoch, idempotency,
%% alerts and the lifecycle (active, degraded, safe_hold), clock fencing,
%% snapshots and recovery, every actuation through the Safety Validator, and
%% procedures. The domain keeps the rest, as an opaque term D:
%%
%%   init(Spec)                  D from the entity's spec
%%   telemetry(Sample, D)        a sensor sample applied (its sim_ns already checked)
%%   fault(Fault, D)             a fault injected (tests and scenarios)
%%   limits(D)                   the alert keys its limits violate now
%%   severity(Key)               warning | critical
%%   valid(D)                    is its critical state valid? false puts it in safe_hold
%%   actions()                   the command types that actuate: each passes the Safety Validator
%%   validator_state(D)          what the Safety Validator decides on (merged with the owner's version, epoch, ...)
%%   start_action(Verdict, Type, Payload, Ctx, D)
%%                               the one place an approved actuation starts
%%   hold(D)                     safe hold: stop every actuation
%%   advance(Ctx, ToNs, D)       its state at ToNs: {Status, D1}, or {failed, Why} (nothing committed)
%%   step_actions(Ctx, D)        after a step, the procedure actions it proposes:
%%                               [#{procedure, version, key, type, payload, event => {Name, Map}}]
%%   report(Ctx, D)              its part of the summary its manager aggregates (and readings for its agent)
%%   summary(D), physics_state(D)  its part of the views
%%
%% and for the rest of the engine:
%%
%%   limit_defaults()            its limits' defaults (ese_limits; the app env `limits` overrides them)
%%   aggregate0(), aggregate_merge(A, B)
%%                               its fields in the managers' aggregates: their empty value, and two merged
%%   cluster_goal(Goal, Latest)  a goal as a cluster passes it to its entities, given the cluster's latest
%%                               aggregate (undefined before the first)
%%   procedures()                the procedures installed active at start, when no version of them exists
%%   incident_prompt(MgrId, Agg)  optional: what a cluster manager asks the model when its aggregate
%%                               first shows degraded or held entities (default: a text about them)
%%   incident_rules(Agg)         optional: the no-model path's analysis of that aggregate
%%   action_rejected(Ctx, Action, ReasonCodes, D)
%%                               optional: one of its step_actions the Safety Validator refused, and why;
%%                               the domain's state after it (the owner commits it as a new version)
%%   validator_state(Type, Payload, D)
%%                               optional: what the Safety Validator decides this actuation on, when
%%                               less than validator_state/1 will do (the facts this action needs, not a
%%                               whole collection copied on every command)
%%   validator_route()           optional: cluster (the default: a cluster's actuations are decided by one
%%                               shard of the Safety Validator) or entity (each entity's by its own shard:
%%                               for entities that decide nothing together)
%%   unversioned_actions()       optional: the actions() a command may name without an expected_state_version,
%%                               decided on the owner's current state (actions that commute, such as many callers
%%                               each taking one from a shared count at once)
%%   plural()                    what its entities are called, for texts ("satellites")
%%
%% The domain is the application's `entity` (module/0).
%% Ctx is #{id, version, epoch, sim_ns, lifecycle, objective, cluster_mgr}.
-module(ese_entity).

-export([module/0, unversioned/1]).

-type d() :: term().
-type ctx() :: #{id := binary(), version := non_neg_integer(), epoch := non_neg_integer(), sim_ns := integer(),
                 lifecycle := atom(), objective := undefined | map(), cluster_mgr := undefined | binary()}.
-export_type([ctx/0]).

-callback init(Spec :: map()) -> {ok, d()}.
-callback telemetry(Sample :: map(), d()) -> d().
-callback fault(Fault :: atom(), d()) -> d().
-callback limits(d()) -> [atom()].
-callback severity(Key :: atom()) -> warning | critical.
-callback valid(d()) -> boolean().
-callback actions() -> [atom()].
-callback validator_state(d()) -> map().
-callback start_action(Verdict :: map(), Type :: atom(), Payload :: map(), ctx(), d()) -> d().
-callback hold(d()) -> d().
-callback advance(ctx(), ToNs :: integer(), d()) -> {atom(), d()} | {failed, term()}.
-callback step_actions(ctx(), d()) -> [map()].
-callback report(ctx(), d()) -> map().
-callback summary(d()) -> map().
-callback physics_state(d()) -> map().
-callback limit_defaults() -> map().
-callback aggregate0() -> map().
-callback aggregate_merge(A :: map(), B :: map()) -> map().
-callback cluster_goal(Goal :: map(), Latest :: undefined | map()) -> map().
-callback procedures() -> [map()].
-callback plural() -> string().
-callback action_rejected(ctx(), Action :: map(), ReasonCodes :: [atom()], d()) -> d().
-callback unversioned_actions() -> [atom()].
-callback validator_state(Type :: atom(), Payload :: map(), d()) -> map().
-callback validator_route() -> cluster | entity.
-callback incident_prompt(MgrId :: binary(), Agg :: map()) -> binary().
-callback incident_rules(Agg :: map()) -> binary().
-optional_callbacks([action_rejected/4, unversioned_actions/0, validator_state/3, validator_route/0,
                     incident_prompt/2, incident_rules/1]).

%% The domain module of this node's entities: the app env `entity`, which the
%% domain's application sets (an engine without a domain has nothing to own).
module() ->
    case application:get_env(ese, entity) of
        {ok, M} -> M;
        undefined -> error({ese_not_configured, entity})
    end.

%% The domain's unversioned_actions/0, or none.
unversioned(Mod) ->
    case erlang:function_exported(Mod, unversioned_actions, 0) of
        true -> Mod:unversioned_actions();
        false -> []
    end.
