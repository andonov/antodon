%% ese_agent.erl
%% What an entity kind gives eSE for full eagent owners (ese_eagent): the
%% behaviour of the domain's agent module, the app env `agent` (optional: a
%% domain without one has light owners only).
%%
%%   profile(Spec)           the owner agent's part that is the domain's:
%%                             owner_of     what the agent owns, in its instructions ("simulated satellite sat-1")
%%                             name, description
%%                             metrics      [#{<<"name">>, <<"unit">>, <<"description">>, <<"min">>, <<"max">>}],
%%                                          in eagent's profile form
%%                             manual       the entity's operating manual (iodata), given when the agent may
%%                                          act on it through its API
%%                             depends_on   owners it depends on besides its cluster's (optional)
%%                             monitor      eAgent's monitor section, over eSE's defaults (every 1 min,
%%                                          window 1 min, cooldown 10 min): the domain's own window, judge
%%                                          or cooldown (optional; a security domain judges over a window)
%%   readings(Ctx, D)        its readings after a step, #{binary() => number()}, into eagent's metrics
%%   api_command(Id, Json, Status)
%%                           a command from its agent through the device API (ese_device_api), other
%%                           than safe_hold and resume: {command, Type, Payload} for the entity, or
%%                           {reply, HttpCode, Body} for something the domain answers itself, or
%%                           {error, Message} for a command it does not know
-module(ese_agent).

-callback profile(Spec :: map()) -> map().
-callback readings(ese_entity:ctx(), D :: term()) -> #{binary() => number()}.
-callback api_command(Id :: binary(), Json :: map(), Status :: map()) ->
    {command, atom(), map()} | {reply, pos_integer(), map()} | {error, binary()}.
