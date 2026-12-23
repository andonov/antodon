%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% ocsf_auth.erl — journal records (collect_journald, parsed by
%% collect_auth) as OCSF 1.9.0 events.
%%
%%   record type                      class (activity)
%%   ssh_auth_success/failure,        Authentication (Logon), status success /
%%   ssh_invalid_user, too_many,        failure, src_endpoint, user, service sshd,
%%   pam_auth_failure                   is_remote, logon_type Remote Interactive
%%   ssh_session_open / close         Authentication (Other "Session Opened" / Logoff)
%%   ssh_disconnect, ssh_conn_closed  Network Activity (Close)
%%   ssh_negotiation_failed, no_ident,
%%   ssh_timeout                      Network Activity (Fail)
%%   ssh_penalty                      Network Activity (Refuse)
%%   ssh_server_start / stop          Application Lifecycle (Start / Stop)
%%   sudo_command, sudo_denied        Process Activity (Launch), actor = who
%%                                    ran sudo, process.user = as whom
%%   sudo/su auth failure, su,        Authentication (Account Switch)
%%   sudo/su session open
%%   sudo/su session close            Authentication (Logoff)
%%   login_session_new / logout       Authentication (Logon / Logoff)
%%   user_added, deleted, locked,     Account Change (Create, Delete, Lock,
%%   unlocked, password_changed        Unlock, Password Change; Other)
%%   group_added, deleted,            Group Management (Create, Delete,
%%   user added/removed, members set   Add User, Remove User, Update)
%%   unknown, sudo_continued          Base Event (Other), message only
%%
%% The local host is dst_endpoint (who was logged into) for Authentication
%% and Network Activity, and device for Process Activity.
-module(ocsf_auth).

-export([map/1, component/1]).

-define(LOGON, 1).
-define(LOGOFF, 2).
-define(ACCOUNT_SWITCH, 7).
-define(OTHER, 99).
-define(REMOTE_INTERACTIVE, 10).

-spec map(map()) -> map().
map(#{type := Type, fields := F} = R) ->
    E = event(Type, F, R),
    with_common(E, R).

%% The component agent a journal identifier belongs to (ocsf app env
%% components overrides: #{Ident => Component}).
-spec component(binary()) -> binary().
component(Ident) ->
    Overrides = application:get_env(ocsf, components, #{}),
    case maps:find(Ident, Overrides) of
        {ok, C} -> C;
        error when Ident =:= <<"sshd">>; Ident =:= <<"sshd-session">> -> <<"ssh">>;
        error -> <<"accounts">>
    end.

%% -- Per type -----------------------------------------------------------------

event(T, F, R) when T =:= ssh_auth_success; T =:= ssh_auth_failure; T =:= ssh_invalid_user;
                    T =:= ssh_too_many_failures; T =:= ssh_pam_auth_failure ->
    E0 = auth(?LOGON, R),
    E1 = E0#{<<"user">> => user(maps:get(user, F, undefined)),
             <<"is_remote">> => true, <<"logon_type_id">> => ?REMOTE_INTERACTIVE,
             <<"service">> => #{<<"name">> => <<"sshd">>}},
    E2 = put_opt(<<"src_endpoint">>, endpoint(F), E1),
    E3 = put_opt(<<"auth_protocol">>, maps:get(method, F, undefined), E2),
    E4 = case maps:find(attempts, F) of {ok, N} -> E3#{<<"count">> => N}; error -> E3 end,
    E4#{<<"status_detail">> => detail(T, F)};
event(ssh_session_open, F, R) ->
    (auth(?OTHER, R))#{<<"activity_name">> => <<"Session Opened">>, <<"user">> => user(maps:get(user, F, undefined)),
                       <<"is_remote">> => true, <<"service">> => #{<<"name">> => <<"sshd">>}};
event(ssh_session_close, F, R) ->
    (auth(?LOGOFF, R))#{<<"user">> => user(maps:get(user, F, undefined)), <<"is_remote">> => true,
                        <<"service">> => #{<<"name">> => <<"sshd">>}};
event(T, F, R) when T =:= ssh_disconnect; T =:= ssh_conn_closed ->
    net(2, F, R);
event(T, F, R) when T =:= ssh_negotiation_failed; T =:= ssh_no_ident; T =:= ssh_timeout ->
    net(4, F, R);
event(ssh_penalty, F, R) ->
    net(5, F, R);
event(T, _F, R) when T =:= ssh_server_start; T =:= ssh_server_stop ->
    Act = case T of ssh_server_start -> 3; ssh_server_stop -> 4 end,
    (base(application_lifecycle, Act, R))#{<<"app">> => #{<<"name">> => <<"OpenSSH server">>,
                                                           <<"vendor_name">> => <<"OpenBSD">>}};
event(T, F, R) when T =:= sudo_command; T =:= sudo_denied ->
    Process0 = #{<<"cmd_line">> => maps:get(command, F, <<>>)},
    Process1 = put_opt(<<"user">>, opt_user(maps:get(target_user, F, undefined)), Process0),
    Process = put_opt(<<"working_directory">>, maps:get(cwd, F, undefined), Process1),
    E = (base(process_activity, 1, R))#{
            <<"actor">> => #{<<"user">> => user(maps:get(user, F, undefined)),
                             <<"process">> => #{<<"name">> => <<"sudo">>, <<"pid">> => pid(R)}},
            <<"process">> => Process,
            <<"device">> => device(R)},
    case T of
        sudo_denied -> E#{<<"status_detail">> => maps:get(reason, F, <<"denied">>)};
        _ -> E
    end;
