%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% ocsf_host.erl — host collector records as OCSF 1.9.0 events.
%%
%%   process_started (collect_proc)    Process Activity (Launch): actor.process
%%                                     = the parent, process = the new one
%%   listen_opened / listen_closed     Network Activity (Listen / Close)
%%   outbound_new (collect_sockets)    Network Activity (Open, outbound)
%%   package_installed / removed /     Application Lifecycle (Install / Remove /
%%   changed (collect_packages)        Update), app = the package
%% Components: os-linux (processes), network (sockets), packages.
-module(ocsf_host).

-export([map/1]).

-spec map(map()) -> map().
map(#{type := process_started, fields := F} = R) ->
    Parent = put_opt(<<"cmd_line">>, maps:get(parent_cmdline, F, null),
                     put_opt(<<"name">>, maps:get(parent_name, F, null), #{<<"pid">> => maps:get(ppid, F)})),
    Proc0 = #{<<"pid">> => maps:get(pid, F), <<"name">> => maps:get(name, F), <<"cmd_line">> => maps:get(cmdline, F)},
    Proc1 = case maps:get(user, F, null) of
        null -> Proc0;
        U -> Proc0#{<<"user">> => user(U, maps:get(uid, F, null))}
    end,
    Proc = case maps:get(exe, F, null) of
        null -> Proc1;
        Exe -> Proc1#{<<"file">> => #{<<"path">> => Exe, <<"name">> => filename:basename(Exe), <<"type_id">> => 1}}
    end,
    common((base(process_activity, 1, R, <<"os-linux">>))#{
               <<"actor">> => #{<<"process">> => Parent},
               <<"process">> => Proc,
               <<"device">> => device(R)}, R);
map(#{type := T, fields := F} = R) when T =:= listen_opened; T =:= listen_closed ->
    Act = case T of listen_opened -> 7; listen_closed -> 2 end,
    E = (base(network_activity, Act, R, <<"network">>))#{
            <<"src_endpoint">> => #{<<"ip">> => maps:get(ip, F), <<"port">> => maps:get(port, F)},
            <<"connection_info">> => #{<<"protocol_name">> => atom_to_binary(maps:get(proto, F)),
                                       <<"direction_id">> => 0}},
    common(with_user(E, F), R);
map(#{type := outbound_new, fields := F} = R) ->
    E = (base(network_activity, 1, R, <<"network">>))#{
            <<"src_endpoint">> => #{<<"ip">> => maps:get(src_ip, F), <<"port">> => maps:get(src_port, F)},
            <<"dst_endpoint">> => #{<<"ip">> => maps:get(dst_ip, F), <<"port">> => maps:get(dst_port, F)},
            <<"connection_info">> => #{<<"protocol_name">> => <<"tcp">>, <<"direction_id">> => 2}},
    common(with_user(E, F), R);
map(#{type := T, fields := F} = R) when T =:= package_installed; T =:= package_removed; T =:= package_changed ->
    Act = case T of package_installed -> 1; package_removed -> 2; package_changed -> 8 end,
    App = #{<<"name">> => maps:get(name, F), <<"version">> => maps:get(version, F)},
    E = (base(application_lifecycle, Act, R, <<"packages">>))#{<<"app">> => App},
    E1 = case maps:get(old_version, F, null) of
        null -> E;
        Old -> E#{<<"unmapped">> => maps:put(<<"old_version">>, Old, maps:get(<<"unmapped">>, E))}
    end,
    common(E1#{<<"unmapped">> => maps:put(<<"manager">>, atom_to_binary(maps:get(manager, F)),
                                           maps:get(<<"unmapped">>, E1))}, R).

base(Class, Act, #{time := T, type := Type, source := Src}, Component) ->
    ocsf:base(Class, Act, T, #{<<"component">> => Component, <<"record_type">> => atom_to_binary(Type),
                               <<"source">> => atom_to_binary(Src)}).

common(E, #{message := M}) -> E#{<<"message">> => M}.

with_user(E, F) ->
    case maps:get(user, F, null) of
        null -> E;
        U -> E#{<<"unmapped">> => maps:put(<<"user">>, U, maps:get(<<"unmapped">>, E))}
    end.

user(Name, null) -> #{<<"name">> => Name};
user(Name, Uid) -> #{<<"name">> => Name, <<"uid">> => integer_to_binary(Uid), <<"uid_numeric">> => Uid}.

device(#{host := H}) -> #{<<"hostname">> => H, <<"type_id">> => 1}.

put_opt(_K, null, M) -> M;
put_opt(K, V, M) -> M#{K => V}.
