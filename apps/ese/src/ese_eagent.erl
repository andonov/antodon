%% ese_eagent.erl
%% Full eagent instances as the entities' owner agents (eagent,
%% https://github.com/quanterall/eagent), running in the same Erlang node.
%%
%% The entity's light owner (ese_owner) stays the device: its state, its
%% steps, commands and the Safety Validator. Its owner agent is an eagent
%% instance, as eagent is meant to be used: a profile with the entity's
%% metrics and their normal ranges, and instructions naming it (the domain's
%% part: ese_agent's profile/1); eagent's monitor checks the readings and opens
%% eagent's alerts, with a model analysis when asked; eagent's agent answers
%% questions about it. A group of entities (a cluster, a formation) can have an
%% eagent instance too, which its members depend on (eagent's owner-to-owner
%% consultation).
%%
%% With the app env eagent_device_api = BaseUrl, each entity's eagent may act on
%% it: its profile has api_base_url BaseUrl/<id> with write access and an owner
%% (eagent_owner_name, default "operator"), so a command the agent sends waits
%% in eagent's approvals for that owner and reaches the entity only when
%% approved. The device API's logic is ese_device_api; the domain serves it
%% over HTTP.
%%
%% With the app env eagent_owners = true, each entity records its readings into
%% eagent after every clock step (ese_owner, through record_readings/2). eagent
%% must be running in the node (its applications started); this module only
%% calls its API (device_profiles, device_metrics).
-module(ese_eagent).

-export([enabled/0, agent/0, attach/1, attach_group/2, profile/1, readings/2, record_readings/2, rejected/0]).

enabled() -> application:get_env(ese, eagent_owners, false).

%% The domain's agent module (ese_agent), or undefined.
agent() -> application:get_env(ese, agent, undefined).

%% A group's own eagent instance (a cluster, a formation): a component its
%% members depend on. Texts: #{name, description, instructions}.
attach_group(Id, #{name := Name, description := Desc, instructions := Instr}) ->
    {ok, _} = device_profiles:put_profile(#{
        <<"id">> => Id, <<"name">> => Name, <<"kind">> => <<"component">>,
        <<"tools">> => [<<"device_metrics">>], <<"description">> => Desc, <<"instructions">> => Instr}),
    ok.

%% An entity's eagent owner.
attach(Spec) ->
    {ok, _} = device_profiles:put_profile(profile(Spec)),
    ok.

%% Its eagent profile: the domain's part (ese_agent:profile/1) and eSE's: the
%% device API and its owner, the monitor, its dependencies, the instructions.
profile(#{id := Id} = Spec) ->
    #{owner_of := Of, name := Name, description := Desc, metrics := Metrics} = P = (agent()):profile(Spec),
    Api = case application:get_env(ese, eagent_device_api, undefined) of
        undefined -> #{};
        Base -> #{<<"api_base_url">> => iolist_to_binary([Base, "/", Id]), <<"api_access">> => <<"read_write">>,
                  <<"owner">> => #{<<"name">> => application:get_env(ese, eagent_owner_name, <<"operator">>)}}
    end,
    Manual = case map_size(Api) of
        0 -> [];
        _ -> maps:get(manual, P, [])
    end,
    maps:merge(Api, #{<<"id">> => Id, <<"name">> => Name, <<"kind">> => <<"device">>,
      <<"tools">> => [<<"device_metrics">>],
      <<"description">> => Desc,
      <<"metrics">> => Metrics,
      %% eSE's defaults, under the domain's own (its profile part's monitor: the window, the
      %% judge, the cooldown, as eAgent's monitor takes them)
      <<"monitor">> => maps:merge(#{<<"every_minutes">> => 1, <<"window_minutes">> => 1, <<"cooldown_minutes">> => 10,
                                    <<"analyze">> => application:get_env(ese, eagent_analyze, true)},
                                  maps:get(monitor, P, #{})),
      <<"depends_on">> => case maps:get(cluster_mgr, Spec, undefined) of undefined -> []; C -> [C] end
                          ++ maps:get(depends_on, P, []),
      <<"instructions">> => iolist_to_binary(["You are the owner agent of ", Of,
                                              ". Read its metrics with device_metrics (device \"", Id,
                                              "\") before answering. Answer briefly.", Manual])}).

%% After a step, from ese_owner: the domain's readings of the entity, into eagent.
record_readings(Ctx, D) ->
    case enabled() andalso agent() of
        false -> ok;
        undefined -> ok;
        A -> _ = readings(maps:get(id, Ctx), A:readings(Ctx, D)), ok
    end.

%% Readings into eagent's metric store. Readings eagent refuses (e.g. beyond
%% its metrics_max_series) are counted, not ignored: rejected/0.
readings(Id, #{} = R) ->
    case device_metrics:record(Id, R, erlang:system_time(millisecond)) of
        {ok, #{rejected := []}} -> ok;
        {ok, #{rejected := Rej}} -> count_rejected(length(Rej)), {rejected, Rej};
        Other -> count_rejected(map_size(R)), Other
    end.

count_rejected(N) ->
    C = case persistent_term:get({?MODULE, rejected}, undefined) of
        undefined -> R = counters:new(1, [write_concurrency]), persistent_term:put({?MODULE, rejected}, R), R;
        R -> R
    end,
    counters:add(C, 1, N).

rejected() ->
    case persistent_term:get({?MODULE, rejected}, undefined) of
        undefined -> 0;
        C -> counters:get(C, 1)
    end.
