%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% antodon_tools.erl — Antodon's tools for its components' agents, offered
%% through eAgent's extension point (antodon_ext: tools), each run in the
%% calling agent's process:
%%
%%   events_query     the component's security events in the event store
%%   ioc_lookup       the loaded threat indicator lists (detect_ioc)
%%   firewall_state   Antodon's own firewall table, through the helper
%%   request_action   block_ip / unblock_ip for the calling component
%%   asset_action     a critical asset's owner proposes a fleet action (hold,
%%                    release, block or unblock everywhere): it waits for the
%%                    owner's approval (fleet_owner)
%%                    (respond decides: automatic, or the owner's approval)
%%
%% Until eAgent 0.6.0 these were patched into eAgent's agent_tools.
-module(antodon_tools).

-export([specs/0, tool/2]).

%% [{Name, Schema, {M, F}, Opts}] for antodon_ext: the three that only read
%% say so, so routine checks can be learned from them (fast_path)
specs() ->
    [{N, S, {?MODULE, tool}, #{read_only => N =/= request_action andalso N =/= asset_action}} || {N, S} <- maps:to_list(schemas())].

schemas() ->
    #{
        firewall_state => #{
            <<"name">> => <<"firewall_state">>,
            <<"description">> => <<"Antodon's own firewall table: which IP addresses it blocks now, in which direction, why and until when. Read only.">>,
            <<"parameters">> => #{<<"type">> => <<"object">>, <<"properties">> => #{}}
        },

        request_action => #{
            <<"name">> => <<"request_action">>,
            <<"description">> => <<"Ask for one of Antodon's actions against a threat: block_ip (drop traffic from an address for a time, 24 hours by default) or unblock_ip. Unless the owner made it automatic for this component, it waits for the owner's approval; the result says whether it ran or waits. Addresses of the owner's own sessions are refused by the helper. Give the reason in a sentence.">>,
            <<"parameters">> => #{
                <<"type">> => <<"object">>,
                <<"properties">> => #{
                    <<"action">> => #{<<"type">> => <<"string">>, <<"enum">> => [<<"block_ip">>, <<"unblock_ip">>]},
                    <<"ip">> => #{<<"type">> => <<"string">>, <<"description">> => <<"The IPv4 or IPv6 address">>},
                    <<"hours">> => #{<<"type">> => <<"integer">>, <<"description">> => <<"block_ip: how long, 1 to 720 (default 24)">>},
                    <<"direction">> => #{<<"type">> => <<"string">>, <<"enum">> => [<<"in">>, <<"out">>, <<"both">>]},
                    <<"reason">> => #{<<"type">> => <<"string">>, <<"description">> => <<"Why, in one sentence, for the owner">>},
                    <<"finding">> => #{<<"type">> => <<"string">>, <<"description">> => <<"The finding (alert id) this answers, if any">>}
                },
                <<"required">> => [<<"action">>, <<"ip">>, <<"reason">>]
            }
        },

        asset_action => #{
            <<"name">> => <<"asset_action">>,
            <<"description">> => <<"For a critical asset's owner only: propose an action across the fleet. hold (its automatic actions wait for the owner) or release an asset or a tier (target: a name; default this asset); block_everywhere or unblock_everywhere an address on every host. Nothing runs until the owner approves; give the reason in a sentence.">>,
            <<"parameters">> => #{
                <<"type">> => <<"object">>,
                <<"properties">> => #{
                    <<"action">> => #{<<"type">> => <<"string">>,
                                      <<"enum">> => [<<"hold">>, <<"release">>, <<"block_everywhere">>, <<"unblock_everywhere">>]},
                    <<"target">> => #{<<"type">> => <<"string">>, <<"description">> => <<"hold / release: an asset or a tier (default: this asset)">>},
                    <<"ip">> => #{<<"type">> => <<"string">>, <<"description">> => <<"block_everywhere / unblock_everywhere: the address">>},
                    <<"hours">> => #{<<"type">> => <<"integer">>, <<"description">> => <<"block_everywhere: how long, 1 to 720 (default 24)">>},
                    <<"reason">> => #{<<"type">> => <<"string">>, <<"description">> => <<"Why, in one sentence, for the owner">>}
                },
                <<"required">> => [<<"action">>, <<"reason">>]
            }
        },

        ioc_lookup => #{
            <<"name">> => <<"ioc_lookup">>,
            <<"description">> => <<"Is this IP address, domain, file hash or URL a known bad indicator? Looks it up in the threat lists Antodon has loaded and returns each match with its source, confidence, tags and expiry; no matches means none of the lists knows it, not that it is safe.">>,
            <<"parameters">> => #{
                <<"type">> => <<"object">>,
                <<"properties">> => #{
                    <<"value">> => #{<<"type">> => <<"string">>, <<"description">> => <<"An IP address, domain, SHA-256/SHA-1/MD5 hash or URL">>}
                },
                <<"required">> => [<<"value">>]
            }
        },

        events_query => #{
            <<"name">> => <<"events_query">>,
            <<"description">> => <<"Search this component's security events (logins, sudo, account changes, connections) in the event store, newest first: by source IP, user, words of the message, event class and outcome, over the last N minutes. With group_by, returns counts per source IP or user instead of events (e.g. how many failed logins each address made).">>,
            <<"parameters">> => #{
                <<"type">> => <<"object">>,
                <<"properties">> => #{
                    <<"minutes">> => #{<<"type">> => <<"integer">>, <<"description">> => <<"How far back, 1 to 10080 (default 60)">>},
                    <<"ip">> => #{<<"type">> => <<"string">>, <<"description">> => <<"Source or destination IP address">>},
                    <<"user">> => #{<<"type">> => <<"string">>, <<"description">> => <<"User name">>},
                    <<"text">> => #{<<"type">> => <<"string">>, <<"description">> => <<"Words that must all appear in the message">>},
                    <<"class">> => #{<<"type">> => <<"string">>,
                                     <<"enum">> => [<<"authentication">>, <<"account_change">>, <<"group_management">>,
                                                    <<"process">>, <<"network">>, <<"package">>, <<"any">>]},
                    <<"outcome">> => #{<<"type">> => <<"string">>, <<"enum">> => [<<"success">>, <<"failure">>, <<"any">>]},
                    <<"group_by">> => #{<<"type">> => <<"string">>, <<"enum">> => [<<"src_ip">>, <<"user">>]},
                    <<"limit">> => #{<<"type">> => <<"integer">>, <<"description">> => <<"Events to return, 1 to 100 (default 20)">>},
                    <<"component">> => #{<<"type">> => <<"string">>, <<"description">> => <<"Another component's id (default: this component)">>}
                }
            }
        }
    }.