event(T, F, R) when T =:= sudo_auth_failure; T =:= su_failure; T =:= su_auth_failure;
                    T =:= su_success; T =:= sudo_session_open; T =:= su_session_open ->
    Target = maps:get(target_user, F, maps:get(user, F, undefined)),
    E0 = (auth(?ACCOUNT_SWITCH, R))#{<<"user">> => user(Target), <<"is_remote">> => false,
                                     <<"service">> => #{<<"name">> => service_of(T)}},
    E1 = case maps:find(user, F) of
        {ok, Who} when Who =/= Target -> E0#{<<"actor">> => #{<<"user">> => user(Who)}};
        _ -> E0
    end,
    E2 = case maps:find(attempts, F) of {ok, N} -> E1#{<<"count">> => N}; error -> E1 end,
    put_opt(<<"status_detail">>, maps:get(reason, F, undefined), E2);
event(T, F, R) when T =:= sudo_session_close; T =:= su_session_close ->
    (auth(?LOGOFF, R))#{<<"user">> => user(maps:get(target_user, F, undefined)), <<"is_remote">> => false,
                        <<"service">> => #{<<"name">> => service_of(T)}};
event(login_session_new, F, R) ->
    session((auth(?LOGON, R))#{<<"user">> => user(maps:get(user, F, undefined))}, F);
event(login_session_logout, F, R) ->
    session((auth(?LOGOFF, R))#{<<"user">> => user(undefined)}, F);
event(login_session_removed, F, R) ->
    session((auth(?OTHER, R))#{<<"activity_name">> => <<"Session Removed">>, <<"user">> => user(undefined)}, F);
event(T, F, R) when T =:= user_added; T =:= user_deleted; T =:= user_locked; T =:= user_unlocked;
                    T =:= password_changed; T =:= password_expiry_changed; T =:= user_changed ->
    Act = case T of
        user_added -> 1; password_changed -> 3; user_deleted -> 6; user_locked -> 9; user_unlocked -> 12;
        _ -> ?OTHER
    end,
    E = (base(account_change, Act, R))#{<<"user">> => user(maps:get(user, F, undefined), maps:get(uid, F, undefined))},
    case Act of
        ?OTHER -> E#{<<"activity_name">> => activity_name(T, F)};
        _ -> E
    end;
event(T, F, R) when T =:= group_added; T =:= group_deleted; T =:= user_added_to_group;
                    T =:= user_removed_from_group; T =:= group_members_set ->
    Act = case T of group_added -> 6; group_deleted -> 5; user_added_to_group -> 3;
                    user_removed_from_group -> 4; group_members_set -> 9 end,
    Group0 = #{<<"name">> => maps:get(group, F, <<"unknown">>)},
    Group = case maps:find(gid, F) of {ok, G} -> Group0#{<<"uid">> => integer_to_binary(G)}; error -> Group0 end,
    E0 = (base(group_management, Act, R))#{<<"group">> => Group},
    E1 = case T of
        user_added_to_group -> E0#{<<"user">> => user(maps:get(user, F, undefined))};
        user_removed_from_group -> E0#{<<"user">> => user(maps:get(user, F, undefined))};
        _ -> E0
    end,
    E2 = case maps:find(target_user, F) of
        {ok, By} -> E1#{<<"actor">> => #{<<"user">> => user(By)}};
        error -> E1
    end,
    case T of
        group_members_set -> E2#{<<"activity_name">> => <<"Members Set">>,
                                 <<"status_detail">> => maps:get(reason, F, <<>>)};
        _ -> E2
    end;
event(_T, _F, R) ->
    %% unknown messages and sudo's continued command lines
    base(base_event, ?OTHER, R).

%% -- Builders -----------------------------------------------------------------

base(Class, Act, #{time := T, type := Type, ident := Ident} = R) ->
    Antodon0 = #{<<"component">> => component(Ident), <<"record_type">> => atom_to_binary(Type),
                 <<"source">> => <<"journald">>, <<"ident">> => Ident},
    Antodon = case maps:get(cursor, R, null) of
        null -> Antodon0;
        C -> Antodon0#{<<"cursor">> => C}
    end,
    ocsf:base(Class, Act, T, Antodon).

auth(Act, R) ->
    (base(authentication, Act, R))#{<<"dst_endpoint">> => local(R)}.

net(Act, F, R) ->
    E0 = (base(network_activity, Act, R))#{<<"dst_endpoint">> => local(R),
                                          <<"app_name">> => <<"sshd">>},
    E1 = put_opt(<<"src_endpoint">>, endpoint(F), E0),
    E2 = put_opt(<<"status_detail">>, maps:get(reason, F, undefined), E1),
    case maps:find(user, F) of
        {ok, U} -> E2#{<<"unmapped">> => maps:put(<<"user">>, U, maps:get(<<"unmapped">>, E2))};
        error -> E2
    end.

session(E, F) ->
    case maps:find(session, F) of
        {ok, S} -> E#{<<"session">> => #{<<"uid">> => S}};
        error -> E
    end.

%% Common to every event: the message as written, status, severity, the
%% event's uid (from the journal cursor) and its log source.
with_common(E0, #{message := Msg, outcome := Outcome} = R) ->
    E1 = E0#{<<"message">> => Msg},
    E2 = case Outcome of
        null -> E1;
        _ -> E1#{<<"status_id">> => ocsf:status(Outcome)}
    end,
    E3 = case Outcome of
        failure -> E2#{<<"severity_id">> => ocsf:severity(low)};
        _ -> E2
    end,
    Meta0 = maps:get(<<"metadata">>, E3),
    Meta1 = Meta0#{<<"log_name">> => <<"journal">>, <<"log_provider">> => maps:get(ident, R)},
    Meta = case maps:get(cursor, R, null) of
        null -> Meta1;
        C -> Meta1#{<<"uid">> => binary:encode_hex(crypto:hash(sha256, C), lowercase)}
    end,
    E3#{<<"metadata">> => Meta}.

user(Name) -> user(Name, undefined).

user(Name, Uid) ->
    U = #{<<"name">> => case Name of undefined -> <<"unknown">>; N -> N end},
    case Uid of
        undefined -> U;
        I -> U#{<<"uid">> => integer_to_binary(I), <<"uid_numeric">> => I}
    end.

opt_user(undefined) -> undefined;
opt_user(Name) -> user(Name).

endpoint(F) ->
    case maps:find(src_ip, F) of
        {ok, Ip} ->
            E = #{<<"ip">> => Ip},
            case maps:find(src_port, F) of
                {ok, P} when is_integer(P) -> E#{<<"port">> => P};
                _ -> E
            end;
        error -> undefined
    end.

local(#{host := H}) when is_binary(H), H =/= <<>> -> #{<<"hostname">> => H};
local(_) -> #{<<"hostname">> => <<"localhost">>}.

device(#{host := H}) when is_binary(H), H =/= <<>> -> #{<<"hostname">> => H, <<"type_id">> => 1};
device(_) -> #{<<"hostname">> => <<"localhost">>, <<"type_id">> => 1}.

pid(#{pid := P}) when is_integer(P) -> P;
pid(_) -> 0.

service_of(T) when T =:= su_failure; T =:= su_auth_failure; T =:= su_success; T =:= su_session_open;
                   T =:= su_session_close -> <<"su">>;
service_of(_) -> <<"sudo">>.

detail(ssh_auth_success, _) -> <<"accepted">>;
detail(ssh_invalid_user, _) -> <<"invalid user">>;
detail(ssh_too_many_failures, _) -> <<"too many authentication failures">>;
detail(ssh_pam_auth_failure, _) -> <<"PAM authentication failure">>;
detail(ssh_auth_failure, #{invalid_user := true}) -> <<"invalid user">>;
detail(ssh_auth_failure, _) -> <<"failed">>.

activity_name(password_expiry_changed, _) -> <<"Password Expiry Changed">>;
activity_name(user_changed, F) -> <<"User Changed: ", (maps:get(reason, F, <<>>))/binary>>;
activity_name(T, _) -> atom_to_binary(T).

put_opt(_K, undefined, M) -> M;
put_opt(K, V, M) -> M#{K => V}.
