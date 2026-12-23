%% eagent_followups.erl — questions instances asked themselves for later
%% (the follow_up tool, eagent_owner_tools). Every ?TICK_MS the due ones run
%% through the instance's pipeline (eagent_chat, requester follow_up), and
%% the answer goes on its timeline (follow_up.answered). Kept across
%% restarts (ets_snapshot); at most ?MAX_PER_INSTANCE waiting per instance.
-module(eagent_followups).
-behaviour(gen_server).

-export([start_link/0, add/3, add/4, pending/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-define(TAB, eagent_followups).        %% {Id, #{instance, question, due, asked_at}}
-define(TICK_MS, 30_000).
-define(MAX_PER_INSTANCE, 5).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

-spec add(binary(), binary(), pos_integer()) -> {ok, map()} | {error, binary()}.
add(Inst, Question, Minutes) -> add(Inst, Question, Minutes, #{}).

%% Opts: notify => {averato, KeyId, Conversation}: the answer also goes into
%% that Averato conversation (a proposal approved in a chat, followed through).
-spec add(binary(), binary(), pos_integer(), map()) -> {ok, map()} | {error, binary()}.
add(Inst, Question, Minutes, Opts) -> gen_server:call(?MODULE, {add, Inst, Question, Minutes, Opts}).

-spec pending(binary()) -> [map()].
pending(Inst) -> [F || {_, #{instance := I} = F} <- ets:tab2list(?TAB), I =:= Inst].

init([]) ->
    process_flag(trap_exit, true),
    Dir = ets_snapshot:usable_dir(catch eagent_stats:dir()),
    _ = ets_snapshot:restore(?TAB, Dir, fun() -> ets:new(?TAB, [named_table, set, protected]) end),
    erlang:send_after(?TICK_MS, self(), tick),
    {ok, #{dir => Dir}}.

handle_call({add, Inst, Q, Min}, From, S) ->
    handle_call({add, Inst, Q, Min, #{}}, From, S);
handle_call({add, Inst, Q, Min, Opts}, _From, S) ->
    case length(pending(Inst)) >= ?MAX_PER_INSTANCE of
        true -> {reply, {error, <<"5 follow-ups are waiting already">>}, S};
        false ->
            Id = <<"fu_", (binary:encode_hex(crypto:strong_rand_bytes(5), lowercase))/binary>>,
            Due = erlang:system_time(millisecond) + Min * 60_000,
            F = (maps:with([notify], Opts))#{id => Id, instance => Inst, question => Q, due => Due,
                                             asked_at => erlang:system_time(millisecond)},
            ets:insert(?TAB, {Id, F}),
            save(S),
            eagent_events:emit(<<"follow_up.planned">>, Inst, #{id => Id, question => Q, due => Due}),
            {reply, {ok, #{<<"follow_up">> => Id, <<"due_in_minutes">> => Min, <<"question">> => Q}}, S}
    end;
handle_call(_, _, S) -> {reply, {error, unknown_request}, S}.

handle_cast(_, S) -> {noreply, S}.

handle_info(tick, S) ->
    Now = erlang:system_time(millisecond),
    Due = [F || {_, #{due := D} = F} <- ets:tab2list(?TAB), D =< Now],
    [begin ets:delete(?TAB, Id), spawn(fun() -> answer(F) end) end || #{id := Id} = F <- Due],
    Due =/= [] andalso save(S),
    erlang:send_after(?TICK_MS, self(), tick),
    {noreply, S};
handle_info(_, S) -> {noreply, S}.

terminate(_, S) -> save(S), ok.

answer(#{id := Id, instance := Inst, question := Q} = F) ->
    R = (catch eagent_chat:chat(Inst, <<"[A follow-up you planned earlier: answer it from the values now.]\n\n", Q/binary>>,
                                #{requester => <<"follow_up">>})),
    Reply = case R of
        {ok, #{reply := Rep}} -> Rep;
        Other -> iolist_to_binary(io_lib:format("the follow-up could not be answered: ~0p", [Other]))
    end,
    %% the answer back where the question came from: a domain's channel (eagent_ext
    %% notify_channels: the Averato Messenger's conversation, ...)
    _ = case F of
        #{notify := Notify} when is_tuple(Notify), tuple_size(Notify) >= 1 ->
            case eagent_ext:notify_channel(element(1, Notify)) of
                {M, Fn} -> catch M:Fn(Notify, Reply);
                none -> ok
            end;
        _ -> ok
    end,
    eagent_events:emit(<<"follow_up.answered">>, Inst, #{id => Id, question => Q, answer => Reply}).

save(#{dir := Dir}) -> _ = catch ets_snapshot:save([?TAB], Dir), ok.