%% eAgent calls M:F(Name, Args) in the caller
tool(N, Args) when is_atom(N) -> tool(atom_to_binary(N), Args);
tool(<<"firewall_state">>, _Args) -> firewall_state_tool();
tool(<<"request_action">>, Args) -> request_action_tool(Args);
tool(<<"asset_action">>, Args) ->
    case get(eagent_agent_id) of
        <<"profile-", Inst/binary>> -> fleet_owner:propose(Inst, Args, fun eagent_approvals:request/1);
        _ -> {error, <<"asset_action is for a critical asset's owner">>}
    end;
tool(<<"ioc_lookup">>, Args) -> ioc_lookup_tool(Args);
tool(<<"events_query">>, Args) -> events_query_tool(Args);
tool(Other, _) -> {error, <<"unknown Antodon tool: ", Other/binary>>}.

%% firewall_state: the helper's table (respond_helper), read in the caller.
firewall_state_tool() ->
    case code:is_loaded(respond_helper) =/= false orelse code:ensure_loaded(respond_helper) =:= {module, respond_helper} of
        false -> {error, <<"the response stage is not installed">>};
        true ->
            case respond_helper:firewall_state() of
                {ok, R} -> {ok, R};
                {error, unavailable} -> {error, <<"the privileged helper is not reachable">>};
                {error, {Code, M}} -> {error, <<Code/binary, ": ", M/binary>>}
            end
    end.

