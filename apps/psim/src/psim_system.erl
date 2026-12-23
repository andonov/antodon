%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% psim_system.erl — the protected system: sites, each with components of
%% several kinds, one eSE entity per component.
%%
%% A profile gives one site's make-up; the scale is the number of sites.
%%   smb         a small company: firewall, 2 web, mail, database, VPN,
%%               3 Linux servers (the first one reachable from the internet,
%%               a bastion), DNS and 20 workstations
%%   enterprise  a larger site: 2 firewalls, 10 web, 2 mail, 4 databases,
%%               2 VPN, 40 Linux servers (2 bastions), 2 DNS, 400 workstations
%%
%% Addresses: site S's components are 10.20.S.x (then 10.21.S.x ...; S from 1
%% to 250); the administrators' network is 10.20.0.0/24. About one component in five has a weak password and one
%% web server in three a vulnerable application, chosen by a hash of the seed
%% and its id (the same system for the same seed).
-module(psim_system).

-export([build/2, build/3, profiles/0, internet_facing/1]).

-type spec() :: map().
-export_type([spec/0]).

profiles() -> [smb, enterprise].

%% #{sites => [SiteId], entities => [Spec], profile, scale}
-spec build(smb | enterprise, pos_integer()) -> map().
build(Profile, Scale) -> build(Profile, Scale, 1).

%% the seed also chooses which components are weak or vulnerable
-spec build(smb | enterprise, pos_integer(), integer()) -> map().
build(Profile, Scale, Seed) when is_integer(Scale), Scale >= 1, Scale =< 250 ->
    Sites = [site_id(S) || S <- lists:seq(1, Scale)],
    Entities = lists:append([site(Profile, S, Seed) || S <- lists:seq(1, Scale)]),
    #{profile => Profile, scale => Scale, sites => Sites, entities => Entities}.

site_id(S) -> <<"site-", (integer_to_binary(S))/binary>>.

makeup(smb) ->
    [{firewall, 1}, {web, 2}, {mail, 1}, {db, 1}, {vpn, 1}, {linux, 3}, {dns, 1}, {ws, 20}];
makeup(enterprise) ->
    [{firewall, 2}, {web, 10}, {mail, 2}, {db, 4}, {vpn, 2}, {linux, 40}, {dns, 2}, {ws, 400}].

bastions(smb) -> 1;
bastions(enterprise) -> 2.

site(Profile, S, Seed) ->
    Kinds = lists:append([[{K, I} || I <- lists:seq(1, N)] || {K, N} <- makeup(Profile)]),
    [spec(Profile, S, K, I, Host, Seed) || {{K, I}, Host} <- lists:zip(Kinds, lists:seq(10, 9 + length(Kinds)))].

spec(Profile, S, Kind, I, Host, Seed) ->
    Site = site_id(S),
    Id = iolist_to_binary([Site, "-", atom_to_binary(Kind), "-", integer_to_binary(I)]),
    Exposure = case Kind of
        linux -> case I =< bastions(Profile) of true -> internet; false -> internal end;
        _ -> case lists:member(Kind, internet_facing(Profile)) of true -> internet; false -> internal end
    end,
    #{id => Id, kind => Kind, site => Site, addr => addr(S, Host), exposure => Exposure,
      weak => erlang:phash2({Seed, Id, weak}, 100) < 20,
      vulnerable => Kind =:= web andalso erlang:phash2({Seed, Id, vulnerable}, 100) < 34,
      %% who is signed in there and must never be locked out
      sessions => sessions(S, Kind, I),
      cluster_mgr => Site, manager_epoch => 1, sim_ns => 0}.

%% Kinds reachable from the internet (besides the bastions)
internet_facing(_) -> [firewall, web, mail, vpn, dns].

%% the administrator (10.20.0.5) on every server; a remote worker on site 1's first VPN
sessions(_S, Kind, _I) when Kind =:= linux; Kind =:= db -> [<<"10.20.0.5">>];
sessions(1, vpn, 1) -> [<<"198.51.100.77">>];
sessions(_, _, _) -> [].

%% 10.20.S.H while H fits, then 10.21.S.H and on (an enterprise site has 462)
addr(S, Host) ->
    iolist_to_binary(["10.", integer_to_binary(55 + Host div 250), ".", integer_to_binary(S), ".",
                      integer_to_binary(Host rem 250 + 2)]).
