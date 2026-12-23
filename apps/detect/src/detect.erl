%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% detect.erl — the detection stage's entry: stored events come in here
%% (collect_ingest) and go to every detector without holding the caller up.
%% R0: derived signals (detect_signals), Sigma rules with their
%% correlations (detect_rules), known bad indicators (detect_ioc).
-module(detect).

-export([file_hashes/1, events/1]).

-spec events([map()]) -> ok.
events([]) -> ok;
events(Events) ->
    [M:events(Events) || M <- [detect_signals, detect_rules, detect_ioc], whereis(M) =/= undefined],
    ok.

%% Content files and their SHA-256, for the audit log.
-spec file_hashes([file:filename()]) -> [map()].
file_hashes(Files) ->
    [#{file => list_to_binary(filename:basename(F)),
       sha256 => case file:read_file(F) of
                     {ok, B} -> binary:encode_hex(crypto:hash(sha256, B), lowercase);
                     _ -> null
                 end} || F <- Files].
