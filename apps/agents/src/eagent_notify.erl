%% eagent_notify.erl — owners hear about what waits for them by e-mail.
%%
%% On approval.requested and alert.opened (eagent_events), a mail to the
%% instance's owner (profile owner.contact, when it is an e-mail address);
%% a team's URL proposal (approval kind api_url) to the operator
%% (EAGENT_OPERATOR_EMAIL). At most one mail per instance and event type in
%% 15 minutes. Off unless EAGENT_SMTP_HOST is set:
%%   EAGENT_SMTP_HOST, EAGENT_SMTP_PORT (587), EAGENT_SMTP_USER,
%%   EAGENT_SMTP_PASSWORD, EAGENT_SMTP_FROM, EAGENT_SMTP_TLS
%%   (always | if_available | never; default always),
%%   EAGENT_DASHBOARD_URL (links in the mails)
%% The SMTP host must be on this host's networks (local-only policy); its
%% certificate must be valid for that name (STARTTLS, verified).
-module(eagent_notify).
-behaviour(gen_server).

-export([start_link/0, event/1, enabled/0, message/2, mail/3]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(COOLDOWN_MS, 15 * 60_000).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

-spec enabled() -> boolean().
enabled() -> os:getenv("EAGENT_SMTP_HOST", "") =/= "".

%% An event happened (eagent_events): mail its owner if it needs them.
-spec event(map()) -> ok.
%% commerce requests go to the Averato Messenger only (eagent_averato), never by mail
event(#{type := <<"approval.requested">>, data := #{kind := <<"commerce">>}}) ->
    ok;
event(#{type := T} = Event) when T =:= <<"approval.requested">>; T =:= <<"alert.opened">> ->
    case enabled() andalso eagent_ext:notify_wanted(Event) of
        true -> gen_server:cast(?MODULE, {event, Event});
        false -> ok
    end;
event(_) ->
    ok.

%% Subject and body for an event (pure).
-spec message(map(), map()) -> {binary(), binary()}.
message(#{type := <<"approval.requested">>, instance := I, data := D}, Links) ->
    What = case maps:get(kind, D, null) of
        <<"write">> -> <<"a change on the target">>;
        <<"api_url">> -> <<"a team asks to call a URL">>;
        <<"proposal">> -> <<"a proposal from the agent">>;
        <<"commerce">> -> <<"a purchase, a change to what it sells, or a new seller">>;
        _ -> <<"a learned procedure going live">>
    end,
    {<<"[eagent] ", I/binary, " waits for you: ", What/binary>>,
     iolist_to_binary([<<"eagent instance ">>, I, <<" waits for a decision: ">>, What, <<".\n\n">>,
                       text(maps:get(summary, D, <<>>)), <<"\n\n">>,
                       <<"Decide on the dashboard (Waiting for the owner): ">>, maps:get(dashboard, Links, <<>>),
                       <<"\nRequest ">>, text(maps:get(id, D, <<>>)),
                       expires(maps:get(expires_at, D, null)), <<"\n">>])};
message(#{type := <<"alert.opened">>, instance := I, data := D}, Links) ->
    What = case D of
        #{metric := M, value := V} -> iolist_to_binary([M, <<" = ">>, text(V), unit(D), range(D)]);
        _ -> text(maps:get(detail, D, maps:get(key, D, <<"an alert">>)))
    end,
    {<<"[eagent] alert on ", I/binary, ": ", (clip(What, 120))/binary>>,
     iolist_to_binary([<<"eagent instance ">>, I, <<" opened an alert: ">>, What, <<".\n\n">>,
                       <<"Its analysis follows on the dashboard: ">>, maps:get(dashboard, Links, <<>>), <<"\n">>])}.

%% -- gen_server ------------------------------------------------------------------

init([]) -> {ok, #{last => #{}}}.

handle_cast({event, #{type := T, instance := I} = E}, #{last := Last} = S) ->
    Now = erlang:system_time(millisecond),
    case Now - maps:get({I, T}, Last, 0) >= ?COOLDOWN_MS of
        false -> {noreply, S};
        true ->
            case recipient(E) of
                undefined -> {noreply, S};
                To ->
                    _ = spawn(fun() -> send(To, E) end),
                    {noreply, S#{last := Last#{{I, T} => Now}}}
            end
    end;
handle_cast(_, S) -> {noreply, S}.

handle_call(_, _, S) -> {reply, {error, unknown_request}, S}.
handle_info(_, S) -> {noreply, S}.
terminate(_, _) -> ok.
code_change(_, S, _) -> {ok, S}.

%% -- internal ------------------------------------------------------------------------

recipient(#{type := <<"approval.requested">>, data := #{kind := <<"api_url">>}}) ->
    email(list_to_binary(os:getenv("EAGENT_OPERATOR_EMAIL", "")));
recipient(#{instance := I}) ->
    case catch device_profiles:get_profile(I) of
        {ok, #{<<"owner">> := #{<<"contact">> := C}}} -> email(C);
        _ -> undefined
    end.

email(C) when is_binary(C) ->
    case re:run(C, <<"^[^@\\s<>]+@[^@\\s<>]+\\.[^@\\s<>]+$">>) of
        {match, _} -> C;
        nomatch -> undefined
    end;
email(_) -> undefined.

send(To, Event) ->
    Links = #{dashboard => list_to_binary(os:getenv("EAGENT_DASHBOARD_URL", "/eagents"))},
    {Subject, Body} = message(Event, Links),
    case mail(To, Subject, Body) of
        ok -> logger:info("[notify] mailed ~s about ~s on ~s", [To, maps:get(type, Event), maps:get(instance, Event)]);
        {error, _} -> ok
    end.

%% One plain-text mail (also the weekly learning report); ok or {error, Why}
%% (logged). Nothing is sent unless EAGENT_SMTP_HOST is set.
-spec mail(binary(), binary(), binary()) -> ok | {error, term()}.
mail(To, Subject, Body) ->
    case enabled() of
        false -> {error, mail_not_set_up};
        true -> deliver(To, Subject, Body)
    end.

deliver(To, Subject, Body) ->
    Host = os:getenv("EAGENT_SMTP_HOST"),
    From = list_to_binary(os:getenv("EAGENT_SMTP_FROM", "eagent@localhost")),
    Mail = iolist_to_binary([<<"Subject: ">>, Subject, <<"\r\nFrom: ">>, From, <<"\r\nTo: ">>, To,
                             <<"\r\nContent-Type: text/plain; charset=utf-8\r\nMIME-Version: 1.0\r\n\r\n">>,
                             binary:replace(Body, <<"\n">>, <<"\r\n">>, [global])]),
    Result = case outbound_policy:check_host(Host) of
        ok ->
            Opts = [{relay, Host}, {port, list_to_integer(os:getenv("EAGENT_SMTP_PORT", "587"))},
                    {tls, list_to_atom(os:getenv("EAGENT_SMTP_TLS", "always"))}, {no_mx_lookups, true},
                    %% the server's certificate checked against the system's CAs and
                    %% the host name (gen_smtp passes no CAs of its own, and its
                    %% default depth 0 refuses any chain with an intermediate)
                    {tls_options, [{versions, ['tlsv1.2', 'tlsv1.3']}, {verify, verify_peer}, {depth, 10},
                                   {cacerts, public_key:cacerts_get()}, {server_name_indication, Host},
                                   {customize_hostname_check, [{match_fun, public_key:pkix_verify_hostname_match_fun(https)}]}]},
                    {retries, 1}] ++
                   case os:getenv("EAGENT_SMTP_USER", "") of
                       "" -> [{auth, never}];
                       U -> [{auth, always}, {username, U}, {password, os:getenv("EAGENT_SMTP_PASSWORD", "")}]
                   end,
            catch gen_smtp_client:send_blocking({From, [To], Mail}, Opts);
        Err -> Err
    end,
    Ok = is_binary(Result),
    _ = catch eagent_metrics:inc(eagent_notifications_total, [{ok, Ok}]),
    case Ok of
        true -> ok;
        false -> logger:warning("[notify] mail to ~s failed: ~0p", [To, Result]), {error, Result}
    end.

text(B) when is_binary(B) -> B;
text(null) -> <<>>;
text(N) when is_integer(N) -> integer_to_binary(N);
text(N) when is_float(N) -> float_to_binary(N, [short]);
text(T) -> iolist_to_binary(io_lib:format("~0p", [T])).

unit(#{unit := U}) when is_binary(U) -> <<" ", U/binary>>;
unit(_) -> <<>>.

range(#{min := Lo, max := Hi}) when Lo =/= null, Hi =/= null ->
    iolist_to_binary([<<" (normal ">>, text(Lo), <<" to ">>, text(Hi), <<")">>]);
range(_) -> <<>>.

expires(T) when is_integer(T) ->
    iolist_to_binary([<<", expires ">>, calendar:system_time_to_rfc3339(T div 1000, [{offset, "Z"}])]);
expires(_) -> <<>>.

clip(B, N) ->
    case string:length(B) > N of
        true -> <<(string:slice(B, 0, N))/binary, "…"/utf8>>;
        false -> B
    end.
