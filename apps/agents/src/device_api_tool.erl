%% device_api_tool.erl
%% The `device_api` agent tool: HTTP calls to one device's own API, as set in
%% its profile (api_base_url). The agent passes a path, never a host, so it
%% can only reach that device; GET is always allowed, other methods only when
%% the profile says "api_access": "read_write". Requests go through
%% outbound_policy (local addresses only, no redirects).
%%
%% A write to an instance with an owner waits for that owner by default
%% (eagent_approvals): it is not made, and the model is told so;
%% call_approved/1 makes it once the owner approves.
-module(device_api_tool).

-export([call/1, call_approved/1]).

-define(TIMEOUT_MS, 15_000).
-define(MAX_BODY, 256 * 1024).
-define(WRITE_METHODS, [<<"POST">>, <<"PUT">>, <<"PATCH">>, <<"DELETE">>]).

-spec call(map()) -> {ok, binary()} | {error, term()}.
call(Args) ->
    call(Args, owner_decides).

%% A write the owner approved (eagent_approvals:decide/4): made now.
-spec call_approved(map()) -> {ok, binary()} | {error, term()}.
call_approved(Args) ->
    call(Args, approved).

call(Args, Gate) ->
    Device = maps:get(<<"device">>, Args, undefined),
    Method = string:uppercase(maps:get(<<"method">>, Args, <<"GET">>)),
    case profile(Device) of
        {error, _} = E -> E;
        {ok, Base, Access} ->
            case allowed(Method, Access) of
                {error, _} = E -> E;
                ok ->
                    case build_url(Base, maps:get(<<"path">>, Args, undefined), maps:get(<<"query">>, Args, #{})) of
                        {error, _} = E -> E;
                        {ok, Url} ->
                            case Gate =:= owner_decides andalso lists:member(Method, ?WRITE_METHODS)
                                 andalso owner_decides(Device) of
                                true  -> wait_for_owner(Device, Method, Args);
                                false -> request(Method, Url, maps:get(<<"body">>, Args, undefined))
                            end
                    end
            end
    end.

%% -- Internal -----------------------------------------------------------------

owner_decides(Device) ->
    case catch device_profiles:get_profile(Device) of
        {ok, P} -> maps:get(writes, eagent_approvals:policy(P));
        _ -> false
    end.

%% Queue the write for the owner; tell the model plainly that it did not
%% happen yet, so it says so instead of claiming success.
wait_for_owner(Device, Method, Args) ->
    Action = maps:with([<<"device">>, <<"path">>, <<"method">>, <<"query">>, <<"body">>],
                       Args#{<<"method">> => Method}),
    Summary = <<Method/binary, " ", (maps:get(<<"path">>, Args, <<>>))/binary>>,
    case catch eagent_approvals:request(#{instance => Device, kind => write, action => Action,
                                         summary => Summary}) of
        {ok, #{id := Id, owner := Owner}} ->
            Name = case Owner of #{<<"name">> := N} -> N; _ -> <<"the owner">> end,
            {ok, jsx:encode(#{<<"status">> => <<"waiting_for_owner">>, <<"approval_id">> => Id,
                              <<"owner">> => Name,
                              <<"message">> => <<"Not done yet: this change waits for ", Name/binary,
                                                 "'s approval (request ", Id/binary, "). Tell the user it is "
                                                 "pending; do not repeat the call.">>})};
        Other ->
            {error, {approval_unavailable, Other}}
    end.

profile(Device) when is_binary(Device) ->
    case catch device_profiles:get_profile(Device) of
        {ok, #{<<"api_base_url">> := Base} = P} ->
            {ok, Base, maps:get(<<"api_access">>, P, <<"read">>)};
        {ok, _} ->
            {error, {no_device_api, Device, <<"the profile has no api_base_url">>}};
        _ ->
            {error, {unknown_device, Device}}
    end;
profile(_) ->
    {error, {missing_argument, <<"device">>}}.

allowed(<<"GET">>, _) -> ok;
allowed(<<"HEAD">>, _) -> ok;
allowed(M, <<"read_write">>) ->
    case lists:member(M, ?WRITE_METHODS) of
        true  -> ok;
        false -> {error, {method_not_supported, M}}
    end;
allowed(M, _) ->
    {error, {read_only_device_api, M,
             <<"this device's profile allows only GET; set \"api_access\": \"read_write\" to allow writes">>}}.

%% Path must be relative to the device's base URL: no scheme, host, "..",
%% or fragments.
build_url(Base, Path, Query) when is_binary(Path) ->
    Bad = binary:match(Path, [<<"://">>, <<"..">>, <<"#">>, <<"\\">>]) =/= nomatch
          orelse byte_size(Path) =:= 0 orelse binary:first(Path) =/= $/,
    case Bad of
        true -> {error, {invalid_path, Path, <<"use a path like /status under the device's API">>}};
        false ->
            Q = case Query of
                M when is_map(M), map_size(M) > 0 ->
                    <<"?", (uri_string:compose_query([{to_bin(K), to_bin(V)} || {K, V} <- maps:to_list(M)]))/binary>>;
                _ -> <<>>
            end,
            {ok, binary_to_list(<<(string:trim(Base, trailing, "/"))/binary, Path/binary, Q/binary>>)}
    end;
build_url(_, _, _) ->
    {error, {missing_argument, <<"path">>}}.

request(Method, Url, Body) ->
    HttpOpts = [{timeout, ?TIMEOUT_MS}, {connect_timeout, 5000}],
    Opts = [{body_format, binary}],
    M = method_atom(Method),
    Req = case M of
        _ when M =:= get; M =:= head; M =:= delete -> {Url, []};
        _ -> {Url, [], "application/json", encode_body(Body)}
    end,
    Result = outbound_policy:request(M, Req, HttpOpts, Opts),
    case Result of
        {ok, {{_, Status, _}, Headers, RespBody}} ->
            Truncated = byte_size(RespBody) > ?MAX_BODY,
            Kept = case Truncated of true -> binary:part(RespBody, 0, ?MAX_BODY); false -> RespBody end,
            {ok, jsx:encode(#{<<"status">> => Status,
                              <<"content_type">> => to_bin(proplists:get_value("content-type", Headers, "")),
                              <<"body">> => text(Kept),
                              <<"truncated">> => Truncated})};
        {error, Reason} ->
            {error, {device_api_failed, Reason}}
    end.

encode_body(undefined) -> <<>>;
encode_body(B) when is_binary(B) -> B;
encode_body(B) -> jsx:encode(B).

%% Fixed set: never turn model-supplied text into atoms.
method_atom(<<"GET">>) -> get;
method_atom(<<"HEAD">>) -> head;
method_atom(<<"POST">>) -> post;
method_atom(<<"PUT">>) -> put;
method_atom(<<"PATCH">>) -> patch;
method_atom(<<"DELETE">>) -> delete.

%% JSON strings must be valid UTF-8; show binary payloads as a note.
text(B) ->
    case unicode:characters_to_binary(B) of
        Bin when is_binary(Bin) -> Bin;
        _ -> <<"(", (integer_to_binary(byte_size(B)))/binary, " bytes of non-text data)">>
    end.

to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L);
to_bin(N) when is_integer(N) -> integer_to_binary(N);
to_bin(F) when is_float(F) -> float_to_binary(F, [short]);
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8).
