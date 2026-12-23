%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% netaudit_analyze.erl — the firewall and routing audit, as a pure function
%% of what the helper read (net_snapshot, docker_snapshot) and the host's
%% listening sockets.
%%
%% analyze(Net, Docker, Listeners) -> Report:
%%   public      the interfaces with a default route, and their addresses
%%   exposures   every listening port on a public address (or all of them),
%%               evaluated against the input chain for a new packet from the
%%               internet: exposed | filtered | unsure, with the rule that
%%               decided
%%   containers  per Docker container: image, state, network mode,
%%               privileged, networks (address, bridge, the host's route to
%%               it), each published port followed through NAT and FORWARD
%%               (reachable from the internet? would the host's own input
%%               chain have dropped it?), the rules that name it
%%   routes      default routes, the routing table, policy rules
%%   chains      every table and chain (policy, rules), IPv4 and IPv6, and
%%               nftables' tables that are not iptables' own
%%   findings    [#{key, severity (1 info .. 5 critical), title, detail,
%%                  evidence, recommendation, component (firewall | network)}]
%%
%% A packet "from the internet" comes from TEST-NET addresses (198.51.100.7,
%% 2001:db8::7) on the public interface, to the host's public address.
-module(netaudit_analyze).

-export([analyze/3, public/2, port_class/2]).

-define(SRC4, <<"198.51.100.7">>).
-define(SRC6, <<"2001:db8::7">>).

