%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% detect_proxies_test.erl — a proxy's address is never asked to be blocked:
%% the shipped list (Cloudflare), the file read at each check, IPv6.
-module(detect_proxies_test).
-include_lib("eunit/include/eunit.hrl").

proxies_test() ->
    File = filename:join(element(2, file:get_cwd()), "_build/test/proxies.list"),
    ok = filelib:ensure_dir(File),
    {ok, Shipped} = file:read_file(filename:join(element(2, file:get_cwd()), "packaging/proxies.list")),
    ok = file:write_file(File, Shipped),
    application:set_env(detect, proxies_file, File),
    try
        ?assert(detect_proxies:is_proxy(<<"162.158.60.132">>)),          %% Cloudflare, seen in production
        ?assert(detect_proxies:is_proxy(<<"2606:4700::6810:84e5">>)),
        ?assertNot(detect_proxies:is_proxy(<<"198.18.72.22">>)),         %% a scanner, direct
        ?assertNot(detect_proxies:is_proxy(<<"2001:db8::66">>)),
        ?assertNot(detect_proxies:is_proxy(<<"not an address">>)),
        %% ranges: inside a proxy's, holding one, or apart
        ?assert(detect_proxies:overlaps(<<"162.158.7.0/24">>)),
        ?assert(detect_proxies:overlaps(<<"2606:4700:10::/48">>)),
        ?assertNot(detect_proxies:overlaps(<<"198.19.203.0/24">>)),
        %% an edit takes effect at once; bad lines are skipped, single addresses work
        ok = file:write_file(File, <<"# mine\n203.0.113.7  # the load balancer\nnonsense/99\n10.0.0.0/33\n">>),
        ?assert(detect_proxies:is_proxy(<<"203.0.113.7">>)),
        ?assertNot(detect_proxies:is_proxy(<<"162.158.60.132">>)),
        application:set_env(detect, proxies, [<<"198.51.100.0/24">>]),
        ?assert(detect_proxies:is_proxy(<<"198.51.100.200">>)),
        %% no file: none from it
        application:set_env(detect, proxies_file, File ++ ".none"),
        ?assertNot(detect_proxies:is_proxy(<<"203.0.113.7">>))
    after
        application:unset_env(detect, proxies_file),
        application:unset_env(detect, proxies)
    end.
