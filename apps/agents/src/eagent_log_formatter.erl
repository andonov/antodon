%% eagent_log_formatter.erl — logger formatter: one JSON object per line.
%%
%%   {"time": "2026-10-22T18:00:31.897Z", "level": "info", "msg": "...",
%%    "mfa": "eagent_monitor:analyse/3", "instance": "tu-cure-ac101",
%%    "requester": "techupgrade:coa", "run_id": "..."}
%%
%% Fields after msg come from the process's logger metadata when set
%% (eagent_chat sets instance and requester for a request, eagent_pipeline
%% the run_id, agent_instance the agent). Config: #{format => json | text};
%% text is the standard single-line formatter (EAGENT_LOG_FORMAT=text, set
%% in agent:start/2). Never crashes: a formatter that crashes is removed
%% from its handler, and its logs with it.
-module(eagent_log_formatter).

-export([format/2, check_config/1]).

-define(FIELDS, [instance, requester, run_id, agent, client, path]).
-define(MSG_LIMIT, 8192).

-spec format(logger:log_event(), logger:formatter_config()) -> unicode:chardata().
format(Event, #{format := text} = Config) ->
    logger_formatter:format(Event, maps:merge(#{single_line => true}, maps:remove(format, Config)));
format(#{level := Level, meta := Meta} = Event, _Config) ->
    try
        Obj = maps:merge(#{time => time(Meta), level => atom_to_binary(Level), msg => msg(Event)},
                         fields(Meta)),
        [json:encode(Obj), $\n]
    catch
        C:R ->
            [json:encode(#{level => atom_to_binary(Level),
                           msg => <<"log event could not be formatted">>,
                           reason => text(io_lib:format("~0P", [{C, R}, 10]))}), $\n]
    end.

-spec check_config(logger:formatter_config()) -> ok | {error, term()}.
check_config(#{format := F}) when F =/= json, F =/= text -> {error, {invalid_format, F}};
check_config(_) -> ok.

%% -- internal ---------------------------------------------------------------

time(#{time := T}) ->
    list_to_binary(calendar:system_time_to_rfc3339(T div 1000, [{unit, millisecond}, {offset, "Z"}]));
time(_) ->
    list_to_binary(calendar:system_time_to_rfc3339(erlang:system_time(millisecond),
                                                   [{unit, millisecond}, {offset, "Z"}])).

%% The message as the standard formatter writes it (reports with their
%% report_cb, format strings), on one line and bounded.
msg(#{meta := Meta} = Event) ->
    Text = logger_formatter:format(Event#{meta => maps:remove(time, Meta)},
                                   #{single_line => true, template => [msg],
                                     chars_limit => ?MSG_LIMIT, depth => 30}),
    text(Text).

fields(Meta) ->
    Base = case Meta of
        #{mfa := {M, F, A}} -> #{mfa => text(io_lib:format("~s:~s/~b", [M, F, A]))};
        _ -> #{}
    end,
    maps:merge(Base, maps:from_list([{K, value(V)} || K <- ?FIELDS, V <- [maps:get(K, Meta, undefined)],
                                                      V =/= undefined, V =/= null])).

value(V) when is_binary(V); is_number(V); is_boolean(V) -> V;
value(V) when is_atom(V) -> atom_to_binary(V);
value(V) -> text(io_lib:format("~0tP", [V, 10])).

text(Chars) ->
    case unicode:characters_to_binary(Chars) of
        B when is_binary(B) -> B;
        _ -> list_to_binary(io_lib:format("~0p", [Chars]))
    end.