analyze(Net, Docker, Listeners) ->
    V4 = netaudit_ipt:parse(text(maps:get(<<"iptables">>, Net, #{}), <<"v4">>)),
    V6 = netaudit_ipt:parse(text(maps:get(<<"iptables">>, Net, #{}), <<"v6">>)),
    Routes4 = routes(maps:get(<<"routes">>, Net, #{}), <<"v4">>),
    Routes6 = routes(maps:get(<<"routes">>, Net, #{}), <<"v6">>),
    Addrs = addresses(maps:get(<<"addresses">>, Net, [])),
    Public = public(Routes4 ++ Routes6, Addrs),
    Sys = maps:get(<<"sysctl">>, Net, #{}),
    Exposures = exposures(Listeners, Public, Addrs, V4, V6),
    Containers = containers(Docker, Public, V4, Routes4),
    NftOther = nft_other(maps:get(<<"nft">>, Net, #{})),
    Findings = lists:append([
        exposure_findings(Exposures),
        container_findings(Containers, V4),
        ipv6_findings(Public, V4, V6),
        forwarding_findings(Sys, V4, V6, Containers),
        sysctl_findings(Sys),
        route_findings(Routes4, Routes6),
        shadow_findings(V4, <<"IPv4">>) ++ shadow_findings(V6, <<"IPv6">>),
        legacy_findings(Net),
        input_policy_findings(V4, V6, Public)]),
    #{public => Public,
      exposures => Exposures,
      containers => Containers,
      routes => #{v4 => Routes4, v6 => Routes6, defaults => defaults(Routes4) ++ defaults(Routes6),
                  rules => maps:get(<<"rules">>, Net, #{})},
      chains => #{v4 => chain_view(V4), v6 => chain_view(V6), nft_other => NftOther},
      sysctl => Sys,
      docker => #{available => maps:get(<<"available">>, Docker, false),
                  reason => maps:get(<<"reason">>, Docker, null)},
      findings => lists:sort(fun(A, B) -> maps:get(severity, A) >= maps:get(severity, B) end, Findings)}.

text(M, K) ->
    case maps:get(K, M, <<>>) of
        B when is_binary(B) -> B;
        _ -> <<>>      %% {"error": ...}: nothing read
    end.

%% -- addresses, routes, the public side ---------------------------------------------

%% ip -j address → [#{ifname, family, address, prefixlen, scope}]
addresses(L) when is_list(L) ->
    [#{ifname => maps:get(<<"ifname">>, I, null), family => maps:get(<<"family">>, A, null),
       address => maps:get(<<"local">>, A, null), prefixlen => maps:get(<<"prefixlen">>, A, null),
       scope => maps:get(<<"scope">>, A, null)}
     || I <- L, is_map(I), A <- maps:get(<<"addr_info">>, I, []), is_map(A)];
addresses(_) -> [].

%% ip -j route show table all → the main table's unicast routes
routes(M, K) ->
    case maps:get(K, M, []) of
        L when is_list(L) ->
            [R#{<<"family">> => K} || R <- L, is_map(R),
                                     maps:get(<<"table">>, R, <<"main">>) =:= <<"main">>,
                                     lists:member(maps:get(<<"type">>, R, <<"unicast">>), [<<"unicast">>])];
        _ -> []
    end.

defaults(Routes) -> [R || #{<<"dst">> := <<"default">>} = R <- Routes].

%% The public side: interfaces with a default route, and their addresses
%% (global scope).
public(Routes, Addrs) ->
    Ifs = lists:usort([D || #{<<"dst">> := <<"default">>, <<"dev">> := D} <- Routes]),
    #{interfaces => Ifs,
      v4 => [A || #{ifname := I, family := <<"inet">>, scope := <<"global">>, address := A} <- Addrs, lists:member(I, Ifs)],
      v6 => [A || #{ifname := I, family := <<"inet6">>, scope := <<"global">>, address := A} <- Addrs, lists:member(I, Ifs)]}.

%% -- exposures ------------------------------------------------------------------------

%% Listeners: [#{proto (tcp | udp | tcp6 | udp6), local => {Ip, Port}, state}]
exposures(Listeners, #{interfaces := Ifs, v4 := P4, v6 := P6}, _Addrs, V4, V6) ->
    If = case Ifs of [I | _] -> I; [] -> <<"eth0">> end,
    Seen = lists:usort([{base(P), Ip, Port} || #{proto := P, local := {Ip, Port}} = L <- Listeners, listening(L)]),
    lists:append([exposure(Proto, Ip, Port, If, P4, P6, V4, V6) || {Proto, Ip, Port} <- Seen]).

listening(#{proto := P, state := S}) when P =:= tcp; P =:= tcp6 -> S =:= 16#0A;
listening(#{proto := P}) when P =:= udp; P =:= udp6 -> true;
listening(_) -> false.

base(tcp6) -> tcp;
base(udp6) -> udp;
base(P) -> P.

exposure(Proto, Ip, Port, If, P4, P6, V4, V6) ->
    Any4 = Ip =:= <<"0.0.0.0">>, Any6 = Ip =:= <<"::">>,
    Targets = [{v4, A} || A <- P4, Any4 orelse Ip =:= A] ++ [{v6, A} || A <- P6, Any6 orelse Ip =:= A],
    [begin
         {Tables, Src} = case Fam of v4 -> {V4, ?SRC4}; v6 -> {V6, ?SRC6} end,
         Pkt = #{in => If, src => Src, dst => Dst, proto => Proto, dport => Port, sport => 40000,
                 state => new, local => true},
         {Verdict, Cert, Trace} = case maps:is_key(<<"filter">>, Tables) of
             true -> netaudit_ipt:eval(Tables, <<"filter">>, <<"INPUT">>, Pkt);
             false -> {accept, sure, [{<<"INPUT">>, policy, no_rules}]}
         end,
         {Class, ClassSev} = port_class(Proto, Port),
         #{proto => Proto, port => Port, bound => Ip, family => Fam, address => Dst,
           status => status(Verdict, Cert), decided_by => last_step(Trace), path => steps(Trace),
           class => Class, class_severity => ClassSev}
     end || {Fam, Dst} <- Targets].

status(accept, sure) -> exposed;
status(accept, unsure) -> unsure;
status(_, sure) -> filtered;
status(_, unsure) -> unsure.

last_step([]) -> null;
last_step(T) -> step(lists:last(T)).

steps(T) -> [step(S) || S <- T].

step({Chain, N, Target}) -> #{chain => Chain, rule => N, target => Target}.

%% What a port usually is, for how bad its exposure is.
-spec port_class(atom(), integer()) -> {binary(), 1..5}.
port_class(tcp, 22) -> {<<"SSH">>, 2};
port_class(tcp, P) when P =:= 80; P =:= 443 -> {<<"web">>, 1};
port_class(udp, P) when P =:= 1194; P =:= 51820 -> {<<"VPN">>, 1};
port_class(tcp, 1194) -> {<<"VPN">>, 1};
port_class(udp, 53) -> {<<"DNS">>, 3};
port_class(P, N) when (P =:= udp orelse P =:= tcp) andalso (N =:= 3478 orelse N =:= 3479) -> {<<"STUN/TURN">>, 1};
port_class(tcp, 5349) -> {<<"STUN/TURN">>, 1};
port_class(tcp, 8883) -> {<<"MQTT over TLS">>, 2};
port_class(tcp, 1883) -> {<<"MQTT (no TLS)">>, 3};
%% the host's DHCP client: only the DHCP server's answers come to it
port_class(udp, 68) -> {<<"DHCP client">>, 1};
port_class(tcp, 53) -> {<<"DNS">>, 3};
port_class(tcp, P) when P =:= 2375; P =:= 2376 -> {<<"Docker API">>, 5};
port_class(tcp, P) when P =:= 3306; P =:= 5432; P =:= 1433; P =:= 1521; P =:= 27017; P =:= 6379;
                        P =:= 9200; P =:= 9300; P =:= 11211; P =:= 5984; P =:= 8086; P =:= 9042 ->
    {<<"database">>, 4};
port_class(udp, 11211) -> {<<"database">>, 4};
port_class(tcp, P) when P =:= 25; P =:= 465; P =:= 587; P =:= 993; P =:= 995; P =:= 143; P =:= 110 -> {<<"mail">>, 1};
port_class(tcp, P) when P =:= 5900; P =:= 5901; P =:= 3389 -> {<<"remote desktop">>, 4};
port_class(tcp, P) when P =:= 2379; P =:= 2380; P =:= 10250; P =:= 6443; P =:= 8500; P =:= 4369;
                        P =:= 9100; P =:= 9090; P =:= 15672; P =:= 5672 -> {<<"infrastructure">>, 4};
port_class(udp, P) when P =:= 161; P =:= 123; P =:= 1900 -> {<<"UDP service">>, 3};
port_class(_, _) -> {<<"service">>, 3}.

exposure_findings(Es) ->
    [#{key => iolist_to_binary(["netaudit:exposed:", atom_to_binary(Fam), ":", atom_to_binary(P), "/", integer_to_binary(Port)]),
       component => firewall, severity => Sev,
       title => iolist_to_binary([capital(Class), " port ", integer_to_binary(Port), "/", atom_to_binary(P),
                                  " open to the internet (", fam(Fam), ")"]),
       detail => iolist_to_binary(["A service listens on ", hostport(Bound, Port),
                                   " and the input chain accepts a new ", atom_to_binary(P), " packet from any address to ",
                                   hostport(Addr, Port), case Status of unsure -> " (probably: a rule it passes uses a match not evaluated)"; _ -> "" end, "."]),
       evidence => [D || D <- [Dec], D =/= null],
       recommendation => recommend(Class, Port, P)}
     || #{status := Status, family := Fam, proto := P, port := Port, bound := Bound, address := Addr,
          class := Class, class_severity := Sev, decided_by := Dec} <- Es, Status =/= filtered].

%% "::" and 8080 → "[::]:8080"; "203.0.113.10" and 22 → "203.0.113.10:22"
hostport(Ip, Port) ->
    case binary:match(Ip, <<":">>) of
        nomatch -> [Ip, ":", integer_to_binary(Port)];
        _ -> ["[", Ip, "]:", integer_to_binary(Port)]
    end.

capital(<<C, Rest/binary>>) when C >= $a, C =< $z -> <<(C - 32), Rest/binary>>;
capital(B) -> B.

fam(v4) -> <<"IPv4">>;
fam(v6) -> <<"IPv6">>.

recommend(<<"SSH">>, _, _) ->
    <<"Expected on a server you manage remotely. Allow it only from the addresses you administer from, or keep "
      "key-only login and Antodon's SSH rules on.">>;
recommend(<<"web">>, _, _) -> <<"Expected for a public website. Make sure it is the service you mean to publish.">>;
recommend(<<"VPN">>, _, _) -> <<"Expected for a VPN server.">>;
recommend(<<"STUN/TURN">>, _, _) -> <<"Expected for a STUN/TURN server (WebRTC). A TURN server also needs its relay ports.">>;
recommend(<<"MQTT over TLS">>, _, _) ->
    <<"Expected for a public MQTT broker: make sure clients must authenticate (a password or a client certificate).">>;
recommend(<<"MQTT (no TLS)">>, _, _) ->
    <<"MQTT without TLS sends passwords and messages in clear: serve it on 8883 with TLS, or only on a private network.">>;
recommend(<<"DHCP client">>, _, _) -> <<"The host's own DHCP client (its address from the provider): expected.">>;
recommend(<<"Docker API">>, _, _) ->
    <<"The Docker API gives full control of the host to anyone who reaches it. Close it now: bind it to a Unix "
      "socket only, or allow it from nowhere in the firewall.">>;
recommend(Class, Port, P) ->
    iolist_to_binary(["If this ", Class, " must not be public, bind it to 127.0.0.1 or a private address, or allow ",
                      integer_to_binary(Port), "/", atom_to_binary(P), " only from the addresses that need it."]).

%% -- Docker ---------------------------------------------------------------------------

containers(#{<<"available">> := true} = D, Public, V4, Routes4) ->
    Nets = case maps:get(<<"networks">>, D, []) of L when is_list(L) -> L; _ -> [] end,
    Bridges = maps:from_list([{maps:get(<<"Name">>, N, <<>>), bridge_name(N)} || N <- Nets, is_map(N)]),
    [container(C, Bridges, Public, V4, Routes4) || C <- maps:get(<<"containers">>, D, []), is_map(C),
                                                  not maps:is_key(<<"error">>, C)];
containers(_, _, _, _) -> [].

bridge_name(#{<<"Options">> := #{<<"com.docker.network.bridge.name">> := B}}) -> B;
bridge_name(#{<<"Driver">> := <<"bridge">>, <<"Id">> := Id}) -> <<"br-", (binary:part(Id, 0, min(12, byte_size(Id))))/binary>>;
bridge_name(_) -> null.

container(C, Bridges, #{interfaces := Ifs, v4 := P4}, V4, Routes4) ->
    Name = string:trim(maps:get(<<"Name">>, C, <<>>), leading, "/"),
    HC = maps:get(<<"HostConfig">>, C, #{}),
    NS = maps:get(<<"NetworkSettings">>, C, #{}),
    Mode = maps:get(<<"NetworkMode">>, HC, <<"default">>),
    Networks = [#{name => N, address => maps:get(<<"IPAddress">>, V, <<>>), gateway => maps:get(<<"Gateway">>, V, <<>>),
                  bridge => maps:get(N, Bridges, null),
                  route => route_to(maps:get(<<"IPAddress">>, V, <<>>), Routes4)}
                || {N, V} <- maps:to_list(maps:get(<<"Networks">>, NS, #{})), is_map(V)],
    Ips = [A || #{address := A} <- Networks, A =/= <<>>],
    If = case Ifs of [I | _] -> I; [] -> <<"eth0">> end,
    Ports = [published(Spec, B, Ips, Networks, If, P4, V4)
             || {Spec, Bs} <- maps:to_list(case maps:get(<<"Ports">>, NS, #{}) of M when is_map(M) -> M; _ -> #{} end),
                is_list(Bs), B <- Bs, is_map(B)],
    #{name => Name, id => binary:part(maps:get(<<"Id">>, C, <<"?">>), 0, min(12, byte_size(maps:get(<<"Id">>, C, <<"?">>)))),
      image => maps:get(<<"Image">>, maps:get(<<"Config">>, C, #{}), null),
      state => maps:get(<<"Status">>, maps:get(<<"State">>, C, #{}), null),
      network_mode => Mode, privileged => maps:get(<<"Privileged">>, HC, false) =:= true,
      networks => Networks, ports => Ports,
      rules => naming_rules(Ips, V4)}.

%% The host's route to a container's address (the bridge it goes out of).
route_to(<<>>, _) -> null;
route_to(Ip, Routes) ->
    Matching = [R || #{<<"dst">> := D} = R <- Routes, D =/= <<"default">>,
                     netaudit_ipt:in_cidr(Ip, D) =:= true],
    case lists:sort(fun(A, B) -> plen(A) >= plen(B) end, Matching) of
        [R | _] -> #{dst => maps:get(<<"dst">>, R), dev => maps:get(<<"dev">>, R, null)};
        [] -> null
    end.

plen(#{<<"dst">> := D}) ->
    case binary:split(D, <<"/">>) of [_, L] -> binary_to_integer(L); _ -> 32 end.

%% A published port, followed: DNAT in nat PREROUTING, then FORWARD.
published(Spec, B, Ips, Networks, If, P4, V4) ->
    [CPortB, ProtoB] = case binary:split(Spec, <<"/">>) of [Pt, Pr] -> [Pt, Pr]; [Pt] -> [Pt, <<"tcp">>] end,
    Proto = binary_to_atom(ProtoB),
    CPort = binary_to_integer(CPortB),
    HostIp = maps:get(<<"HostIp">>, B, <<"0.0.0.0">>),
    HostPort = binary_to_integer(maps:get(<<"HostPort">>, B, <<"0">>)),
    Public = HostIp =:= <<"0.0.0.0">> orelse HostIp =:= <<"::">> orelse HostIp =:= <<>> orelse lists:member(HostIp, P4),
    Base = #{container_port => CPort, proto => Proto, host_ip => HostIp, host_port => HostPort},
    case {Public, P4, Ips} of
        {false, _, _} -> Base#{reach => local_only};
        {true, [], _} -> Base#{reach => no_public_ipv4};
        {true, _, []} -> Base#{reach => no_container_address};
        {true, [Dst | _], [CIp | _]} ->
            In = #{in => If, src => ?SRC4, dst => Dst, proto => Proto, dport => HostPort, sport => 40000,
                   state => new, local => true},
            Nat = case maps:is_key(<<"nat">>, V4) of
                true -> netaudit_ipt:eval(V4, <<"nat">>, <<"PREROUTING">>, In);
                false -> {none, sure, []}
            end,
            %% where the host sends it: its route to the container (else Docker's bridge name)
            Out = case [{R, B1} || #{address := A, route := R, bridge := B1} <- Networks, A =:= CIp] of
                [{#{dev := Dev}, _} | _] when is_binary(Dev) -> Dev;
                [{_, Br} | _] when is_binary(Br) -> Br;
                _ -> undefined
            end,
            Fwd = In#{dst := CIp, dport := CPort, out => Out, local := false},
            {FV, FC, FT} = case maps:is_key(<<"filter">>, V4) of
                true -> netaudit_ipt:eval(V4, <<"filter">>, <<"FORWARD">>, Fwd);
                false -> {accept, sure, []}
            end,
            {HV, _, HT} = case maps:is_key(<<"filter">>, V4) of
                true -> netaudit_ipt:eval(V4, <<"filter">>, <<"INPUT">>, In);
                false -> {accept, sure, []}
            end,
            Reach = case {element(1, Nat), FV} of
                {dnat, accept} -> case FC of sure -> internet; unsure -> probably_internet end;
                {dnat, _} -> blocked_in_forward;
                {_, _} -> no_dnat
            end,
            Base#{reach => Reach, container_ip => CIp, public_address => Dst,
                  nat => steps(element(3, Nat)), forward => steps(FT),
                  host_input_would => HV, host_input_decided_by => last_step(HT)}
    end.

%% The filter and nat rules that name a container's address.
naming_rules(Ips, V4) ->
    [#{table => T, chain => C, rule => maps:get(n, R), raw => maps:get(raw, R)}
     || {T, Chains} <- maps:to_list(V4), {C, #{rules := Rs}} <- maps:to_list(Chains), R <- Rs,
        names(R, Ips)].

names(R, Ips) ->
    Vals = [V || {V, _} <- [maps:get(src, R), maps:get(dst, R)]] ++
           [hd(binary:split(T, <<":">>)) || T <- [maps:get(to, R)], is_binary(T)],
    lists:any(fun(Ip) -> lists:any(fun(V) -> hd(binary:split(V, <<"/">>)) =:= Ip end, Vals) end, Ips).

container_findings(Cs, _V4) ->
    lists:append([container_findings1(C) || C <- Cs]).

container_findings1(#{name := Name} = C) ->
    Ports = [P || #{reach := R} = P <- maps:get(ports, C), R =:= internet orelse R =:= probably_internet],
    PortF = [#{key => iolist_to_binary(["netaudit:docker:", Name, ":", integer_to_binary(HP), "/", atom_to_binary(Pr)]),
               component => firewall,
               severity => case HIW of accept -> max(Sev, 2); _ -> max(Sev, 4) end,
               title => iolist_to_binary(["Container ", Name, ": ", Class, " port ", integer_to_binary(HP), "/",
                                          atom_to_binary(Pr), " published to the internet",
                                          case HIW of accept -> <<>>; _ -> <<", past the host firewall">> end]),
               detail => iolist_to_binary(["Docker forwards ", PubA, ":", integer_to_binary(HP), " to ", CIp, ":",
                                           integer_to_binary(CP), " (DNAT in nat PREROUTING, accepted in FORWARD).",
                                           case HIW of
                                               accept -> <<>>;
                                               _ -> <<" The host's input chain would drop this port: Docker's rules "
                                                      "bypass it (ufw does not filter published ports).">>
                                           end]),
               evidence => [S || S <- maps:get(nat, P) ++ maps:get(forward, P)],
               recommendation => <<"Publish it on 127.0.0.1 (\"127.0.0.1:PORT:PORT\") if only the host needs it, or "
                                   "filter it in the DOCKER-USER chain (e.g. -A DOCKER-USER -i <public interface> -p tcp "
                                   "--dport PORT -j DROP), which Docker leaves to you.">>}
             || #{host_port := HP, proto := Pr, container_port := CP, container_ip := CIp, public_address := PubA,
                  host_input_would := HIW} = P <- Ports,
                {Class, Sev} <- [port_class(Pr, CP)]],
    Priv = [#{key => <<"netaudit:docker:privileged:", Name/binary>>, component => firewall, severity => 3,
              title => <<"Container ", Name/binary, " runs privileged">>,
              detail => <<"A privileged container has the host's devices and capabilities: whoever controls it controls "
                          "the host.">>,
              evidence => [], recommendation => <<"Drop --privileged; grant only the capabilities it needs (--cap-add).">>}
            || maps:get(privileged, C)],
    Host = [#{key => <<"netaudit:docker:host-network:", Name/binary>>, component => firewall, severity => 2,
              title => <<"Container ", Name/binary, " shares the host's network">>,
              detail => <<"With --network host every port it opens is a port of the host: its exposures are among the "
                          "host's listening ports.">>,
              evidence => [], recommendation => <<"Use a bridge network and publish only the ports it needs.">>}
            || maps:get(network_mode, C) =:= <<"host">>],
    NoRoute = [#{key => <<"netaudit:docker:no-route:", Name/binary, ":", N/binary>>, component => network, severity => 2,
                 title => <<"No route from the host to container ", Name/binary, " (", N/binary, ")">>,
                 detail => <<"The host's routing table has no route to ", A/binary, ".">>, evidence => [],
                 recommendation => <<"Check the Docker network and the bridge interface.">>}
               || #{name := N, address := A, route := null} <- maps:get(networks, C), A =/= <<>>,
                  maps:get(network_mode, C) =/= <<"host">>],
    PortF ++ Priv ++ Host ++ NoRoute.

%% -- IPv6, forwarding, kernel settings, routes, chains ---------------------------------

ipv6_findings(#{v6 := []}, _, _) -> [];
ipv6_findings(#{interfaces := Ifs, v6 := [A6 | _]}, V4, V6) ->
    If = case Ifs of [I | _] -> I; [] -> <<"eth0">> end,
    Probe = 64000,
    Open4 = input(V4, #{in => If, src => ?SRC4, dst => <<"203.0.113.1">>, proto => tcp, dport => Probe,
                        sport => 40000, state => new, local => true}),
    Open6 = input(V6, #{in => If, src => ?SRC6, dst => A6, proto => tcp, dport => Probe, sport => 40000,
                        state => new, local => true}),
    case {Open4, Open6} of
        {false, true} ->
            [#{key => <<"netaudit:ipv6-open">>, component => firewall, severity => 4,
               title => <<"IPv6 is not filtered while IPv4 is">>,
               detail => <<"The host has a public IPv6 address (", A6/binary, ") and its IPv6 input chain accepts new "
                           "connections to an arbitrary port, while IPv4 drops them: every IPv6 listener is public.">>,
               evidence => [], recommendation => <<"Apply the same input policy to IPv6 (ufw: IPV6=yes in /etc/default/ufw).">>}];
        _ -> []
    end.

input(Tables, Pkt) ->
    case maps:is_key(<<"filter">>, Tables) of
        true -> element(1, netaudit_ipt:eval(Tables, <<"filter">>, <<"INPUT">>, Pkt)) =:= accept;
        false -> true
    end.

%% Forwarding on and FORWARD accepting by default, per family.
forwarding_findings(Sys, V4, V6, Containers) ->
    [forward_finding(Fam, Sysctl, Key, Containers)
     || {Fam, Sysctl, Tables, Key} <- [{<<"IPv4">>, <<"net.ipv4.ip_forward">>, V4, <<"netaudit:forward-open">>},
                                       {<<"IPv6">>, <<"net.ipv6.conf.all.forwarding">>, V6, <<"netaudit:forward-open:IPv6">>}],
        maps:get(Sysctl, Sys, null) =:= <<"1">>,
        case Tables of #{<<"filter">> := #{<<"FORWARD">> := #{policy := P}}} -> P =:= accept; _ -> true end].

forward_finding(Fam, Sysctl, Key, Containers) ->
    #{key => Key, component => network, severity => 4,
      title => <<"The host routes ", Fam/binary, " traffic for others: forwarding on, FORWARD accepts by default">>,
      detail => iolist_to_binary([Sysctl, " is 1 and the ", Fam, " FORWARD chain's policy is ACCEPT",
                                  case Containers of [] -> ""; _ -> " (Docker sets forwarding)" end,
                                  ": packets addressed elsewhere are routed through this host unless a rule drops them."]),
      evidence => [], recommendation => <<"Set the FORWARD policy to DROP and allow only the forwarding you need "
                                          "(Docker's own chains do that for containers; a VPN server needs its "
                                          "clients' traffic allowed).">>}.

sysctl_findings(Sys) ->
    Get = fun(K) -> maps:get(K, Sys, null) end,
    [F || {true, F} <- [
        {Get(<<"net.ipv4.conf.all.rp_filter">>) =:= <<"0">> andalso Get(<<"net.ipv4.conf.default.rp_filter">>) =:= <<"0">>,
         sysf(<<"rp-filter-off">>, 2, <<"Reverse-path filtering is off">>,
              <<"Packets with forged source addresses are accepted on any interface (rp_filter 0).">>,
              <<"net.ipv4.conf.all.rp_filter = 1 (strict) or 2 (loose, with several uplinks).">>)},
        {Get(<<"net.ipv4.conf.all.accept_source_route">>) =:= <<"1">>,
         sysf(<<"source-route">>, 3, <<"Source-routed packets are accepted">>,
              <<"A sender can choose the path its packets take through this host.">>,
              <<"net.ipv4.conf.all.accept_source_route = 0">>)},
        {Get(<<"net.ipv4.conf.all.accept_redirects">>) =:= <<"1">>,
         sysf(<<"accept-redirects">>, 2, <<"ICMP redirects are accepted">>,
              <<"Another host on the link can change this host's routes.">>,
              <<"net.ipv4.conf.all.accept_redirects = 0">>)},
        {Get(<<"net.ipv4.conf.all.route_localnet">>) =:= <<"1">>,
         sysf(<<"route-localnet">>, 4, <<"127.0.0.0/8 is routable (route_localnet)">>,
              <<"Services bound to localhost can be reached from outside through a DNAT rule.">>,
              <<"net.ipv4.conf.all.route_localnet = 0">>)}]].

sysf(K, Sev, Title, Detail, Rec) ->
    #{key => <<"netaudit:sysctl:", K/binary>>, component => network, severity => Sev, title => Title, detail => Detail,
      evidence => [], recommendation => Rec}.

route_findings(R4, R6) ->
    [#{key => <<"netaudit:routes:defaults:", F/binary>>, component => network, severity => 2,
       title => <<"Several default routes (", F/binary, ")">>,
       detail => iolist_to_binary(["The main table has ", integer_to_binary(length(Ds)), " default routes with the same metric: ",
                                   lists:join(", ", [iolist_to_binary([maps:get(<<"gateway">>, D, <<"?">>), " via ",
                                                                       maps:get(<<"dev">>, D, <<"?">>)]) || D <- Ds]),
                                   ". Traffic may leave by the wrong uplink, and replies by another."]),
       evidence => [], recommendation => <<"Keep one default route, or give them different metrics on purpose.">>}
     || {F, Rs} <- [{<<"IPv4">>, R4}, {<<"IPv6">>, R6}],
        Ds <- [defaults(Rs)], length(Ds) > 1,
        length(lists:usort([maps:get(<<"metric">>, D, 0) || D <- Ds])) < length(Ds)].

%% A rule after one that matches every packet and decides: never reached.
shadow_findings(Tables, Fam) ->
    [#{key => iolist_to_binary(["netaudit:shadowed:", Fam, ":", T, ":", C, ":", integer_to_binary(N)]),
       component => firewall, severity => 2,
       title => iolist_to_binary([Fam, " ", T, "/", C, ": rules ", integer_to_binary(N), " to ", integer_to_binary(Last),
                                  " are never reached"]),
       detail => iolist_to_binary(["Rule ", integer_to_binary(N - 1), " (", Raw, ") matches every packet and ends the chain:"
                                   " the rules after it never apply."]),
       evidence => [], recommendation => <<"Move the catch-all rule to the end, or remove the rules after it.">>}
     || {T, Chains} <- maps:to_list(Tables), {C, #{rules := Rs}} <- maps:to_list(Chains),
        {N, Raw, Last} <- shadowed(Rs)].

shadowed(Rs) ->
    case lists:splitwith(fun(R) -> not catch_all(R) end, Rs) of
        {_, [R, _ | _] = Tail} -> [{maps:get(n, R) + 1, maps:get(raw, R), maps:get(n, lists:last(Tail))}];
        _ -> []
    end.

catch_all(#{target := T} = R) ->
    lists:member(T, [<<"ACCEPT">>, <<"DROP">>, <<"REJECT">>]) andalso
        lists:all(fun(K) -> maps:get(K, R) =:= any end, [in, out, src, dst, proto, dports, sports, state, dst_type])
        andalso maps:get(unknown, R) =:= [] andalso maps:get(modules, R) =:= [].

%% Legacy iptables: its rules cannot be read (the helper may not open raw
%% sockets), but the tables the kernel has loaded are known: none, no rules
%% hidden from the audit. (An older helper says only whether it is installed.)
legacy_findings(Net) ->
    Rec = <<"Use iptables-nft (update-alternatives --set iptables /usr/sbin/iptables-nft) and load the rules again, "
            "so every rule is where the audit (and nft list ruleset) sees it.">>,
    case maps:get(<<"iptables_legacy">>, Net, null) of
        #{<<"tables_v4">> := T4, <<"tables_v6">> := T6} ->
            Tables = [[<<"IPv4 ">>, T] || T <- list(T4)] ++ [[<<"IPv6 ">>, T] || T <- list(T6)],
            case Tables of
                [] -> [];
                _ -> [#{key => <<"netaudit:iptables-legacy">>, component => firewall, severity => 3,
                        title => <<"Legacy iptables tables are loaded: their rules were not read">>,
                        detail => iolist_to_binary(["The kernel has legacy (x_tables) tables loaded: ",
                                                    lists:join(<<", ">>, Tables), ". Their rules apply to traffic but "
                                                    "this audit cannot read them: a hole or a block there is not seen "
                                                    "here."]),
                        evidence => [], recommendation => Rec}]
            end;
        Old when is_binary(Old), Old =/= <<"absent">> ->
            [#{key => <<"netaudit:iptables-legacy">>, component => firewall, severity => 1,
               title => <<"Legacy iptables is installed: its rules (if any) were not read">>,
               detail => <<"The audit reads nftables and iptables-nft. Rules loaded with iptables-legacy are not seen here.">>,
               evidence => [], recommendation => Rec}];
        _ -> []
    end.

list(L) when is_list(L) -> L;
list(_) -> [].

input_policy_findings(V4, V6, #{v6 := P6}) ->
    [#{key => <<"netaudit:input-accept:", Fam/binary>>, component => firewall, severity => 3,
       title => <<"The ", Fam/binary, " input chain accepts by default">>,
       detail => <<"INPUT's policy is ACCEPT and no rule drops what is not allowed: every listening port is reachable.">>,
       evidence => [], recommendation => <<"Enable a firewall that drops by default (ufw enable).">>}
     || {Fam, T, Relevant} <- [{<<"IPv4">>, V4, true}, {<<"IPv6">>, V6, P6 =/= []}], Relevant,
        input_accepts_all(T)].

input_accepts_all(T) ->
    lists:all(fun(Port) ->
                  input(T, #{in => <<"eth0">>, src => ?SRC4, dst => <<"203.0.113.1">>, proto => tcp, dport => Port,
                             sport => 40000, state => new, local => true})
              end, [64000, 64001]).

%% -- views ------------------------------------------------------------------------------

chain_view(Tables) ->
    maps:map(fun(_, Chains) ->
                 [#{chain => C, policy => case P of undefined -> null; _ -> P end, rules => [maps:with([n, raw, target], R) || R <- maps:get(rules, maps:get(C, Chains))],
                    count => N}
                  || {C, P, N} <- netaudit_ipt:chains(Chains)]
             end, Tables).

%% nftables' tables that are not iptables-nft's own (filter, nat, mangle,
%% raw, security in ip/ip6): firewalld, a hand-written nftables.conf,
%% Antodon's own (inet antodon): their base chains, hooks and policies.
nft_other(#{<<"nftables">> := Items}) when is_list(Items) ->
    Ipt = [<<"filter">>, <<"nat">>, <<"mangle">>, <<"raw">>, <<"security">>],
    [#{family => F, table => T, chain => N, hook => maps:get(<<"hook">>, Ch, null), prio => maps:get(<<"prio">>, Ch, null),
       policy => maps:get(<<"policy">>, Ch, null)}
     || #{<<"chain">> := #{<<"family">> := F, <<"table">> := T, <<"name">> := N} = Ch} <- Items,
        not (lists:member(F, [<<"ip">>, <<"ip6">>]) andalso lists:member(T, Ipt)),
        maps:is_key(<<"hook">>, Ch)];
nft_other(_) -> [].
