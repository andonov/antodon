%% outbound_policy.erl
%% Local-only mode: model calls, embeddings and agent HTTP tools may only
%% reach hosts that resolve to loopback or private addresses (127/8, 10/8,
%% 172.16/12, 192.168/16, ::1, fc00::/7), so prompts, documents and metrics
%% never leave the host's network.
%%
%% On by default. Turn off with AGENTS_LOCAL_ONLY=false, or
%% {openai, [{local_only, false}]} in sys.config (the env var wins).
%%
%% request/4 is a drop-in for httpc:request/4 that checks the URL first and
%% never follows redirects in local-only mode (a local URL could otherwise
%% bounce the request to an external host).
-module(outbound_policy).

-export([local_only/0, check_url/1, check_host/1, is_local_address/1, request/4]).

-spec local_only() -> boolean().
local_only() ->
    case os:getenv("AGENTS_LOCAL_ONLY") of
        V when V =:= "false"; V =:= "0"; V =:= "no" -> false;
        V when V =:= "true"; V =:= "1"; V =:= "yes" -> true;
        _ -> application:get_env(models, local_only, true) =/= false
    end.

%% ok, or why the URL may not be called.
-spec check_url(string() | binary()) -> ok | {error, term()}.
check_url(Url) ->
    case local_only() of
        false -> ok;
        true ->
            case uri_string:parse(to_list(Url)) of
                #{scheme := Scheme, host := Host}
                  when Scheme =:= "http"; Scheme =:= "https"; Scheme =:= "ws"; Scheme =:= "wss" ->
                    check_host(Host);
                _ ->
                    {error, {invalid_url, to_bin(Url)}}
            end
    end.

-spec check_host(string() | binary()) -> ok | {error, term()}.
check_host(Host0) ->
    case local_only() of
        false -> ok;
        true ->
            Host = string:trim(to_list(Host0), both, "[]"),
            case resolve(Host) of
                [] -> {error, {unresolvable_host, to_bin(Host)}};
                Addrs ->
                    case lists:all(fun is_local_address/1, Addrs) of
                        true  -> ok;
                        false -> {error, {non_local_endpoint, to_bin(Host)}}
                    end
            end
    end.

-spec request(atom(), tuple(), list(), list()) -> term().
request(Method, Request, HttpOptions, Options) ->
    case check_url(element(1, Request)) of
        ok ->
            HttpOpts = case local_only() of
                true  -> [{autoredirect, false} | lists:keydelete(autoredirect, 1, HttpOptions)];
                false -> HttpOptions
            end,
            httpc:request(Method, Request, HttpOpts, Options);
        {error, Reason} = Err ->
            logger:warning("[outbound_policy] blocked ~s ~s: ~p",
                           [Method, element(1, Request), Reason]),
            Err
    end.

-spec is_local_address(inet:ip_address()) -> boolean().
is_local_address({127, _, _, _})                       -> true;
is_local_address({10, _, _, _})                        -> true;
is_local_address({172, B, _, _}) when B >= 16, B =< 31 -> true;
is_local_address({192, 168, _, _})                     -> true;
is_local_address({0, 0, 0, 0, 0, 0, 0, 1})             -> true;
is_local_address({0, 0, 0, 0, 0, 16#ffff, A, B}) ->
    is_local_address({A bsr 8, A band 255, B bsr 8, B band 255});
is_local_address({W, _, _, _, _, _, _, _}) when W band 16#fe00 =:= 16#fc00 -> true;
is_local_address(_)                                    -> false.

%% -- Internal ---------------------------------------------------------------

resolve(Host) ->
    case inet:parse_address(Host) of
        {ok, Ip} -> [Ip];
        {error, _} ->
            V4 = case inet:getaddrs(Host, inet)  of {ok, A} -> A; _ -> [] end,
            V6 = case inet:getaddrs(Host, inet6) of {ok, B} -> B; _ -> [] end,
            V4 ++ V6
    end.

to_list(B) when is_binary(B) -> binary_to_list(B);
to_list(L) when is_list(L)   -> L.

to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L)   -> unicode:characters_to_binary(L).
