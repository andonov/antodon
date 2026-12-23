%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% detect_ioc.erl — known bad indicators (spec FR-DE-04, FR-TV-01; R0
%% W5.4): every stored event's addresses, domains, hashes and URLs are
%% looked up in the loaded lists.
%%
%% Lists: *.json in the app's priv/ioc (shipped with the package in R0;
%% signed bundles from R1) and in the detect app env ioc_dirs:
%%   {"source": "abuse.ch Feodo Tracker", "licence": "CC0-1.0",
%%    "indicators": [{"type": "ip" | "cidr" | "domain" | "sha256" | "sha1" |
%%                    "md5" | "url", "value": "...", "confidence": 0..100,
%%                    "expires": RFC 3339 | ms | null, "tags": [...]}]}
%% A list without its source and licence is refused (LIC-05); so are
%% indicators of an unknown type or a malformed value (counted, the rest
%% of the list loads). Domains match exactly (a parent domain matching
%% every subdomain would flag shared hosting); case does not matter for
%% domains and hashes. Expired indicators never match.
%%
%% A match is a hit: counted, handed to the app env on_hit {M, F} as
%% M:F(Rule, #{kind := ioc, event, indicator, field}) with Rule the list's
%% pseudo-rule (id ioc:<source>, level from the confidence). lookup/1 is
%% what the agents' ioc_lookup tool asks.
-module(detect_ioc).
-behaviour(gen_server).

-export([start_link/0, start_link/1, events/1, lookup/1, reload/0, status/0, observables/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(TAB, detect_ioc).

start_link() -> start_link(#{}).
start_link(Opts) -> gen_server:start_link({local, ?MODULE}, ?MODULE, Opts, []).

-spec events([map()]) -> ok.
events(Events) -> gen_server:cast(?MODULE, {events, Events}).

%% The live (not expired) indicators matching a value; its kind guessed
%% (IP, hash by length, URL with "://", else a domain).
-spec lookup(binary()) -> [map()].
lookup(Value) when is_binary(Value) ->
    case ets:whereis(?TAB) of
        undefined -> [];
        _ -> live(match(kind(Value), Value))
    end.

-spec reload() -> map().
reload() -> gen_server:call(?MODULE, reload, 60_000).

-spec status() -> map().
status() -> gen_server:call(?MODULE, status).

%% -- gen_server -------------------------------------------------------------------

init(Opts) ->
    ets:new(?TAB, [set, named_table, protected, {read_concurrency, true}]),
    %% the shipped lists, the owner's own (/etc/antodon/ioc.d), and the app env's
    Dirs = maps:get(dirs, Opts, [filename:join(code:priv_dir(detect), "ioc"),
                                 application:get_env(detect, owner_ioc_dir, "/etc/antodon/ioc.d")
                                 | application:get_env(detect, ioc_dirs, [])]),
    S = #{dirs => Dirs, sources => [], refused => [], hits => 0,
          on_hit => maps:get(on_hit, Opts, application:get_env(detect, on_hit, none))},
    {ok, load(S)}.

handle_call(reload, _From, S) ->
    S1 = load(S),
    {reply, summary(S1), S1};
handle_call(status, _From, S) ->
    {reply, summary(S), S}.

handle_cast({events, Events}, S) ->
    {noreply, lists:foldl(fun check_event/2, S, Events)};
handle_cast(_Msg, S) ->
    {noreply, S}.

handle_info(_Msg, S) -> {noreply, S}.
terminate(_Reason, _S) -> ok.
code_change(_Old, S, _Extra) -> {ok, S}.

%% -- Loading ------------------------------------------------------------------

load(#{dirs := Dirs} = S) ->
    ets:delete_all_objects(?TAB),
    Files = lists:sort(lists:append([filelib:wildcard(filename:join(D, "*.json")) || D <- Dirs])),
    {Sources, Refused} = lists:foldl(fun load_file/2, {[], []}, Files),
    logger:info("[detect_ioc] ~b list(s), ~b indicator(s); ~b refused",
                [length(Sources), lists:sum([N || #{indicators := N} <- Sources]), length(Refused)]),
    _ = audit_log:append(<<"antodon">>, <<"detection.indicators_loaded">>, null,
                         #{files => detect:file_hashes(Files), lists => length(Sources),
                           indicators => lists:sum([N || #{indicators := N} <- Sources]), refused => length(Refused)}),
    S#{sources := lists:reverse(Sources), refused := lists:reverse(Refused)}.

load_file(File, {Sources, Refused}) ->
    F = list_to_binary(File),
    case catch json:decode(element(2, {ok, _} = file:read_file(File))) of
        #{<<"source">> := Src, <<"licence">> := Lic, <<"indicators">> := Inds}
          when is_binary(Src), Src =/= <<>>, is_binary(Lic), Lic =/= <<>>, is_list(Inds) ->
            {Ok, Bad} = lists:foldl(fun(I, {O, B}) ->
                            case insert(Src, I) of ok -> {O + 1, B}; error -> {O, B + 1} end
                        end, {0, 0}, Inds),
            {[#{file => F, source => Src, licence => Lic, indicators => Ok, malformed => Bad} | Sources], Refused};
        #{} ->
            {Sources, [#{file => F, reason => <<"a list needs source, licence and indicators">>} | Refused]};
        _ ->
            {Sources, [#{file => F, reason => <<"not valid JSON">>} | Refused]}
    end.

insert(Src, #{<<"type">> := T, <<"value">> := V} = I) when is_binary(T), is_binary(V) ->
    Ind = #{type => T, value => V, source => Src, confidence => clamp(maps:get(<<"confidence">>, I, 50)),
            expires => expires(maps:get(<<"expires">>, I, null)), tags => maps:get(<<"tags">>, I, [])},
    case key(T, V) of
        {ok, Key} ->
            Old = case ets:lookup(?TAB, Key) of [{_, L}] -> L; [] -> [] end,
            ets:insert(?TAB, {Key, [Ind | Old]}),
            case Key of
                {cidr, Fam, Bits, _} ->
                    Lens = case ets:lookup(?TAB, {cidr_lens, Fam}) of [{_, Ls}] -> Ls; [] -> [] end,
                    ets:insert(?TAB, {{cidr_lens, Fam}, lists:usort([Bits | Lens])});
                _ -> ok
            end,
            ok;
        error -> error
    end;
insert(_, _) -> error.

%% The table key of an indicator.
key(<<"ip">>, V) ->
    case inet:parse_address(binary_to_list(V)) of
        {ok, Ip} -> {ok, {ip, norm_ip(Ip)}};
        _ -> error
    end;
key(<<"cidr">>, V) ->
    case binary:split(V, <<"/">>) of
        [A, B] ->
            case {inet:parse_address(binary_to_list(A)), catch binary_to_integer(B)} of
                {{ok, Ip}, Bits} when is_integer(Bits) ->
                    {Fam, Int, Max} = ip_int(norm_ip(Ip)),
                    case Bits >= 0 andalso Bits =< Max of
                        true -> {ok, {cidr, Fam, Bits, Int bsr (Max - Bits)}};
                        false -> error
                    end;
                _ -> error
            end;
        _ -> error
    end;
key(<<"domain">>, V) -> {ok, {domain, string:lowercase(string:trim(V, both, "."))}};
key(<<"url">>, V) -> {ok, {url, V}};
key(T, V) when T =:= <<"sha256">>; T =:= <<"sha1">>; T =:= <<"md5">> ->
    Len = #{<<"sha256">> => 64, <<"sha1">> => 40, <<"md5">> => 32},
    L = string:lowercase(V),
    case byte_size(L) =:= maps:get(T, Len) andalso re:run(L, <<"^[0-9a-f]+$">>, [{capture, none}]) =:= match of
        true -> {ok, {hash, L}};
        false -> error
    end;
key(_, _) -> error.

%% -- Matching -----------------------------------------------------------------

check_event(E, S) ->
    lists:foldl(fun({Field, Kind, V}, Acc) ->
                    case live(match(Kind, V)) of
                        [] -> Acc;
                        Inds -> lists:foldl(fun(I, A) -> hit(I, Field, E, A) end, Acc, Inds)
                    end
                end, S, observables(E)).

hit(#{source := Src, confidence := C} = I, Field, E, #{hits := N, on_hit := On} = S) ->
    Rule = #{id => <<"ioc:", Src/binary>>, title => <<"Known bad indicator (", Src/binary, ")">>,
             level => level(C), tags => maps:get(tags, I), description => <<"An event names an indicator from ", Src/binary>>},
    case On of
        {M, F} -> catch M:F(Rule, #{kind => ioc, event => E, indicator => I, field => Field});
        none -> ok
    end,
    S#{hits := N + 1}.

%% {Field, Kind, Value} of everything an event names that a list may hold.
-spec observables(map()) -> [{binary(), atom(), binary()}].
observables(E) ->
    Fields = [{[<<"src_endpoint">>, <<"ip">>], ip}, {[<<"dst_endpoint">>, <<"ip">>], ip}, {[<<"device">>, <<"ip">>], ip},
              {[<<"dst_endpoint">>, <<"hostname">>], domain}, {[<<"query">>, <<"hostname">>], domain},
              {[<<"url">>, <<"hostname">>], domain}, {[<<"url">>, <<"url_string">>], url}],
    Hashes = [{<<P/binary, ".hashes">>, hash, V}
              || {P, Path} <- [{<<"file">>, [<<"file">>, <<"hashes">>]},
                               {<<"process.file">>, [<<"process">>, <<"file">>, <<"hashes">>]}],
                 H <- list(get_in(Path, E)), V <- [get_in([<<"value">>], H)], is_binary(V)],
    [{iolist_to_binary(lists:join(<<".">>, P)), K, V} || {P, K} <- Fields, V <- [get_in(P, E)], is_binary(V)] ++ Hashes.

match(ip, V) ->
    case inet:parse_address(binary_to_list(V)) of
        {ok, Ip0} ->
            Ip = norm_ip(Ip0),
            {Fam, Int, Max} = ip_int(Ip),
            Exact = values({ip, Ip}),
            Lens = case ets:lookup(?TAB, {cidr_lens, Fam}) of [{_, Ls}] -> Ls; [] -> [] end,
            Exact ++ lists:append([values({cidr, Fam, B, Int bsr (Max - B)}) || B <- Lens]);
        _ -> []
    end;
match(domain, V) -> values({domain, string:lowercase(string:trim(V, both, "."))});
match(url, V) -> values({url, V});
match(hash, V) -> values({hash, string:lowercase(V)});
match(_, _) -> [].

values(Key) ->
    case ets:lookup(?TAB, Key) of [{_, L}] -> L; [] -> [] end.

live(Inds) ->
    Now = erlang:system_time(millisecond),
    [I || #{expires := X} = I <- Inds, X =:= null orelse X > Now].

kind(V) ->
    case inet:parse_address(binary_to_list(V)) of
        {ok, _} -> ip;
        _ ->
            case {binary:match(V, <<"://">>), byte_size(V), re:run(V, <<"^[0-9a-fA-F]+$">>, [{capture, none}])} of
                {{_, _}, _, _} -> url;
                {nomatch, L, match} when L =:= 32; L =:= 40; L =:= 64 -> hash;
                _ -> domain
            end
    end.

%% -- Helpers ------------------------------------------------------------------

summary(#{sources := Src, refused := Ref, hits := H, dirs := D}) ->
    #{sources => Src, refused => Ref, hits => H, dirs => [list_to_binary(X) || X <- D],
      indicators => lists:sum([N || #{indicators := N} <- Src])}.

level(C) when C >= 90 -> <<"high">>;
level(C) when C >= 60 -> <<"medium">>;
level(C) when C >= 30 -> <<"low">>;
level(_) -> <<"informational">>.

clamp(N) when is_integer(N) -> max(0, min(100, N));
clamp(_) -> 50.

expires(null) -> null;
expires(Ms) when is_integer(Ms) -> Ms;
expires(B) when is_binary(B) ->
    try calendar:rfc3339_to_system_time(binary_to_list(B), [{unit, millisecond}])
    catch _:_ -> null
    end;
expires(_) -> null.

%% IPv4-mapped IPv6 as IPv4.
norm_ip({0, 0, 0, 0, 0, 16#ffff, Hi, Lo}) -> {Hi bsr 8, Hi band 255, Lo bsr 8, Lo band 255};
norm_ip(Ip) -> Ip.

ip_int({A, B, C, D}) -> {4, (A bsl 24) bor (B bsl 16) bor (C bsl 8) bor D, 32};
ip_int(T) when tuple_size(T) =:= 8 -> {6, lists:foldl(fun(W, Acc) -> (Acc bsl 16) bor W end, 0, tuple_to_list(T)), 128}.

list(L) when is_list(L) -> L;
list(_) -> [].

get_in([], V) -> V;
get_in([K | Rest], M) when is_map(M) ->
    case maps:find(K, M) of {ok, V} -> get_in(Rest, V); error -> undefined end;
get_in(_, _) -> undefined.
