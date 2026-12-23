%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% collect_nginx.erl — follows nginx's access logs (the combined format) and
%% hands each request to the sink: web attacks (scanners asking for /.env,
%% /.git/config, wp-login.php ..., bursts of 404s) are found by the detection
%% stage and their source blocked like any other attacker's.
%%
%% Polls every nginx_poll_ms (1 s): what was written since the last poll,
%% at most nginx_max_lines a poll and file (the rest is dropped and counted:
%% a flood must not starve the node). Starts at the end of each file (old
%% requests are history, not attacks to answer now); after a rotation (a new
%% inode, or the file shorter than where it was read) it reads the new file
%% from its start. A missing file is not an error: not every host runs nginx.
%%
%% A record: #{source => nginx, time, host, ident => <<"nginx">>, type =>
%% http_request, outcome (failure for 4xx and 5xx), message (the line),
%% fields => #{src_ip, method, path, status, bytes, user_agent, referer}}.
%%
%% Behind a proxy (Cloudflare ...) the address is the proxy's, not the
%% visitor's: detect_findings never asks to block a proxy (detect app env
%% proxies_file).
%%
%% Settings (collect app env): nginx_logs (["/var/log/nginx/access.log"]),
%% nginx_poll_ms, nginx_max_lines (5000).
-module(collect_nginx).
-behaviour(gen_server).

