%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% ocsf.erl — OCSF events as Antodon builds them (spec §10.1). Pinned
%% schema: 1.9.0, no profiles. Every event has the base attributes
%% (class_uid, category_uid, activity_id, type_uid, severity_id, time,
%% metadata with product and version) and Antodon's own fields under
%% unmapped.antodon: component (the agent it belongs to), record_type,
%% source and, for journal records, the journal cursor. unmapped keeps
%% the events valid against the schema without a registered extension.
%%
%%   {ok, Event} = ocsf:from_record(CollectorRecord)
-module(ocsf).

-export([version/0, from_record/1, base/4, component/1, class_uid/1, severity/1, status/1]).

-define(VERSION, <<"1.9.0">>).

-spec version() -> binary().
version() -> ?VERSION.

%% A collector record (collect_journald) as an OCSF event.
-spec from_record(map()) -> {ok, map()} | {error, term()}.
from_record(#{source := Src, type := T} = R)
  when Src =:= nginx; T =:= vpn_handshake_failure; T =:= firewall_drop; T =:= mail_auth_failure ->
    try {ok, ocsf_net:map(R)}
    catch C:Why:St ->
        logger:warning("[ocsf] cannot map a ~p record: ~0p:~0p ~0p", [T, C, Why, St]),
        {error, {mapping_failed, Why}}
    end;
from_record(#{source := journald} = R) ->
    try {ok, ocsf_auth:map(R)}
    catch C:Why:St ->
        logger:warning("[ocsf] cannot map a ~p record: ~0p:~0p ~0p", [maps:get(type, R, unknown), C, Why, St]),
        {error, {mapping_failed, Why}}
    end;
from_record(#{source := Src} = R) when Src =:= proc; Src =:= sockets; Src =:= packages ->
    try {ok, ocsf_host:map(R)}
    catch C:Why:St ->
        logger:warning("[ocsf] cannot map a ~p record: ~0p:~0p ~0p", [maps:get(type, R, unknown), C, Why, St]),
        {error, {mapping_failed, Why}}
    end;
from_record(R) ->
    {error, {unknown_source, maps:get(source, R, undefined)}}.

%% The base of every event: class, activity, time (ms) and the record's
%% Antodon fields.
-spec base(atom(), non_neg_integer(), integer(), map()) -> map().
base(Class, Activity, Time, Antodon) ->
    Uid = class_uid(Class),
    #{<<"class_uid">> => Uid, <<"category_uid">> => Uid div 1000, <<"activity_id">> => Activity,
      <<"type_uid">> => Uid * 100 + Activity, <<"severity_id">> => 1, <<"time">> => Time,
      <<"metadata">> => #{<<"version">> => ?VERSION,
                          <<"product">> => #{<<"name">> => <<"Antodon">>, <<"vendor_name">> => <<"Antodon project">>,
                                             <<"version">> => app_version()}},
      <<"unmapped">> => #{<<"antodon">> => Antodon}}.

-spec class_uid(atom()) -> non_neg_integer().
class_uid(base_event) -> 0;
class_uid(file_activity) -> 1001;
class_uid(process_activity) -> 1007;
class_uid(detection_finding) -> 2004;
class_uid(account_change) -> 3001;
class_uid(authentication) -> 3002;
class_uid(group_management) -> 3006;
class_uid(network_activity) -> 4001;
class_uid(dns_activity) -> 4003;
class_uid(application_lifecycle) -> 6002.

%% The component an event belongs to (unmapped.antodon.component), or null.
-spec component(map()) -> binary() | null.
component(#{<<"unmapped">> := #{<<"antodon">> := #{<<"component">> := C}}}) -> C;
component(_) -> null.

-spec severity(informational | low | medium | high | critical) -> 1..5.
severity(informational) -> 1;
severity(low) -> 2;
severity(medium) -> 3;
severity(high) -> 4;
severity(critical) -> 5.

-spec status(success | failure | null) -> 0 | 1 | 2.
status(success) -> 1;
status(failure) -> 2;
status(_) -> 0.

app_version() ->
    case application:get_key(ocsf, vsn) of
        {ok, V} -> list_to_binary(V);
        _ -> <<"0">>
    end.
