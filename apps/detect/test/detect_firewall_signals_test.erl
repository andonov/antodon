%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% detect_firewall_signals_test.erl — the firewall's gauges: ufw switched
%% on or off from its config file, no value at all without ufw.
-module(detect_firewall_signals_test).
-include_lib("eunit/include/eunit.hrl").

ufw_test_() ->
    {setup, fun() ->
                Dir = filename:join(element(2, file:get_cwd()), "_build/test/ufw_" ++ integer_to_list(erlang:unique_integer([positive]))),
                ok = filelib:ensure_path(Dir),
                application:set_env(detect, ufw_conf, filename:join(Dir, "ufw.conf")),
                case whereis(detect_signals) of undefined -> ok; Old -> gen_server:stop(Old) end,
                {ok, P} = detect_signals:start_link(#{timer => false}), unlink(P),
                Dir
            end,
     fun(Dir) -> gen_server:stop(detect_signals), application:unset_env(detect, ufw_conf), file:del_dir_r(Dir) end,
     fun(Dir) -> ?_test(begin
         Conf = filename:join(Dir, "ufw.conf"),
         Tick = fun() -> maps:get({<<"firewall">>, <<"ufw_enabled">>}, detect_signals:tick(60_000), none) end,
         %% no ufw: no value (not 0, which would read as "switched off")
         ?assertEqual(none, Tick()),
         ok = file:write_file(Conf, <<"# /etc/ufw/ufw.conf\n#\n\nENABLED=yes\nLOGLEVEL=low\n">>),
         ?assertEqual(1, Tick()),
         ok = file:write_file(Conf, <<"ENABLED=no\nLOGLEVEL=low\n">>),
         ?assertEqual(0, Tick()),
         ok = file:write_file(Conf, <<"#ENABLED=yes\nENABLED=\"yes\"\n">>),
         ?assertEqual(1, Tick()),
         %% Antodon's blocks: no value without the helper
         ?assertEqual(none, maps:get({<<"firewall">>, <<"antodon_blocks">>}, detect_signals:tick(120_000), none))
     end) end}.
