%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% netaudit_ipt.erl — iptables rules as iptables-save prints them: parsed
%% into tables, chains and rules, and evaluated for a packet.
%%
%% parse(Text) -> #{Table => #{Chain => #{policy => Policy | undefined,
%%                                         rules => [Rule]}}}
%%   a Rule: #{n (1-based), raw, target, jump (true for -j, false for -g),
%%             in, out, src, dst, proto, dports, sports, state, dst_type,
%%             to (DNAT's --to-destination), unknown ([match modules not
%%             understood]), comment}; in/out/src/dst/proto are
%%             {Value, Negated} or any.
%%
%% eval(Tables, Table, Chain, Packet) -> {Verdict, Certainty, Trace}
%%   Packet: #{in, out (interface names or undefined), src, dst (addresses
%%   as binaries), proto (tcp | udp | icmp), dport, sport, state (new |
%%   established), local (dst is one of the host's own addresses)}.
%%   Verdict: accept | drop | reject | dnat (nat table: with the rule's
%%   to-destination) | return (a user chain that returns).
%%   Certainty: sure, or unsure when a rule that decided (or might have) uses
%%   a match this module does not understand (-m recent, -m set, ...).
%%   Trace: [{Chain, RuleNumber | policy, Target}] in order.
-module(netaudit_ipt).

-export([parse/1, eval/4, rule_matches/2, in_cidr/2, chains/1]).

-define(MAX_DEPTH, 32).

%% -- parsing ----------------------------------------------------------------------

-spec parse(binary()) -> map().
parse(Text) ->
    Lines = [string:trim(L) || L <- binary:split(Text, <<"\n">>, [global])],
    {_, Tables} = lists:foldl(fun line/2, {undefined, #{}}, Lines),
    %% rules in order, numbered per chain
    maps:map(fun(_, Chains) ->
                 maps:map(fun(_, #{rules := Rs} = C) ->
                              C#{rules := [R#{n => N} || {N, R} <- lists:enumerate(lists:reverse(Rs))]}
                          end, Chains)
             end, Tables).

line(<<"*", Table/binary>>, {_, T}) -> {Table, maps:put(Table, maps:get(Table, T, #{}), T)};
line(<<":", Rest/binary>>, {Table, T}) when Table =/= undefined ->
    [Chain, Policy | _] = binary:split(Rest, <<" ">>, [global, trim_all]) ++ [<<"-">>],
    Pol = case Policy of <<"-">> -> undefined; P -> binary_to_atom(string:lowercase(P)) end,
    Chains = maps:get(Table, T),
    {Table, T#{Table := Chains#{Chain => #{policy => Pol, rules => []}}}};
line(<<"-A ", Rest/binary>>, {Table, T}) when Table =/= undefined ->
    Toks = tokens(Rest),
    [Chain | Args] = Toks,
    Rule = rule(Args, (base_rule())#{raw => <<"-A ", Rest/binary>>}),
    Chains = maps:get(Table, T),
    C = maps:get(Chain, Chains, #{policy => undefined, rules => []}),
    {Table, T#{Table := Chains#{Chain => C#{rules := [Rule | maps:get(rules, C)]}}}};
line(_, Acc) -> Acc.

base_rule() ->
    #{target => undefined, jump => true, in => any, out => any, src => any, dst => any, proto => any,
      dports => any, sports => any, state => any, dst_type => any, to => undefined, unknown => [],
      comment => undefined, modules => []}.

%% iptables-save quotes comments and some arguments with "..."
tokens(B) -> tokens(binary_to_list(B), [], []).
tokens([], Cur, Acc) -> lists:reverse(push(Cur, Acc));
tokens([$" | Rest], Cur, Acc) ->
    {Q, Rest1} = quoted(Rest, []),
    tokens(Rest1, Cur ++ Q, Acc);
tokens([$\s | Rest], Cur, Acc) -> tokens(Rest, [], push(Cur, Acc));
tokens([C | Rest], Cur, Acc) -> tokens(Rest, Cur ++ [C], Acc).
quoted([], Acc) -> {lists:reverse(Acc), []};
quoted([$\\, C | Rest], Acc) -> quoted(Rest, [C | Acc]);
quoted([$" | Rest], Acc) -> {lists:reverse(Acc), Rest};
quoted([C | Rest], Acc) -> quoted(Rest, [C | Acc]).
push([], Acc) -> Acc;
push(Cur, Acc) -> [list_to_binary(Cur) | Acc].

%% A negation ("!") applies to the option after it.
rule([], R) -> R;
rule([<<"!">>, Opt | Rest], R) -> opt(Opt, Rest, true, R);
rule([Opt | Rest], R) -> opt(Opt, Rest, false, R).

opt(O, [V | Rest], Neg, R) when O =:= <<"-i">>; O =:= <<"--in-interface">> -> rule(Rest, R#{in := {V, Neg}});
opt(O, [V | Rest], Neg, R) when O =:= <<"-o">>; O =:= <<"--out-interface">> -> rule(Rest, R#{out := {V, Neg}});
opt(O, [V | Rest], Neg, R) when O =:= <<"-s">>; O =:= <<"--source">> -> rule(Rest, R#{src := {V, Neg}});
opt(O, [V | Rest], Neg, R) when O =:= <<"-d">>; O =:= <<"--destination">> -> rule(Rest, R#{dst := {V, Neg}});
opt(O, [V | Rest], Neg, R) when O =:= <<"-p">>; O =:= <<"--protocol">> -> rule(Rest, R#{proto := {string:lowercase(V), Neg}});
opt(<<"-j">>, [V | Rest], _, R) -> rule(Rest, R#{target := V, jump := true});
opt(<<"-g">>, [V | Rest], _, R) -> rule(Rest, R#{target := V, jump := false});
opt(<<"-m">>, [M | Rest], _, #{modules := Ms} = R) -> rule(Rest, R#{modules := [M | Ms]});
opt(O, [V | Rest], Neg, R) when O =:= <<"--dport">>; O =:= <<"--destination-port">>; O =:= <<"--dports">>;
                                O =:= <<"--destination-ports">> -> rule(Rest, R#{dports := {ports(V), Neg}});
opt(O, [V | Rest], Neg, R) when O =:= <<"--sport">>; O =:= <<"--source-port">>; O =:= <<"--sports">>;
                                O =:= <<"--source-ports">> -> rule(Rest, R#{sports := {ports(V), Neg}});
opt(O, [V | Rest], Neg, R) when O =:= <<"--ctstate">>; O =:= <<"--state">> ->
    rule(Rest, R#{state := {[string:lowercase(S) || S <- binary:split(V, <<",">>, [global])], Neg}});
opt(<<"--dst-type">>, [V | Rest], Neg, R) -> rule(Rest, R#{dst_type := {V, Neg}});
opt(<<"--to-destination">>, [V | Rest], _, R) -> rule(Rest, R#{to := V});
opt(<<"--comment">>, [V | Rest], _, R) -> rule(Rest, R#{comment := V});
%% options of modules we understand well enough to ignore safely
opt(O, [_ | Rest], _, R) when O =:= <<"--limit">>; O =:= <<"--limit-burst">>; O =:= <<"--log-prefix">>;
                              O =:= <<"--log-level">>; O =:= <<"--reject-with">>; O =:= <<"--to-source">>;
                              O =:= <<"--set-xmark">>; O =:= <<"--mask">>; O =:= <<"--icmp-type">>;
                              O =:= <<"--icmpv6-type">>; O =:= <<"--tcp-flags">>; O =:= <<"--set-mark">> ->
    case O of <<"--tcp-flags">> -> rule(tl_safe(Rest), R); _ -> rule(Rest, R) end;
opt(O, Rest, _, R) when O =:= <<"--log-uid">>; O =:= <<"--syn">>; O =:= <<"--random">>; O =:= <<"--random-fully">> ->
    rule(Rest, R);
%% anything else: an option of a match we don't evaluate (its value, if it
%% has one, is skipped when it does not look like an option)
opt(O, Rest, _, #{unknown := U} = R) ->
    Rest1 = case Rest of [V | T] when binary_part(V, 0, min(1, byte_size(V))) =/= <<"-">>, V =/= <<"!">> -> T; _ -> Rest end,
    rule(Rest1, R#{unknown := [O | U]}).

tl_safe([_ | T]) -> T;
tl_safe([]) -> [].

%% "22" | "1000:2000" | "80,443,8000:8100" → [{Lo, Hi}]
ports(V) ->
    [case binary:split(P, <<":">>) of
         [Lo, Hi] -> {int(Lo, 0), int(Hi, 65535)};
         [N] -> {int(N, 0), int(N, 65535)}
     end || P <- binary:split(V, <<",">>, [global, trim_all])].

int(<<>>, D) -> D;
int(B, D) -> try binary_to_integer(B) catch _:_ -> D end.

%% The chains of a table, for display: [{Chain, Policy, RuleCount}]
chains(Table) ->
    lists:sort([{C, maps:get(policy, V), length(maps:get(rules, V))} || {C, V} <- maps:to_list(Table)]).

%% -- evaluation ---------------------------------------------------------------------

-spec eval(map(), binary(), binary(), map()) -> {atom(), sure | unsure, list()}.
eval(Tables, Table, Chain, Pkt) ->
    Chains = maps:get(Table, Tables, #{}),
    case chain(Chains, Chain, Pkt, 0, sure, []) of
        {return, Cert, Trace} ->
            %% a built-in chain's end: its policy
            Pol = case maps:get(Chain, Chains, #{}) of #{policy := P} when P =/= undefined -> P; _ -> accept end,
            {Pol, Cert, lists:reverse([{Chain, policy, Pol} | Trace])};
        {V, Cert, Trace} -> {V, Cert, lists:reverse(Trace)}
    end.

chain(_Chains, _Chain, _Pkt, Depth, Cert, Trace) when Depth > ?MAX_DEPTH ->
    {return, merge(Cert, unsure), Trace};
chain(Chains, Chain, Pkt, Depth, Cert, Trace) ->
    Rules = case maps:get(Chain, Chains, undefined) of
        #{rules := Rs} -> Rs;
        undefined -> []
    end,
    rules(Rules, Chains, Chain, Pkt, Depth, Cert, Trace).

rules([], _Chains, _Chain, _Pkt, _Depth, Cert, Trace) -> {return, Cert, Trace};
rules([R | Rest], Chains, Chain, Pkt, Depth, Cert, Trace) ->
    case rule_matches(R, Pkt) of
        false -> rules(Rest, Chains, Chain, Pkt, Depth, Cert, Trace);
        Match ->
            %% a rule that might match (unsure): its decision is not certain
            Cert1 = case Match of true -> Cert; unsure -> unsure end,
            T = maps:get(target, R),
            Trace1 = [{Chain, maps:get(n, R), T} | Trace],
            case target(T) of
                continue -> rules(Rest, Chains, Chain, Pkt, Depth, Cert, Trace1);
                return -> {return, Cert1, Trace1};
                {final, V} when Match =:= unsure ->
                    %% it may not have matched: what would follow decides otherwise
                    case rules(Rest, Chains, Chain, Pkt, Depth, Cert, Trace) of
                        {V, _, _} -> {V, Cert1, Trace1};
                        {_, _, _} -> {V, unsure, Trace1}
                    end;
                {final, V} -> {V, Cert1, Trace1};
                dnat -> {dnat, Cert1, Trace1};
                {chain, Sub} ->
                    Jump = maps:get(jump, R),
                    case chain(Chains, Sub, Pkt, Depth + 1, Cert1, Trace1) of
                        {return, Cert2, Trace2} when Jump ->
                            rules(Rest, Chains, Chain, Pkt, Depth, Cert2, Trace2);
                        {return, Cert2, Trace2} -> {return, Cert2, Trace2};   %% -g: back to the caller's caller
                        Done -> Done
                    end
            end
    end.

target(<<"ACCEPT">>) -> {final, accept};
target(<<"DROP">>) -> {final, drop};
target(<<"REJECT">>) -> {final, reject};
target(<<"RETURN">>) -> return;
target(<<"DNAT">>) -> dnat;
target(T) when T =:= <<"LOG">>; T =:= <<"NFLOG">>; T =:= <<"MARK">>; T =:= <<"CONNMARK">>; T =:= <<"SNAT">>;
               T =:= <<"MASQUERADE">>; T =:= <<"TCPMSS">>; T =:= <<"CT">>; T =:= <<"NOTRACK">>;
               T =:= undefined -> continue;
target(Chain) -> {chain, Chain}.

merge(sure, sure) -> sure;
merge(_, _) -> unsure.

%% true | false | unsure (a match this module does not evaluate)
-spec rule_matches(map(), map()) -> true | false | unsure.
rule_matches(R, Pkt) ->
    Checks = [iface(maps:get(in, R), maps:get(in, Pkt, undefined)),
              iface(maps:get(out, R), maps:get(out, Pkt, undefined)),
              addr(maps:get(src, R), maps:get(src, Pkt, undefined)),
              addr(maps:get(dst, R), maps:get(dst, Pkt, undefined)),
              proto(maps:get(proto, R), maps:get(proto, Pkt, undefined)),
              port(maps:get(dports, R), maps:get(dport, Pkt, undefined)),
              port(maps:get(sports, R), maps:get(sport, Pkt, undefined)),
              state(maps:get(state, R), maps:get(state, Pkt, new)),
              dst_type(maps:get(dst_type, R), Pkt)],
    Unknown = maps:get(unknown, R),
    case lists:member(false, Checks) of
        true -> false;
        false ->
            case lists:member(unsure, Checks) orelse Unknown =/= [] of
                true -> unsure;
                false -> true
            end
    end.

neg({V, true}) -> not V;
neg({V, false}) -> V.

iface(any, _) -> true;
iface({_, _}, undefined) -> unsure;
iface({Name, Neg}, If) ->
    M = case binary:last(Name) of
        $+ -> binary:longest_common_prefix([Name, If]) >= byte_size(Name) - 1;
        _ -> Name =:= If
    end,
    neg({M, Neg}).

addr(any, _) -> true;
addr({_, _}, undefined) -> unsure;
addr({Cidr, Neg}, Ip) ->
    case in_cidr(Ip, Cidr) of
        unknown -> unsure;
        M -> neg({M, Neg})
    end.

proto(any, _) -> true;
proto({<<"all">>, Neg}, _) -> neg({true, Neg});
proto({_, _}, undefined) -> unsure;
proto({P, Neg}, Pp) -> neg({P =:= atom_to_binary(Pp), Neg}).

port(any, _) -> true;
port({_, _}, undefined) -> unsure;
port({Ranges, Neg}, N) -> neg({lists:any(fun({Lo, Hi}) -> N >= Lo andalso N =< Hi end, Ranges), Neg}).

state(any, _) -> true;
state({States, Neg}, S) ->
    In = case S of
        new -> lists:member(<<"new">>, States);
        established -> lists:member(<<"established">>, States) orelse lists:member(<<"related">>, States)
    end,
    neg({In, Neg}).

dst_type(any, _) -> true;
dst_type({<<"LOCAL">>, Neg}, #{local := L}) -> neg({L, Neg});
dst_type({_, _}, _) -> unsure.

%% Is an IPv4/IPv6 address in a CIDR (or equal to an address)?
-spec in_cidr(binary(), binary()) -> boolean() | unknown.
in_cidr(Ip, Cidr) ->
    {Net, Len} = case binary:split(Cidr, <<"/">>) of
        [N, L] -> {N, L};
        [N] -> {N, undefined}
    end,
    case {inet:parse_address(binary_to_list(Ip)), inet:parse_address(binary_to_list(Net))} of
        {{ok, A}, {ok, B}} when tuple_size(A) =:= tuple_size(B) ->
            Bits = tuple_size(A) * case tuple_size(A) of 4 -> 8; 8 -> 16 end,
            Prefix = case Len of
                undefined -> Bits;
                L1 ->
                    case catch binary_to_integer(L1) of
                        I when is_integer(I) -> I;
                        _ -> mask_len(L1)
                    end
            end,
            case Prefix of
                unknown -> unknown;
                _ -> bits(A) bsr (Bits - Prefix) =:= bits(B) bsr (Bits - Prefix)
            end;
        {{ok, _}, {ok, _}} -> false;     %% IPv4 against an IPv6 network
        _ -> unknown
    end.

%% "255.255.255.0" → 24
mask_len(M) ->
    case inet:parse_ipv4strict_address(binary_to_list(M)) of
        {ok, T} -> length([x || <<1:1>> <= <<(bits(T)):32>>]);
        _ -> unknown
    end.

bits({A, B, C, D}) -> (A bsl 24) bor (B bsl 16) bor (C bsl 8) bor D;
bits(T) when tuple_size(T) =:= 8 -> lists:foldl(fun(W, Acc) -> (Acc bsl 16) bor W end, 0, tuple_to_list(T)).
