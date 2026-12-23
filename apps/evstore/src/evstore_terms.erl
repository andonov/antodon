%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% evstore_terms.erl — what the block index knows about an OCSF event:
%% its time, its component, class and severity, and the terms a query can
%% look for (IPs, users, hashes, domains, file paths, message words).
%%
%% OCSF fields read (all optional):
%%   time                          ms since the epoch
%%   class_uid, severity_id        integers
%%   unmapped.antodon.component    the component agent the event belongs to
%%   src_endpoint.ip, dst_endpoint.ip, device.ip                ip:
%%   actor.user.name, user.name                                 user:
%%   file.hashes[].value, process.file.hashes[].value           hash:
%%   query.hostname, dst_endpoint.hostname, url.hostname        dom:
%%   file.path, process.file.path, process.executable           path:
%%   message (and raw_data, clipped)                            tok:
%% Terms are {Kind, Value} with Value lowercased where case does not matter.
%% Log text is not always valid UTF-8: such bytes are lowercased as ASCII
%% and split as bytes, never refused (a bad event must not stop a seal).
-module(evstore_terms).

-export([time/1, component/1, class/1, severity/1, terms/1, tokens/1]).

-define(MAX_TEXT, 4096).   %% bytes of message text tokenised per event

-spec time(map()) -> integer() | undefined.
time(#{<<"time">> := T}) when is_integer(T) -> T;
time(_) -> undefined.

-spec component(map()) -> binary() | null.
component(E) -> bin_or_null(get([<<"unmapped">>, <<"antodon">>, <<"component">>], E)).

-spec class(map()) -> integer() | null.
class(#{<<"class_uid">> := C}) when is_integer(C) -> C;
class(_) -> null.

-spec severity(map()) -> integer() | null.
severity(#{<<"severity_id">> := S}) when is_integer(S) -> S;
severity(_) -> null.

%% Every searchable term of an event.
-spec terms(map()) -> [{atom(), binary()}].
terms(E) ->
    Ips = [{ip, V} || P <- [[<<"src_endpoint">>, <<"ip">>], [<<"dst_endpoint">>, <<"ip">>],
                            [<<"device">>, <<"ip">>]],
                      V <- [lower(get(P, E))], V =/= undefined],
    Users = [{user, V} || P <- [[<<"actor">>, <<"user">>, <<"name">>], [<<"user">>, <<"name">>]],
                          V <- [bin(get(P, E))], V =/= undefined],
    Hashes = [{hash, V} || P <- [[<<"file">>, <<"hashes">>], [<<"process">>, <<"file">>, <<"hashes">>]],
                           H <- list(get(P, E)), V <- [lower(get([<<"value">>], H))], V =/= undefined],
    Domains = [{dom, V} || P <- [[<<"query">>, <<"hostname">>], [<<"dst_endpoint">>, <<"hostname">>],
                                 [<<"url">>, <<"hostname">>]],
                           V <- [lower(get(P, E))], V =/= undefined],
    Paths = [{path, V} || P <- [[<<"file">>, <<"path">>], [<<"process">>, <<"file">>, <<"path">>],
                                [<<"process">>, <<"executable">>]],
                          V <- [bin(get(P, E))], V =/= undefined],
    Words = [{tok, W} || W <- tokens(text(E))],
    Ips ++ Users ++ Hashes ++ Domains ++ Paths ++ Words.

%% Message words as the index and full-text queries see them: lowercase,
%% split on anything but letters, digits and . : _ - / (so IPs, paths and
%% user@host parts stay whole), at least 3 characters, distinct.
-spec tokens(binary()) -> [binary()].
tokens(Text) when is_binary(Text) ->
    Parts = case unicode:characters_to_binary(Text) of
        Utf8 when is_binary(Utf8) ->
            re:split(string:lowercase(Utf8), <<"[^\\p{L}\\p{N}._:/-]+">>, [unicode, {return, binary}]);
        _ ->
            re:split(ascii_lower(Text), <<"[^a-z0-9._:/\\x80-\\xff-]+">>, [{return, binary}])
    end,
    lists:usort([T || P <- Parts, T <- [trim_punct(P)], byte_size(T) >= 3]);
tokens(_) -> [].

%% Strip . : - / at both ends, bytewise (the text may not be valid UTF-8).
trim_punct(B) -> trim_tail(trim_head(B)).

trim_head(<<C, Rest/binary>>) when C =:= $.; C =:= $:; C =:= $-; C =:= $/ -> trim_head(Rest);
trim_head(B) -> B.

trim_tail(<<>>) -> <<>>;
trim_tail(B) ->
    case binary:last(B) of
        C when C =:= $.; C =:= $:; C =:= $-; C =:= $/ -> trim_tail(binary:part(B, 0, byte_size(B) - 1));
        _ -> B
    end.

%% -- Internal -----------------------------------------------------------------

text(E) ->
    Msg = case bin(get([<<"message">>], E)) of undefined -> <<>>; M -> M end,
    Raw = case bin(get([<<"raw_data">>], E)) of undefined -> <<>>; R -> R end,
    clip(<<Msg/binary, " ", Raw/binary>>).

clip(B) when byte_size(B) =< ?MAX_TEXT -> B;
clip(B) -> binary:part(B, 0, ?MAX_TEXT).

get([], V) -> V;
get([K | Rest], M) when is_map(M) ->
    case maps:find(K, M) of
        {ok, V} -> get(Rest, V);
        error -> undefined
    end;
get(_, _) -> undefined.

list(L) when is_list(L) -> L;
list(_) -> [].

bin(B) when is_binary(B), B =/= <<>> -> B;
bin(_) -> undefined.

lower(V) ->
    case bin(V) of
        undefined -> undefined;
        B ->
            case unicode:characters_to_binary(B) of
                U when is_binary(U) -> string:lowercase(U);
                _ -> ascii_lower(B)
            end
    end.

ascii_lower(B) -> << <<(case C of C when C >= $A, C =< $Z -> C + 32; _ -> C end)>> || <<C>> <= B >>.

bin_or_null(V) ->
    case bin(V) of undefined -> null; B -> B end.