%% request_action: an action for the calling component (respond decides
%% whether it runs now or waits for the owner).
request_action_tool(#{<<"action">> := A, <<"ip">> := Ip} = Args) when is_binary(A), is_binary(Ip) ->
    case caller_component() of
        undefined -> {error, <<"request_action is for a component's agent">>};
        Inst ->
            Params0 = #{<<"ip">> => Ip, <<"reason">> => maps:get(<<"reason">>, Args, <<>>)},
            Params1 = case maps:get(<<"direction">>, Args, undefined) of
                D when is_binary(D) -> Params0#{<<"direction">> => D};
                _ -> Params0
            end,
            Params = case maps:get(<<"hours">>, Args, undefined) of
                H when is_integer(H), H >= 1, H =< 720 -> Params1#{<<"ttl_s">> => H * 3600};
                undefined -> Params1;
                _ -> Params1#{<<"ttl_s">> => bad}
            end,
            Params2 = case A of <<"unblock_ip">> -> maps:with([<<"ip">>, <<"direction">>], Params); _ -> Params end,
            Req = #{instance => Inst, action => A, params => Params2, origin => agent,
                    reason => maps:get(<<"reason">>, Args, null), by => get(eagent_agent_id),
                    finding => case maps:get(<<"finding">>, Args, null) of F when is_binary(F) -> F; _ -> null end},
            case catch respond:request(Req) of
                {ok, #{status := executed, result := R}} ->
                    {ok, #{<<"status">> => <<"executed">>, <<"result">> => R}};
                {ok, #{status := pending, approval := Id, expires_at := Exp}} ->
                    {ok, #{<<"status">> => <<"waiting for the owner's approval">>, <<"approval">> => Id,
                           <<"expires">> => iso_time(Exp)}};
                {ok, #{status := failed, error := Why}} -> {error, Why};
                {error, Why} when is_binary(Why) -> {error, Why};
                Other -> {error, iolist_to_binary(io_lib:format("~0p", [Other]))}
            end
    end;
request_action_tool(_) ->
    {error, <<"request_action needs {\"action\": \"block_ip\" | \"unblock_ip\", \"ip\": ..., \"reason\": ...}">>}.

%% ioc_lookup: the loaded indicator lists (detect_ioc), read in the caller.
ioc_lookup_tool(#{<<"value">> := V}) when is_binary(V), V =/= <<>> ->
    case ets:whereis(detect_ioc) of
        undefined -> {error, <<"no indicator lists are loaded (the detection stage is not running)">>};
        _ ->
            Ms = detect_ioc:lookup(string:trim(V)),
            {ok, #{<<"value">> => V, <<"known_bad">> => Ms =/= [],
                   <<"matches">> => [#{<<"type">> => T, <<"indicator">> => Iv, <<"source">> => S, <<"confidence">> => C,
                                       <<"tags">> => Tags, <<"expires">> => case X of null -> null; _ -> iso_time(X) end}
                                     || #{type := T, value := Iv, source := S, confidence := C, tags := Tags, expires := X} <- Ms]}}
    end;
ioc_lookup_tool(_) ->
    {error, <<"ioc_lookup needs {\"value\": \"an IP, domain, hash or URL\"}">>}.

%% events_query: the event store (evstore) through the calling agent's eyes.
%% Runs in the caller: the agent's own component is the default filter.
events_query_tool(Args) when is_map(Args) ->
    case whereis(evstore_writer) of
        undefined -> {error, <<"the event store is not running">>};
        _ ->
            Now = os:system_time(millisecond),
            Minutes = clamp(maps:get(<<"minutes">>, Args, 60), 1, 10_080),
            Component = case maps:get(<<"component">>, Args, undefined) of
                C when is_binary(C), C =/= <<>> -> C;
                _ -> caller_component()
            end,
            Filter0 = #{from => Now - Minutes * 60_000, to => Now},
            Filter1 = case Component of undefined -> Filter0; _ -> Filter0#{component => Component} end,
            Filter2 = lists:foldl(fun({K, F}, Acc) ->
                          case maps:get(K, Args, undefined) of
                              V when is_binary(V), V =/= <<>> -> Acc#{F => V};
                              _ -> Acc
                          end
                      end, Filter1, [{<<"ip">>, ip}, {<<"user">>, user}, {<<"text">>, text}]),
            Filter3 = case class_of(maps:get(<<"class">>, Args, <<"any">>)) of
                any -> Filter2;
                Uid -> Filter2#{class_uid => Uid}
            end,
            Filter = case maps:get(<<"outcome">>, Args, <<"any">>) of
                <<"success">> -> Filter3#{fields => [{[<<"status_id">>], 1}]};
                <<"failure">> -> Filter3#{fields => [{[<<"status_id">>], 2}]};
                _ -> Filter3
            end,
            case maps:get(<<"group_by">>, Args, undefined) of
                G when G =:= <<"src_ip">>; G =:= <<"user">> -> events_grouped(Filter, G, Minutes, Component);
                _ -> events_listed(Filter, clamp(maps:get(<<"limit">>, Args, 20), 1, 100), Minutes, Component)
            end
    end;
events_query_tool(_) ->
    {error, <<"events_query needs an object of arguments">>}.

events_listed(Filter, Limit, Minutes, Component) ->
    case evstore:query(Filter, #{limit => Limit}) of
        {ok, #{events := Es, next := Next}} ->
            {ok, #{<<"component">> => null_if(Component), <<"minutes">> => Minutes, <<"count">> => length(Es),
                   <<"more">> => Next =/= null, <<"events">> => [event_summary(E) || E <- Es]}};
        {error, Why} -> {error, Why}
    end.

%% Counts per source IP or user over at most 10,000 matching events.
events_grouped(Filter, By, Minutes, Component) ->
    case evstore:query(Filter, #{limit => 10_000}) of
        {ok, #{events := Es, next := Next}} ->
            Key = fun(#{event := E}) ->
                      case By of
                          <<"src_ip">> -> get_in([<<"src_endpoint">>, <<"ip">>], E);
                          <<"user">> -> get_in([<<"user">>, <<"name">>], E)
                      end
                  end,
            Groups = lists:foldl(fun(Ev, Acc) ->
                         case Key(Ev) of
                             undefined -> Acc;
                             K -> maps:update_with(K, fun({N, F, S, L}) -> {N + 1, F + failed(Ev), S + succeeded(Ev), max(L, maps:get(time, Ev))} end,
                                                   {1, failed(Ev), succeeded(Ev), maps:get(time, Ev)}, Acc)
                         end
                     end, #{}, Es),
            Rows = lists:sort(fun(A, B) -> maps:get(<<"count">>, A) >= maps:get(<<"count">>, B) end,
                              [#{By => K, <<"count">> => N, <<"failures">> => F, <<"successes">> => S,
                                 <<"last_seen">> => iso_time(L)} || {K, {N, F, S, L}} <- maps:to_list(Groups)]),
            {ok, #{<<"component">> => null_if(Component), <<"minutes">> => Minutes, <<"group_by">> => By,
                   <<"events">> => length(Es), <<"truncated">> => Next =/= null, <<"groups">> => lists:sublist(Rows, 50)}};
        {error, Why} -> {error, Why}
    end.

failed(#{event := #{<<"status_id">> := 2}}) -> 1;
failed(_) -> 0.
succeeded(#{event := #{<<"status_id">> := 1}}) -> 1;
succeeded(_) -> 0.

event_summary(#{time := T, event := E}) ->
    Base = #{<<"time">> => iso_time(T), <<"class_uid">> => maps:get(<<"class_uid">>, E, null),
             <<"activity_id">> => maps:get(<<"activity_id">>, E, null),
             <<"outcome">> => case maps:get(<<"status_id">>, E, 0) of 1 -> <<"success">>; 2 -> <<"failure">>; _ -> null end,
             <<"message">> => clip(maps:get(<<"message">>, E, <<>>), 300)},
    lists:foldl(fun({K, Path}, Acc) ->
                    case get_in(Path, E) of undefined -> Acc; V -> Acc#{K => V} end
                end, Base, [{<<"user">>, [<<"user">>, <<"name">>]}, {<<"src_ip">>, [<<"src_endpoint">>, <<"ip">>]},
                            {<<"actor">>, [<<"actor">>, <<"user">>, <<"name">>]},
                            {<<"command">>, [<<"process">>, <<"cmd_line">>]}]).

%% The component of the agent that calls (agents are "profile-<instance>").
caller_component() ->
    case get(eagent_agent_id) of
        <<"profile-", Inst/binary>> -> Inst;
        _ -> undefined
    end.

class_of(<<"authentication">>) -> 3002;
class_of(<<"account_change">>) -> 3001;
class_of(<<"group_management">>) -> 3006;
class_of(<<"process">>) -> 1007;
class_of(<<"network">>) -> 4001;
class_of(<<"package">>) -> 6002;
class_of(_) -> any.

clamp(N, Lo, Hi) when is_integer(N) -> max(Lo, min(Hi, N));
clamp(_, Lo, _Hi) -> Lo.

get_in([], V) -> V;
get_in([K | Rest], M) when is_map(M) ->
    case maps:find(K, M) of {ok, V} -> get_in(Rest, V); error -> undefined end;
get_in(_, _) -> undefined.

iso_time(Ms) -> list_to_binary(calendar:system_time_to_rfc3339(Ms, [{unit, millisecond}, {offset, "Z"}])).

clip(B, N) when is_binary(B), byte_size(B) > N -> <<(binary:part(B, 0, N))/binary, "…"/utf8>>;
clip(B, _) -> B.

null_if(undefined) -> null;
null_if(V) -> V.
