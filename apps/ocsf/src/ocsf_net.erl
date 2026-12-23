%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% ocsf_net.erl — attacks from the network as OCSF 1.9.0 events, all on the
%% firewall component (the one whose job is the host's perimeter):
%%
%%   http_request (collect_nginx)      Network Activity (Traffic), protocol http:
%%                                     url.path, status_code, the method,
%%                                     status and user agent in unmapped.http
%%   vpn_handshake_failure (openvpn)   Authentication (Logon) failed, service
%%                                     openvpn: a packet without the server's
%%                                     key, a failed handshake
%%   firewall_drop (the kernel's log)  Network Activity (Refuse): what the
%%                                     firewall's input policy dropped
%%   mail_auth_failure (postfix,       Authentication (Logon) failed, service
%%     dovecot)                        postfix or dovecot, the user tried
%%
%% The pinned schema has no HTTP Activity class: a request is a Network
%% Activity (its url and status_code are Network Activity's own).
-module(ocsf_net).

-export([map/1]).

-define(COMPONENT, <<"firewall">>).

-spec map(map()) -> map().
map(#{type := http_request, fields := F} = R) ->
    Status = maps:get(status, F),
    E = (base(network_activity, 6, R))#{
            <<"src_endpoint">> => #{<<"ip">> => maps:get(src_ip, F)},
            <<"dst_endpoint">> => local(R),
            <<"app_name">> => <<"nginx">>, <<"app_protocol_name">> => <<"http">>,
            <<"url">> => #{<<"path">> => maps:get(path, F)},
            <<"status_code">> => integer_to_binary(Status),
            <<"status_id">> => case Status >= 400 of true -> 2; false -> 1 end},
    common(with_unmapped(E, <<"http">>, #{<<"method">> => maps:get(method, F), <<"status">> => Status,
                                          <<"user_agent">> => maps:get(user_agent, F, <<>>),
                                          <<"bytes">> => maps:get(bytes, F, 0)}), R);
map(#{type := vpn_handshake_failure, fields := F} = R) ->
    E = (base(authentication, 1, R))#{
            <<"src_endpoint">> => endpoint(F), <<"dst_endpoint">> => local(R),
            <<"is_remote">> => true, <<"service">> => #{<<"name">> => <<"openvpn">>},
            %% a probe names no user (the class needs one): as ocsf_auth writes it
            <<"user">> => #{<<"name">> => <<"unknown">>},
            <<"status_id">> => 2, <<"status_detail">> => maps:get(reason, F, <<>>)},
    common(E#{<<"severity_id">> => 2}, R);
map(#{type := mail_auth_failure, fields := F, ident := Ident} = R) ->
    Service = case Ident of <<"dovecot">> -> <<"dovecot">>; _ -> <<"postfix">> end,
    E = (base(authentication, 1, R))#{
            <<"src_endpoint">> => endpoint(F), <<"dst_endpoint">> => local(R),
            <<"is_remote">> => true, <<"service">> => #{<<"name">> => Service},
            <<"user">> => #{<<"name">> => case maps:get(user, F, <<>>) of <<>> -> <<"unknown">>; U -> U end},
            <<"auth_protocol">> => maps:get(method, F, <<"unknown">>),
            <<"status_id">> => 2},
    E1 = case maps:find(attempts, F) of {ok, N} when is_integer(N) -> E#{<<"count">> => N}; _ -> E end,
    common(E1#{<<"severity_id">> => 2}, R);
map(#{type := firewall_drop, fields := F} = R) ->
    Dst0 = #{<<"ip">> => maps:get(dst_ip, F)},
    Dst = case maps:find(dst_port, F) of {ok, P} -> Dst0#{<<"port">> => P}; error -> Dst0 end,
    E = (base(network_activity, 5, R))#{
            <<"src_endpoint">> => endpoint(F), <<"dst_endpoint">> => Dst,
            <<"connection_info">> => #{<<"protocol_name">> => maps:get(proto, F, <<"unknown">>), <<"direction_id">> => 1},
            <<"status_id">> => 2},
    common(with_unmapped(E, <<"interface">>, maps:get(in, F, <<>>)), R).

base(Class, Act, #{time := T, type := Type, source := Src} = R) ->
    A0 = #{<<"component">> => ?COMPONENT, <<"record_type">> => atom_to_binary(Type), <<"source">> => atom_to_binary(Src)},
    A1 = case R of #{ident := I} -> A0#{<<"ident">> => I}; _ -> A0 end,
    A = case maps:get(cursor, R, null) of null -> A1; C -> A1#{<<"cursor">> => C} end,
    ocsf:base(Class, Act, T, A).

common(E, R) ->
    Meta = maps:get(<<"metadata">>, E),
    E#{<<"message">> => maps:get(message, R, <<>>),
       <<"metadata">> => Meta#{<<"log_name">> => case maps:get(source, R) of nginx -> <<"nginx access log">>; _ -> <<"journal">> end,
                               <<"log_provider">> => maps:get(ident, R, <<>>)}}.

with_unmapped(E, K, V) -> E#{<<"unmapped">> => maps:put(K, V, maps:get(<<"unmapped">>, E))}.

endpoint(F) ->
    E = #{<<"ip">> => maps:get(src_ip, F)},
    case maps:find(src_port, F) of {ok, P} when is_integer(P) -> E#{<<"port">> => P}; _ -> E end.

local(#{host := H}) when is_binary(H), H =/= <<>> -> #{<<"hostname">> => H};
local(_) -> #{<<"hostname">> => <<"localhost">>}.