-export([start_link/0, start_link/1, status/0, parse_line/1, line_record/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-include_lib("kernel/include/file.hrl").

-define(MAX_READ, 4 * 1024 * 1024).
-define(MAX_LINE, 8192).

start_link() -> start_link(#{}).
start_link(Opts) -> gen_server:start_link({local, ?MODULE}, ?MODULE, Opts, []).

-spec status() -> map().
status() -> gen_server:call(?MODULE, status).

init(Opts) ->
    Get = fun(K, D) -> maps:get(K, Opts, application:get_env(collect, K, D)) end,
    S = #{logs => Get(nginx_logs, ["/var/log/nginx/access.log"]), poll_ms => Get(nginx_poll_ms, 1000),
          max_lines => Get(nginx_max_lines, 5000), sink => Get(sink, {collect_ingest, deliver}), host => host(),
          files => #{},
          counts => #{polls => 0, requests => 0, unparsed => 0, delivered => 0, dropped => 0,
                      last_ok => null, last_drop => null}},
    self() ! poll,
    {ok, S}.

handle_call(status, _From, #{counts := C, files := F} = S) ->
    {reply, C#{poll_ms => maps:get(poll_ms, S),
               files => maps:map(fun(_, #{offset := O}) -> #{offset => O};
                                    (_, missing) -> missing
                                 end, F)}, S};
handle_call(_Req, _From, S) ->
    {reply, {error, unknown_request}, S}.

handle_cast(_Msg, S) -> {noreply, S}.

handle_info(poll, #{poll_ms := Ms} = S) ->
    erlang:send_after(Ms, self(), poll),
    {noreply, poll(S)};
handle_info(_Msg, S) ->
    {noreply, S}.

terminate(_Reason, _S) -> ok.
code_change(_Old, S, _Extra) -> {ok, S}.

%% -- one poll -----------------------------------------------------------------------

poll(#{logs := Logs, files := Files0, counts := C0} = S) ->
    {Files, Lines, Dropped} = lists:foldl(fun(Log, {Fs, Ls, D}) ->
                                              {St, New, Dr} = read(Log, maps:get(Log, Fs, undefined), S),
                                              {Fs#{Log => St}, Ls ++ New, D + Dr}
                                          end, {Files0, [], 0}, Logs),
    Now = erlang:system_time(millisecond),
    Parsed = [{L, parse_line(L)} || L <- Lines],
    Records = [record(L, P, S, Now) || {L, {ok, P}} <- Parsed],
    Unparsed = length(Parsed) - length(Records),
    C1 = C0#{polls := maps:get(polls, C0) + 1, requests := maps:get(requests, C0) + length(Records),
             unparsed := maps:get(unparsed, C0) + Unparsed, last_ok := Now},
    C2 = case Dropped of
        0 -> C1;
        _ -> C1#{dropped := maps:get(dropped, C1) + Dropped, last_drop := Now}
    end,
    S#{files := Files, counts := deliver(Records, S, C2)}.

%% New complete lines of one file since the last poll: {State, Lines, Dropped}.
read(Log, Prev, #{max_lines := Max}) ->
    case file:read_file_info(Log, [raw]) of
        {ok, #file_info{inode = Ino, size = Size}} ->
            case Prev of
                %% first sight: from the end (history is not news)
                P when P =:= undefined -> {#{inode => Ino, offset => Size, rest => <<>>}, [], 0};
                %% the file appeared (or came back) after being missing: all of it is new
                missing -> read_from(Log, Ino, 0, <<>>, Size, Max);
                #{inode := Ino, offset := Off, rest := Rest} when Size >= Off -> read_from(Log, Ino, Off, Rest, Size, Max);
                %% rotated: a new file, or the same one truncated
                _ -> read_from(Log, Ino, 0, <<>>, Size, Max)
            end;
        {error, _} -> {missing, [], 0}
    end.

read_from(_Log, Ino, Off, Rest, Size, _Max) when Size =:= Off ->
    {#{inode => Ino, offset => Off, rest => Rest}, [], 0};
read_from(Log, Ino, Off, Rest, Size, Max) ->
    Len = min(Size - Off, ?MAX_READ),
    case file:open(Log, [read, raw, binary]) of
        {ok, Fd} ->
            Data = case file:pread(Fd, Off, Len) of {ok, D} -> D; _ -> <<>> end,
            ok = file:close(Fd),
            {Lines0, Rest1} = split(<<Rest/binary, Data/binary>>),
            Lines = [L || L <- Lines0, L =/= <<>>],
            {Keep, Dropped} = case length(Lines) > Max of
                true -> {lists:sublist(Lines, Max), length(Lines) - Max};
                false -> {Lines, 0}
            end,
            %% a partial last line waits for the next poll (unless absurdly long)
            Rest2 = case byte_size(Rest1) > ?MAX_LINE of true -> <<>>; false -> Rest1 end,
            {#{inode => Ino, offset => Off + byte_size(Data), rest => Rest2}, Keep, Dropped};
        {error, _} -> {missing, [], 0}
    end.

split(B) ->
    case binary:split(B, <<"\n">>, [global]) of
        [Only] -> {[], Only};
        Parts -> {lists:droplast(Parts), lists:last(Parts)}
    end.

%% -- the combined format ----------------------------------------------------------------

%% '203.0.113.5 - - [22/Dec/2026:22:08:28 +0000] "GET /.env HTTP/1.1" 404 162 "-" "curl/8.5"'
-spec parse_line(binary()) -> {ok, map()} | error.
parse_line(L) ->
    Re = "^(\\S+) \\S+ \\S+ \\[([^\\]]+)\\] \"(?:(\\S+) (\\S+)(?: \\S+)?|[^\"]*)\" (\\d{3}) (\\d+|-)"
         "(?: \"([^\"]*)\" \"([^\"]*)\")?",
    case re:run(L, Re, [{capture, all_but_first, binary}]) of
        {match, [Ip, Time, Method, Path, Status, Bytes | More]} ->
            case inet:parse_strict_address(binary_to_list(Ip)) of
                {ok, A} ->
                    {Ref, Ua} = case More of [R, U] -> {R, U}; _ -> {<<>>, <<>>} end,
                    {ok, #{src_ip => list_to_binary(inet:ntoa(A)), time => time(Time),
                           method => Method, path => Path, status => binary_to_integer(Status),
                           bytes => case Bytes of <<"-">> -> 0; _ -> binary_to_integer(Bytes) end,
                           user_agent => Ua, referer => Ref}};
                _ -> error
            end;
        _ -> error
    end.

%% "22/Dec/2026:22:08:28 +0000" → ms; undefined if it does not read
time(T) ->
    Months = #{<<"Jan">> => 1, <<"Feb">> => 2, <<"Mar">> => 3, <<"Apr">> => 4, <<"May">> => 5, <<"Jun">> => 6,
               <<"Jul">> => 7, <<"Aug">> => 8, <<"Sep">> => 9, <<"Oct">> => 10, <<"Nov">> => 11, <<"Dec">> => 12},
    case re:run(T, "^(\\d{2})/(\\w{3})/(\\d{4}):(\\d{2}):(\\d{2}):(\\d{2}) ([+-])(\\d{2})(\\d{2})$",
                [{capture, all_but_first, binary}]) of
        {match, [D, Mon, Y, H, Mi, Se, Sign, Oh, Om]} when is_map_key(Mon, Months) ->
            I = fun binary_to_integer/1,
            Secs = calendar:datetime_to_gregorian_seconds({{I(Y), maps:get(Mon, Months), I(D)}, {I(H), I(Mi), I(Se)}})
                   - 62167219200,
            Off = (I(Oh) * 3600 + I(Om) * 60) * case Sign of <<"+">> -> 1; _ -> -1 end,
            (Secs - Off) * 1000;
        _ -> undefined
    end.

%% One access log line as the record the sink gets (tests, tools).
-spec line_record(binary(), binary()) -> {ok, map()} | error.
line_record(Line, Host) ->
    case parse_line(Line) of
        {ok, P} -> {ok, record(Line, P, #{host => Host}, erlang:system_time(millisecond))};
        error -> error
    end.

record(Line, #{time := T} = P, #{host := Host}, Now) ->
    Status = maps:get(status, P),
    #{source => nginx, time => case T of undefined -> Now; _ -> T end, host => Host, ident => <<"nginx">>,
      type => http_request, outcome => case Status >= 400 of true -> failure; false -> success end,
      message => binary:part(Line, 0, min(byte_size(Line), 2048)),
      fields => maps:without([time], P)}.

deliver([], _S, C) -> C;
deliver(Records, #{sink := {M, F}}, C) ->
    case catch M:F(Records) of
        ok -> C#{delivered := maps:get(delivered, C) + length(Records)};
        Other ->
            logger:warning("[collect_nginx] the sink refused ~b records: ~0p", [length(Records), Other]),
            C#{dropped := maps:get(dropped, C) + length(Records), last_drop := erlang:system_time(millisecond)}
    end.

host() -> list_to_binary(element(2, inet:gethostname())).
