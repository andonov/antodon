%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% integrity_diff.erl — what changed between two states of the watched files
%% (the helper's file_states), as findings. Pure.
%%
%%   changes(Old, New, PackageActivity) -> [Change]
%%   Change: #{path, kind, change (added | removed | modified | metadata),
%%             component, severity (1..5), title, detail, during_package}
%%
%% What changed is said as plainly as the file allows: the lines added and
%% removed (files without secrets), whose entry changed (/etc/shadow,
%% /etc/gshadow: user names only), the mode, owner or symlink target. A
%% change while a package was being installed or upgraded is informational
%% (a package's own scripts change /etc), except where no package writes:
%% users' SSH keys, users' crontabs, /etc/ld.so.preload.
-module(integrity_diff).

-export([changes/3, line_diff/2, component/1]).

-define(MAX_LINES, 20).
-define(MAX_LINE_LEN, 200).

-spec changes(map(), map(), boolean()) -> [map()].
changes(Old, New, Pkg) ->
    Paths = lists:usort(maps:keys(Old) ++ maps:keys(New)),
    lists:append([change(P, maps:get(P, Old, absent()), maps:get(P, New, absent()), Pkg) || P <- Paths]).

absent() -> #{<<"exists">> => false}.

change(_P, #{<<"exists">> := false}, #{<<"exists">> := false}, _) -> [];
change(P, #{<<"exists">> := false}, New, Pkg) ->
    [finding(P, New, added, <<"added">>, added_detail(New), Pkg)];
change(P, Old, #{<<"exists">> := false} = New, Pkg) ->
    [finding(P, Old#{<<"kind">> => maps:get(<<"kind">>, New, maps:get(<<"kind">>, Old, <<"other">>))},
             removed, <<"removed">>, <<"The file is gone.">>, Pkg)];
change(P, Old, New, Pkg) ->
    Content = differ(<<"sha256">>, Old, New) orelse differ(<<"symlink">>, Old, New),
    Meta = [M || M <- [<<"mode">>, <<"uid">>, <<"gid">>], differ(M, Old, New)],
    case {Content, Meta} of
        {false, []} -> [];
        {true, _} -> [finding(P, New, modified, <<"changed">>, iolist_to_binary([content_detail(Old, New), meta_detail(Meta, Old, New)]), Pkg)];
        {false, _} -> [finding(P, New, metadata, <<"permissions changed">>, meta_detail(Meta, Old, New), Pkg)]
    end.

differ(K, A, B) -> maps:get(K, A, null) =/= maps:get(K, B, null).

finding(P, St, Change, Verb, Detail, Pkg) ->
    Kind = maps:get(<<"kind">>, St, <<"other">>),
    Unpackaged = unpackaged(P, Kind),
    During = Pkg andalso not Unpackaged,
    Sev = case During of true -> 1; false -> severity(P, Kind, Change) end,
    #{path => P, kind => Kind, change => Change, component => component(Kind), severity => Sev,
      during_package => During,
      title => iolist_to_binary([label(Kind), <<": ">>, P, <<" ">>, Verb,
                                 case During of true -> <<" (during a package change)">>; false -> <<>> end]),
      detail => iolist_to_binary([Detail,
                                  case During of
                                      true -> <<"\nA package was being installed or upgraded at the time (dpkg's log): "
                                                "most likely its own scripts.">>;
                                      false -> <<>>
                                  end])}.

%% No package writes these: a change is someone's.
unpackaged(P, Kind) ->
    Kind =:= <<"ssh_keys">> orelse P =:= <<"/etc/ld.so.preload">> orelse
        binary:longest_common_prefix([P, <<"/var/spool/cron/crontabs/">>]) =:= 25.

severity(<<"/etc/ld.so.preload">>, _, removed) -> 3;
severity(<<"/etc/ld.so.preload">>, _, _) -> 5;          %% a library loaded into every program
severity(_, _, removed) -> 2;
severity(_, <<"ssh_keys">>, metadata) -> 2;
severity(_, <<"ssh_keys">>, _) -> 4;                     %% a key that logs in
severity(P, <<"accounts">>, _) when P =:= <<"/etc/shadow">>; P =:= <<"/etc/gshadow">> -> 3;  %% passwords change
severity(_, <<"accounts">>, _) -> 4;
severity(_, <<"sudo">>, _) -> 4;
severity(P, <<"ssh">>, _) -> case binary:match(P, <<"_key.pub">>) of nomatch -> 3; _ -> 4 end;  %% a host key replaced
severity(_, <<"cron">>, metadata) -> 2;
severity(_, <<"cron">>, _) -> 4;
severity(_, <<"pam">>, _) -> 4;
severity(_, <<"antodon">>, _) -> 4;
severity(<<"/etc/nsswitch.conf">>, _, _) -> 4;
severity(_, _, metadata) -> 2;
severity(_, _, _) -> 3.

-spec component(binary()) -> binary().
component(K) when K =:= <<"accounts">>; K =:= <<"sudo">> -> <<"accounts">>;
component(K) when K =:= <<"ssh">>; K =:= <<"ssh_keys">> -> <<"ssh">>;
component(<<"firewall">>) -> <<"firewall">>;
component(<<"network">>) -> <<"network">>;
component(_) -> <<"os-linux">>.

label(<<"accounts">>) -> <<"Accounts">>;
label(<<"sudo">>) -> <<"sudo">>;
label(<<"ssh">>) -> <<"SSH">>;
label(<<"ssh_keys">>) -> <<"SSH keys">>;
label(<<"cron">>) -> <<"Scheduled job">>;
label(<<"systemd">>) -> <<"systemd unit">>;
label(<<"startup">>) -> <<"Login/startup script">>;
label(<<"loader">>) -> <<"Dynamic loader">>;
label(<<"pam">>) -> <<"PAM">>;
label(<<"network">>) -> <<"Name resolution">>;
label(<<"firewall">>) -> <<"Firewall rules">>;
label(<<"antodon">>) -> <<"Antodon's settings">>;
label(K) -> K.

%% -- details --------------------------------------------------------------------------

added_detail(St) ->
    case St of
        #{<<"content">> := C} -> iolist_to_binary([<<"A new file">>, owner(St), <<".\n">>, lines(<<"Its lines">>, split(C))]);
        #{<<"symlink">> := T} -> iolist_to_binary([<<"A new link to ">>, T, <<".">>]);
        #{<<"users">> := U} -> iolist_to_binary([<<"A new file with entries for: ">>, names(maps:keys(U)), <<".">>]);
        _ -> iolist_to_binary([<<"A new file">>, owner(St), <<".">>])
    end.

content_detail(#{<<"users">> := OldU}, #{<<"users">> := NewU}) ->
    Added = [U || U <- maps:keys(NewU), not maps:is_key(U, OldU)],
    Removed = [U || U <- maps:keys(OldU), not maps:is_key(U, NewU)],
    Changed = [U || {U, H} <- maps:to_list(NewU), maps:is_key(U, OldU), maps:get(U, OldU) =/= H],
    iolist_to_binary([part(<<"Entries added for: ">>, Added), part(<<"Entries removed for: ">>, Removed),
                      part(<<"Entries changed (a password, its expiry or a lock) for: ">>, Changed)]);
content_detail(#{<<"content">> := A}, #{<<"content">> := B}) ->
    {Added, Removed} = line_diff(split(A), split(B)),
    iolist_to_binary([lines(<<"Lines added">>, Added), lines(<<"Lines removed">>, Removed)]);
content_detail(Old, #{<<"symlink">> := T}) ->
    iolist_to_binary([<<"The link now points to ">>, T, case Old of #{<<"symlink">> := O} -> [<<" (was ">>, O, <<")">>]; _ -> <<>> end,
                      <<".\n">>]);
content_detail(Old, New) ->
    iolist_to_binary([<<"Its content changed (SHA-256 ">>, short(maps:get(<<"sha256">>, Old, <<>>)), <<" -> ">>,
                      short(maps:get(<<"sha256">>, New, <<>>)), <<"; not shown: ">>,
                      case maps:is_key(<<"sha256">>, New) of true -> <<"a file that may hold secrets, or too long">>;
                                                             false -> <<"not readable">> end, <<").\n">>]).

meta_detail([], _, _) -> <<>>;
meta_detail(Meta, Old, New) ->
    iolist_to_binary([[K, <<": ">>, val(maps:get(K, Old, null)), <<" -> ">>, val(maps:get(K, New, null)), <<"\n">>] || K <- Meta]).

%% Lines added and removed (each line counted: a duplicate line added shows).
-spec line_diff([binary()], [binary()]) -> {[binary()], [binary()]}.
line_diff(Old, New) ->
    {minus(New, Old), minus(Old, New)}.

minus(A, B) ->
    Counts = lists:foldl(fun(L, M) -> maps:update_with(L, fun(N) -> N + 1 end, 1, M) end, #{}, B),
    {Out, _} = lists:foldl(fun(L, {Acc, M}) ->
                               case maps:get(L, M, 0) of
                                   0 -> {[L | Acc], M};
                                   N -> {Acc, M#{L := N - 1}}
                               end
                           end, {[], Counts}, A),
    lists:reverse(Out).

split(C) -> [L || L <- binary:split(C, <<"\n">>, [global]), L =/= <<>>].

lines(_, []) -> <<>>;
lines(Label, Ls) ->
    Shown = lists:sublist(Ls, ?MAX_LINES),
    [Label, <<":\n">>, [[<<"  ">>, clip(L), <<"\n">>] || L <- Shown],
     case length(Ls) > ?MAX_LINES of true -> [<<"  ... and ">>, integer_to_binary(length(Ls) - ?MAX_LINES), <<" more\n">>]; false -> <<>> end].

clip(L) when byte_size(L) > ?MAX_LINE_LEN -> <<(binary:part(L, 0, ?MAX_LINE_LEN))/binary, "...">>;
clip(L) -> L.

part(_, []) -> <<>>;
part(Label, Names) -> [Label, names(Names), <<"\n">>].

names(Ns) -> lists:join(<<", ">>, lists:sort(Ns)).

owner(#{<<"uid">> := U, <<"mode">> := M}) -> [<<" (owner uid ">>, integer_to_binary(U), <<", mode ">>, M, <<")">>];
owner(_) -> <<>>.

short(<<H:12/binary, _/binary>>) -> H;
short(H) -> H.

val(null) -> <<"-">>;
val(V) when is_integer(V) -> integer_to_binary(V);
val(V) when is_binary(V) -> V;
val(V) -> iolist_to_binary(io_lib:format("~0p", [V])).
