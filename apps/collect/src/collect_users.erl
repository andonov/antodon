%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% collect_users.erl — uid → user name from /etc/passwd, read again when
%% the file changes (cached in persistent_term with its mtime).
-module(collect_users).

-export([name/1, parse/1]).

-define(PASSWD, "/etc/passwd").

-spec name(non_neg_integer()) -> binary().
name(Uid) ->
    maps:get(Uid, table(), integer_to_binary(Uid)).

table() ->
    Path = application:get_env(collect, passwd, ?PASSWD),
    Mtime = filelib:last_modified(Path),
    case persistent_term:get({?MODULE, Path}, undefined) of
        {Mtime, T} -> T;
        _ ->
            T = case file:read_file(Path) of
                {ok, B} -> parse(B);
                _ -> #{}
            end,
            persistent_term:put({?MODULE, Path}, {Mtime, T}),
            T
    end.

-spec parse(binary()) -> #{non_neg_integer() => binary()}.
parse(Bin) ->
    maps:from_list([{binary_to_integer(Uid), Name}
                    || L <- binary:split(Bin, <<"\n">>, [global]),
                       [Name, _, Uid | _] <- [binary:split(L, <<":">>, [global])],
                       Name =/= <<>>, is_uid(Uid)]).

is_uid(B) -> B =/= <<>> andalso lists:all(fun(C) -> C >= $0 andalso C =< $9 end, binary_to_list(B)).
