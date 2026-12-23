%% eagent_averato.erl — an instance as a chat in the Averato Messenger
%% (averato.com): its owner writes to it from their phone, and hears its
%% answers and its notifications there.
%%
%% The messenger runs in the phone's browser and calls eagent directly
%% (averato_handler: /averato-agent/v1/agents/:instance). This module keeps:
%%   keys           one per person and instance, made by the instance's owner
%%                  (create_key/3: the key is shown once; only its SHA-256 is
%%                  kept), revocable; a key reaches its instance only
%%   conversations  per key and messenger conversation: the message ids seen
%%                  (a retried message is processed once) and the replies,
%%                  numbered, which the phone fetches after a cursor; kept 30
%%                  days
%%   pairings       an agent on its owner's own computer (the messenger's
%%                  protocol version 2, AGENT_PEER_PROTOCOL.md): the pairing
%%                  code the phone shows is a secret K (pair/4). The key for
%%                  the instance is derived from K (key_for/1), so the
%%                  companion that carries the WebRTC data channel
%%                  (tools/peer) calls the version 1 API on its behalf; K is
%%                  kept for that companion (pairings/0), never shown again
%%   groups, calls  (version 2.1) a group's members, and what the agent heard:
%%                  the members' messages not addressed to it and, while it
%%                  listens to a call, the transcript (the companion turns the
%%                  audio into text and doesn't keep it). Some quiet seconds
%%                  after what it heard, at most once in ?MIN_GAP_MS, the
%%                  agent weighs it against its readings, statistics,
%%                  documents and past incidents, and speaks only when it has
%%                  something useful: an analysis, or a proposal
%%                  (eagent_approvals, kind proposal) that the owner decides
%%                  in the messenger (decide/5), followed through by a
%%                  follow-up into the conversation
%%   notifications  the instance's alert.opened and approval.requested events
%%                  (eagent_events) that the product's notify filters let
%%                  through (eagent_ext:notify_wanted/1), as a reply in each
%%                  of the key's notification conversations, for keys that
%%                  want them: those the owner turned on (/notify, in their
%%                  own chat with the agent: notify_command/3), else the
%%                  latest one-to-one conversation (else the latest). A group
%%                  the owner invited the agent into is one only when the
%%                  owner said so there, in their own chat: in a group,
%%                  anyone may write, and a member's name is only a name.
%%                  One per conversation and alert (or event type) in 5
%%                  minutes, at most 20 per conversation an hour (then one
%%                  line saying more wait on the dashboard)
%%
%% Kept like eagent's other tables (ets_snapshot).
-module(eagent_averato).
-behaviour(gen_server).

-export([followup_answer/2, start_link/0, create_key/3, create_key/4, revoke_key/2, keys/1, check_key/2, set_notify_for/3,
         pair/4, pair/5, pairings/0, parse_code/1, key_for/1,
         set_members/5, listening/4, heard/4, context/2, add_proposal/3, decide/5, decide/6, analysis_prompt/3,
         seen/3, add_reply/3, add_frame/3, replies/4, last_seq/2, event/1, answers/1,
         notify_command/3, parse_notify/1, notify_targets/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-define(KEYS, eagent_averato_keys).        %% {Hash, #{id, instance, person, notify, notify_for, created_at}}
-define(CONVS, eagent_averato_convs).      %% {{KeyId, Conv}, #{seen, replies, seq, at}}
-define(KEEP_MS, 30 * 86_400_000).
-define(MAX_SEEN, 500).
-define(MAX_REPLIES, 1000).
-define(MAX_TEXT, 32_000).
-define(COOLDOWN_MS, 5 * 60_000).
-define(MAX_NOTICES_HOUR, 20).        %% per conversation
-define(SAVE_MS, 30_000).
-define(SWEEP_MS, 3_600_000).
-define(QUIET_MS, 12_000).            %% after what it heard, this long quiet before it weighs in
-define(MIN_GAP_MS, 40_000).          %% at most one analysis this often per conversation
-define(MAX_HEARD, 300).
-define(FOLLOW_UP_MIN, 3).            %% an approved proposal: the readings checked again after

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% -- keys ---------------------------------------------------------------------------

%% A new key for Instance: {ok, Key, Info}. Key is shown to the owner once.
-spec create_key(binary(), binary(), boolean()) -> {ok, binary(), map()}.
create_key(Instance, Person, Notify) -> create_key(Instance, Person, Notify, #{}).

%% Opts: notify_for => [Instance] | [<<"*">>]: other instances whose
%% notifications this key's conversations get too (a product with one
%% instance per component gives its owner one chat; "*": every instance of
%% this node, those made later too). Set only by whoever makes the key (the
%% operator's API), never from a chat; set_notify_for/3 changes it.
-spec create_key(binary(), binary(), boolean(), map()) -> {ok, binary(), map()}.
create_key(Instance, Person, Notify, Opts) ->
    gen_server:call(?MODULE, {create_key, Instance, Person, Notify, Opts}).

%% A key's or pairing's notify_for, changed (the operator's API).
-spec set_notify_for(binary(), binary(), [binary()]) -> {ok, map()} | {error, not_found}.
set_notify_for(Instance, KeyId, For) -> gen_server:call(?MODULE, {notify_for, Instance, KeyId, For}).

-spec revoke_key(binary(), binary()) -> ok | {error, not_found}.
revoke_key(Instance, KeyId) -> gen_server:call(?MODULE, {revoke, Instance, KeyId}).

%% Instance's keys, without the keys themselves (nor a pairing's secret).
-spec keys(binary()) -> [map()].
keys(Instance) ->
    [maps:without([hash, secret], K) || {_, #{instance := I} = K} <- tab(?KEYS), I =:= Instance].

%% Pair Instance with a phone, from the pairing code it shows
%% ("AV2-XXXX-..."): {ok, Info} (the same pairing again: its existing one) |
%% {error, bad_code}.
-spec pair(binary(), binary(), binary(), boolean()) -> {ok, map()} | {error, bad_code}.
pair(Instance, Code, Person, Notify) -> pair(Instance, Code, Person, Notify, #{}).

%% Opts as create_key/4's.
-spec pair(binary(), binary(), binary(), boolean(), map()) -> {ok, map()} | {error, bad_code}.
pair(Instance, Code, Person, Notify, Opts) ->
    case parse_code(Code) of
        {ok, K} -> gen_server:call(?MODULE, {pair, Instance, K, Person, Notify, Opts});
        error -> {error, bad_code}
    end.

%% Every pairing, with its secret, for the companion: [#{id, instance, secret}]
%% (secret: K, base64url).
-spec pairings() -> [map()].
pairings() ->
    [#{id => Id, instance => I, secret => base64:encode(S, #{mode => urlsafe, padding => false})}
     || {_, #{id := Id, instance := I, secret := S}} <- tab(?KEYS)].

%% The pairing code's secret: "AV2-" and 16 bytes in base32 (26 characters, in
%% groups of 4 with "-"); spaces and dashes are ignored, case too.
-spec parse_code(binary()) -> {ok, binary()} | error.
parse_code(Code) when is_binary(Code) ->
    Up = string:uppercase(re:replace(Code, <<"^\\s*AV2[-\\s]*">>, <<>>, [caseless, {return, binary}])),
    B32 = << <<C>> || <<C>> <= Up, C =/= $-, C =/= $\s >>,
    case byte_size(B32) of
        26 ->
            try
                Bits = << <<(b32(C)):5>> || <<C>> <= B32 >>,
                <<K:16/binary, _/bitstring>> = Bits,
                {ok, K}
            catch _:_ -> error
            end;
        _ -> error
    end;
parse_code(_) -> error.

b32(C) when C >= $A, C =< $Z -> C - $A;
b32(C) when C >= $2, C =< $7 -> C - $2 + 26.

%% The instance's key for a pairing: derived from K, so the companion (which
%% knows K) can use it, and only its hash is kept here.
-spec key_for(binary()) -> binary().
key_for(K) ->
    <<"ak_", (binary:encode_hex(crypto:mac(hmac, sha256, K, <<"eagent-averato-key">>), lowercase))/binary>>.

%% The key's record if Key is one of Instance's: {ok, Info} | error.
-spec check_key(binary(), binary()) -> {ok, map()} | error.
check_key(Instance, Key) when is_binary(Key), byte_size(Key) >= 16 ->
    case catch ets:lookup(?KEYS, hash(Key)) of
        [{_, #{instance := Instance} = K}] -> {ok, K};
        _ -> error
    end;
check_key(_, _) -> error.

%% -- conversations -----------------------------------------------------------------

%% Note MsgId in the conversation: new (first time) | seen (a retry).
-spec seen(binary(), binary(), binary()) -> new | seen.
seen(KeyId, Conv, MsgId) -> gen_server:call(?MODULE, {seen, KeyId, Conv, MsgId}).

%% Add a reply to the conversation: its reply map.
-spec add_reply(binary(), binary(), binary()) -> map().
add_reply(KeyId, Conv, Text) -> gen_server:call(?MODULE, {reply, KeyId, Conv, Text}).

%% A follow-up's answer into the conversation it was asked in (eAgent's notify channel
%% averato: eagent_ext_averato).
followup_answer({averato, KeyId, Conv}, Answer) -> add_reply(KeyId, Conv, Answer).

%% A frame for the phone, sent by the companion as it is (protocol 2.3 §9.2:
%% market.purchase, market.step, ...), queued as a reply of kind frame.
-spec add_frame(binary(), binary(), map()) -> map().
add_frame(KeyId, Conv, Frame) when is_map(Frame) ->
    gen_server:call(?MODULE, {reply, KeyId, Conv, maps:get(<<"type">>, Frame, <<"frame">>), #{kind => frame, frame => Frame}}).

%% The replies after Cursor (a sequence number, or undefined: from the
%% start), oldest first, at most Limit: {Replies, NewCursor}.
-spec replies(binary(), binary(), integer() | undefined, pos_integer()) -> {[map()], integer()}.
replies(KeyId, Conv, Cursor, Limit) ->
    case catch ets:lookup(?CONVS, {KeyId, Conv}) of
        [{_, #{replies := Rs}}] ->
            After = [R || #{seq := S} = R <- lists:reverse(Rs), Cursor =:= undefined orelse S > Cursor],
            Page = lists:sublist(After, Limit),
            {[maps:with([id, text, at, kind, proposal, item, frame], R) || R <- Page],
             case Page of [] -> case Cursor of undefined -> 0; C -> C end; _ -> maps:get(seq, lists:last(Page)) end};
        _ -> {[], case Cursor of undefined -> 0; C -> C end}
    end.

%% The conversation's last reply number (0: none yet).
-spec last_seq(binary(), binary()) -> non_neg_integer().
last_seq(KeyId, Conv) ->
    case catch ets:lookup(?CONVS, {KeyId, Conv}) of
        [{_, #{seq := S}}] -> S;
        _ -> 0
    end.

%% -- groups and calls (version 2.1) --------------------------------------------------

%% A group's members, as the owner's phone sends them; Owner is the owner's
%% pseudonym in it.
-spec set_members(binary(), binary(), map(), [map()], binary()) -> ok.
set_members(KeyId, Conv, Group, Members, Owner) ->
    gen_server:call(?MODULE, {members, KeyId, Conv, Group, Members, Owner}).

%% The agent starts or stops listening to a call in the conversation.
-spec listening(binary(), binary(), boolean(), binary()) -> ok.
listening(KeyId, Conv, On, By) -> gen_server:call(?MODULE, {listening, KeyId, Conv, On, By}).

%% Something the agent heard and wasn't asked about: a member's message, or a
%% sentence of the call (From: the speaker's name). It weighs in later, if useful.
-spec heard(binary(), binary(), binary(), binary()) -> ok.
heard(KeyId, Conv, From, Text) -> gen_server:cast(?MODULE, {heard, KeyId, Conv, From, Text}).

%% What the agent knows of the conversation: #{group, members, owner, listening, heard}.
-spec context(binary(), binary()) -> map().
context(KeyId, Conv) ->
    C = case catch ets:lookup(?CONVS, {KeyId, Conv}) of [{_, X}] -> X; _ -> #{} end,
    #{group => maps:get(group, C, null), members => maps:get(members, C, []), owner => maps:get(owner, C, null),
      listening => maps:get(listening, C, false), heard => lists:reverse(maps:get(heard, C, []))}.

%% A proposal into the conversation: an approval in eagent (kind proposal), and
%% a reply that the companion shows as a proposal card.
-spec add_proposal(binary(), binary(), binary()) -> {ok, map()} | {error, term()}.
add_proposal(KeyId, Conv, Text) ->
    case key_info(KeyId) of
        {ok, #{instance := I}} ->
            Clip = clip(Text, 4000),
            Action = #{<<"averato">> => #{<<"key">> => KeyId, <<"conversation">> => Conv},
                       <<"text">> => binary:encode_hex(crypto:hash(sha256, Clip))},
            case eagent_approvals:request(#{instance => I, kind => proposal, summary => Clip, action => Action}) of
                {ok, #{id := ApprId}} ->
                    Extra = case sign_proposal(ApprId, I, Clip) of
                                {ok, Item} -> #{kind => proposal, proposal => ApprId, item => Item};
                                none -> #{kind => proposal, proposal => ApprId}
                            end,
                    R = gen_server:call(?MODULE, {reply, KeyId, Conv, Clip, Extra}),
                    {ok, R};
                E -> E
            end;
        error -> {error, no_such_key}
    end.

%% With hybrid signatures on (the averato_pq backend), the proposal is also
%% signed by the instance's key over its hash (eagent_proposals), so a signed
%% decision can bind exactly this proposal (protocol 2.2 §8.3: the item goes
%% to the phone with the card). Best effort: the conversation never waits on
%% it, and without the backend nothing changes. -> {ok, Item} | none
sign_proposal(ApprId, Instance, Text) ->
    case application:get_env(agents, pq_backend, eagent_pq_none) of
        eagent_pq_averato ->
            Body = #{<<"action">> => Text, <<"target">> => Instance, <<"parameters">> => #{},
                     <<"rationale">> => <<>>, <<"impact">> => <<>>},
            Exp = list_to_binary(calendar:system_time_to_rfc3339(erlang:system_time(second) + 86400, [{offset, "Z"}])),
            case catch eagent_proposals:sign(ApprId, Instance, Body, Exp) of
                {ok, Item} -> {ok, Item};
                Other -> logger:warning("[averato] proposal ~s not signed: ~0p", [ApprId, Other]), none
            end;
        _ -> none
    end.

%% The owner's decision from the messenger on a proposal of this key and
%% conversation: recorded in eagent, confirmed in the conversation, and, when
%% approved, followed through: the readings checked again after a while.
%%
%% Protocol 2.2 §8.3: when the proposal was signed and the agent is a member
%% of the agent network, only a decision item signed by the grant's operator
%% or one of its approvers counts (eagent_proposals:decide_signed/3); an
%% unsigned decision is refused. Otherwise (2.1) the owner's word, as before.
-spec decide(binary(), binary(), binary(), approve | reject, binary()) -> {ok, map()} | {error, term()}.
decide(KeyId, Conv, ApprId, Action, By) ->
    decide(KeyId, Conv, ApprId, Action, By, none).

-spec decide(binary(), binary(), binary(), approve | reject, binary(), map() | none) -> {ok, map()} | {error, term()}.
decide(KeyId, Conv, ApprId, Action, By, Item) ->
    case catch eagent_approvals:get(ApprId) of
        {ok, #{kind := <<"proposal">>, instance := I, summary := Text,
               action := #{<<"averato">> := #{<<"key">> := KeyId, <<"conversation">> := Conv}}} = Appr} ->
            Members = fun() -> case catch eagent_membership:approvers(I) of {ok, _} = A -> A; _ -> none end end,
            Decided = case maps:is_key(signed_proposal, Appr) andalso Members() of
                {ok, Approvers} when is_map(Item) ->
                    %% the frame's action must be the one signed
                    ActionB = atom_to_binary(Action),
                    case catch eagent_proposals:check_item(Item, <<"fvllmp-decision">>) of
                        {ok, _, [_, _, _, _, ActionB, _]} ->
                            eagent_proposals:decide_signed(ApprId, Item, Approvers);
                        _ -> {error, decision_mismatch}
                    end;
                {ok, _} -> {error, unsigned_decision};
                _ -> eagent_approvals:decide(ApprId, Action, By, <<"from the Averato Messenger">>)
            end,
            case Decided of
                {ok, _} ->
                    Confirm = case Action of
                        approve ->
                            _ = eagent_followups:add(I, <<"You proposed, and ", By/binary, " approved: ", Text/binary,
                                                         "\n\nDid it work? Judge by the LATEST readings (device_metrics recent, the newest values), compared "
                                                         "with before it was approved; not by averages over a window, which still "
                                                         "include the time before the fix. Say so in two sentences, with the values.">>,
                                                     ?FOLLOW_UP_MIN, #{notify => {averato, KeyId, Conv}}),
                            <<"Approved by ", By/binary, ". Go ahead; I'll check the readings in ",
                              (integer_to_binary(?FOLLOW_UP_MIN))/binary, " minutes.">>;
                        reject -> <<"Rejected by ", By/binary, ". I won't pursue it.">>
                    end,
                    {ok, add_reply(KeyId, Conv, Confirm)};
                E -> E
            end;
        %% a purchase, or a change to what it sells (eagent_commerce): its owner decides from the card
        {ok, #{kind := <<"commerce">>, instance := I} = _Appr} ->
            case key_info(KeyId) of
                {ok, #{instance := I}} ->
                    case eagent_approvals:decide(ApprId, Action, By, <<"from the Averato Messenger">>) of
                        {ok, #{status := St} = Done} ->
                            Text = case {Action, St} of
                                {reject, _} -> <<"Rejected by ", By/binary, ". Nothing is bought.">>;
                                {approve, <<"executed">>} -> <<"Approved by ", By/binary, ": done.">>;
                                {approve, _} -> iolist_to_binary([<<"Approved by ">>, By, <<", but it failed: ">>,
                                                                  clip(maps:get(result, Done, <<>>))])
                            end,
                            {ok, add_reply(KeyId, Conv, Text)};
                        E -> E
                    end;
                _ -> {error, not_found}
            end;
        _ -> {error, not_found}
    end.

%% answers(Context) -> boolean(): false when the group's scope for the agent
%% is read only (protocol 2.2 §8.4): it posts nothing there, not even an
%% analysis of what it heard.
-spec answers(map()) -> boolean().
answers(#{group := #{<<"scope">> := #{<<"answer">> := false}}}) -> false;
answers(_) -> true.

%% The prompt for weighing in on what was heard (pure, for tests).
-spec analysis_prompt(map(), map(), [map()]) -> binary().
analysis_prompt(Profile, Ctx, New) ->
    People = case maps:get(members, Ctx, []) of
        [] -> <<>>;
        Ms -> iolist_to_binary(["People: ", lists:join(", ", [case maps:get(<<"id">>, M, null) =:= maps:get(owner, Ctx, x) of
                                                                 true -> [maps:get(<<"name">>, M, <<"?">>), " (the engineer who decides)"];
                                                                 false -> maps:get(<<"name">>, M, <<"?">>)
                                                             end || M <- Ms]), ".\n"])
    end,
    Lines = [[time_of(At), " ", From, ": ", T, "\n"] || #{at := At, from := From, text := T} <- New],
    iolist_to_binary([
        "[You are the owner agent of ", maps:get(<<"name">>, Profile, <<"this component">>), ", listening to people ",
        case maps:get(listening, Ctx, false) of true -> "in a call"; false -> "in a group chat" end,
        " about it. They have not asked you anything. Check what they say against your readings, statistics, "
        "documents and past incidents, with your tools. Speak only if it helps: an analysis that tells them something "
        "they don't know, or a proposal: concrete numbered steps for people to carry out, which the engineer who "
        "decides will approve or reject. You never act yourself. Name a document only if you read it now with your "
        "tools. Both are shown on phones: plain text, short, no Markdown. Answer in English, in JSON: {\"say\": text or null, "
        "\"proposal\": text or null}. null and null is a good answer when you have nothing useful.]\n\n",
        People, "What was said:\n", Lines]).

%% -- notifications -------------------------------------------------------------------

%% The owner's /notify in their own chat with the agent (Conv: that chat):
%% {ok, Answer}. A group's conversation is never one (see the top).
%%   /notify                      where the notifications go, and the groups
%%   /notify here on|off          this chat
%%   /notify group <n> on|off     the group numbered n in that list (or named)
-spec notify_command(binary(), binary(), binary()) -> {ok, binary()}.
notify_command(KeyId, Conv, Text) -> gen_server:call(?MODULE, {notify_command, KeyId, Conv, parse_notify(Text)}).

%% (pure) status | {here, Bool} | {group, Which, Bool} | {usage} | not_command
-spec parse_notify(binary()) -> term().
parse_notify(Text) ->
    case string:lexemes(string:lowercase(string:trim(Text)), " \t\n") of
        [<<"/notify">>] -> status;
        [<<"/notify">>, <<"here">>, OnOff] -> on_off(OnOff, fun(B) -> {here, B} end);
        [<<"/notify">>, OnOff] when OnOff =:= <<"on">>; OnOff =:= <<"off">> -> on_off(OnOff, fun(B) -> {here, B} end);
        [<<"/notify">>, <<"group">> | Rest] when length(Rest) >= 2 ->
            Which = iolist_to_binary(lists:join(<<" ">>, lists:droplast(Rest))),
            on_off(lists:last(Rest), fun(B) -> {group, Which, B} end);
        [<<"/notify">> | _] -> usage;
        _ -> not_command
    end.

on_off(<<"on">>, F) -> F(true);
on_off(<<"off">>, F) -> F(false);
on_off(_, _) -> usage.

%% The conversations a key's notifications go to.
-spec notify_targets(binary()) -> [binary()].
notify_targets(KeyId) ->
    Convs = [{Conv, C} || {{K, Conv}, C} <- tab(?CONVS), K =:= KeyId],
    case [Conv || {Conv, #{notify := true}} <- Convs] of
        [_ | _] = On -> lists:sort(On);
        [] ->
            Free = [{maps:get(at, C, 0), Conv, maps:get(members, C, []) =:= []}
                    || {Conv, C} <- Convs, maps:get(notify, C, unset) =/= false],
            case {lists:sort([{At, Cv} || {At, Cv, true} <- Free]), lists:sort([{At, Cv} || {At, Cv, _} <- Free])} of
                {[_ | _] = Direct, _} -> [element(2, lists:last(Direct))];
                {[], [_ | _] = Any} -> [element(2, lists:last(Any))];
                _ -> []
            end
    end.

groups(KeyId) ->
    lists:sort([{group_name(C), Conv} || {{K, Conv}, C} <- tab(?CONVS), K =:= KeyId, maps:get(members, C, []) =/= []]).

group_name(C) ->
    case maps:get(group, C, #{}) of
        #{<<"name">> := N} when is_binary(N), N =/= <<>> -> N;
        _ -> <<"a group">>
    end.

notify_status(KeyId) ->
    Targets = notify_targets(KeyId),
    Gs = groups(KeyId),
    Here = [Cv || {{K, Cv}, C} <- tab(?CONVS), K =:= KeyId, maps:get(members, C, []) =:= [], lists:member(Cv, Targets)],
    iolist_to_binary(
      [case Here of [] -> <<"Notifications don't come to this chat.">>; _ -> <<"Notifications come to this chat.">> end,
       case Gs of
           [] -> <<" I'm in no group yet.">>;
           _ -> [<<"\n\nGroups I'm in:">>,
                 [[<<"\n">>, integer_to_binary(I), <<". ">>, N, case lists:member(Cv, Targets) of
                                                                    true -> <<" (notifications on)">>; false -> <<>> end]
                  || {I, {N, Cv}} <- lists:zip(lists:seq(1, length(Gs)), Gs)]]
       end,
       <<"\n\n/notify here on|off, /notify group <number> on|off. Everyone in a group sees what is sent there.">>]).

notify_for(#{notify_for := [_ | _] = L}, Info) -> Info#{notify_for => lists:usort(L)};
notify_for(_, Info) -> Info.

set_conv_notify(KeyId, Conv, B) ->
    C = conv(KeyId, Conv),
    ets:insert(?CONVS, {{KeyId, Conv}, C#{notify => B}}).

%% An event happened (eagent_events): tell the instance's keys that want it.
-spec event(map()) -> ok.
event(#{type := <<"approval.requested">>, data := #{kind := <<"proposal">>}}) ->
    ok;                                   %% the agent's own proposal: its card in the chat is the notice
event(#{type := T} = E) when T =:= <<"alert.opened">>; T =:= <<"approval.requested">> ->
    case whereis(?MODULE) =/= undefined andalso eagent_ext:notify_wanted(E) of
        false -> ok;
        true -> gen_server:cast(?MODULE, {event, E})
    end;
%% commerce (eagent_commerce): only in the messenger, never by mail. A payment whose
%% answer was lost, on either side, waits for a person.
event(#{type := T} = E) when T =:= <<"commerce.unknown">> ->
    case whereis(?MODULE) of undefined -> ok; _ -> gen_server:cast(?MODULE, {event, E}) end;
event(#{type := <<"commerce.purchase">>, data := #{status := <<"outcome_unknown">>}} = E) ->
    case whereis(?MODULE) of undefined -> ok; _ -> gen_server:cast(?MODULE, {event, E}) end;
event(_) -> ok.

%% -- the process ------------------------------------------------------------------------

init([]) ->
    Dir = ets_snapshot:usable_dir(eagent_stats:dir()),
    [_ = ets_snapshot:restore(T, Dir, fun() -> ets:new(T, [named_table, protected, set, {read_concurrency, true}]) end)
     || T <- [?KEYS, ?CONVS]],
    %% the requests per key and minute (averato_handler counts them here)
    averato_rate = ets:new(averato_rate, [named_table, public, set, {write_concurrency, true}]),
    erlang:send_after(?SAVE_MS, self(), save),
    erlang:send_after(?SWEEP_MS, self(), sweep),
    {ok, #{dir => Dir, dirty => false, last => #{}, timers => #{}, analysing => #{}}}.

handle_call({create_key, I, Person, Notify, Opts}, _From, S) ->
    Key = <<"ak_", (binary:encode_hex(crypto:strong_rand_bytes(24), lowercase))/binary>>,
    Info = notify_for(Opts, #{id => <<"avk_", (binary:encode_hex(crypto:strong_rand_bytes(6), lowercase))/binary>>,
                              instance => I, person => Person, notify => Notify, created_at => now_ms()}),
    ets:insert(?KEYS, {hash(Key), Info#{hash => hash(Key)}}),
    {reply, {ok, Key, Info}, dirty(S)};
handle_call({pair, I, K, Person, Notify, Opts}, _From, S) ->
    Key = key_for(K),
    case ets:lookup(?KEYS, hash(Key)) of
        [{_, #{instance := I} = Info}] -> {reply, {ok, maps:without([hash, secret], Info)}, S};
        [{_, _}] -> {reply, {error, bad_code}, S};          %% this code is another instance's
        [] ->
            Info = notify_for(Opts, #{id => <<"avp_", (binary:encode_hex(crypto:strong_rand_bytes(6), lowercase))/binary>>,
                                      instance => I, person => Person, notify => Notify, created_at => now_ms(), kind => peer}),
            ets:insert(?KEYS, {hash(Key), Info#{hash => hash(Key), secret => K}}),
            {reply, {ok, Info}, dirty(S)}
    end;
handle_call({notify_for, I, KeyId, For}, _From, S) ->
    case [{H, K} || {H, #{id := Id, instance := In} = K} <- ets:tab2list(?KEYS), Id =:= KeyId, In =:= I] of
        [{H, K}] ->
            K1 = notify_for(#{notify_for => For}, maps:remove(notify_for, K)),
            ets:insert(?KEYS, {H, K1}),
            {reply, {ok, maps:without([hash, secret], K1)}, dirty(S)};
        [] -> {reply, {error, not_found}, S}
    end;
handle_call({revoke, I, KeyId}, _From, S) ->
    case [H || {H, #{id := Id, instance := In}} <- ets:tab2list(?KEYS), Id =:= KeyId, In =:= I] of
        [H] ->
            ets:delete(?KEYS, H),
            [ets:delete(?CONVS, K) || {{Kid, _} = K, _} <- ets:tab2list(?CONVS), Kid =:= KeyId],
            {reply, ok, dirty(S)};
        [] -> {reply, {error, not_found}, S}
    end;
handle_call({notify_command, KeyId, Conv, Cmd}, _From, S) ->
    Answer = case Cmd of
        status -> notify_status(KeyId);
        {here, B} ->
            set_conv_notify(KeyId, Conv, B),
            <<(case B of true -> <<"Notifications on for this chat. ">>; false -> <<"Notifications off for this chat. ">> end)/binary,
              (notify_status(KeyId))/binary>>;
        {group, Which, B} ->
            Gs = groups(KeyId),
            Pick = case catch binary_to_integer(Which) of
                N when is_integer(N), N >= 1, N =< length(Gs) -> [element(2, lists:nth(N, Gs))];
                _ -> [Cv || {Name, Cv} <- Gs, string:lowercase(Name) =:= Which]
            end,
            case Pick of
                [Cv] ->
                    set_conv_notify(KeyId, Cv, B),
                    logger:notice("[averato] ~s: notifications ~s for a group", [KeyId, case B of true -> "on"; false -> "off" end]),
                    notify_status(KeyId);
                _ -> <<"I don't know that group. ", (notify_status(KeyId))/binary>>
            end;
        _ -> <<"/notify shows where notifications go; /notify here on|off; /notify group <number> on|off.">>
    end,
    {reply, {ok, Answer}, dirty(S)};
handle_call({members, KeyId, Conv, Group, Members, Owner}, _From, S) ->
    C = conv(KeyId, Conv),
    ets:insert(?CONVS, {{KeyId, Conv}, C#{group => Group, members => Members, owner => Owner, at => now_ms()}}),
    {reply, ok, dirty(S)};
handle_call({listening, KeyId, Conv, On, By}, _From, S) ->
    C = conv(KeyId, Conv),
    ets:insert(?CONVS, {{KeyId, Conv}, C#{listening => On, at => now_ms()}}),
    logger:notice("[averato] ~s ~s listening in ~s (~s)", [KeyId, case On of true -> "started"; false -> "stopped" end, Conv, By]),
    {reply, ok, case On of true -> dirty(S); false -> schedule(KeyId, Conv, 0, dirty(S)) end};
handle_call({reply, KeyId, Conv, Text, Extra}, _From, S) ->
    {R, S1} = put_reply(KeyId, Conv, Text, Extra, S),
    {reply, R, S1};
handle_call({seen, KeyId, Conv, MsgId}, _From, S) ->
    C = conv(KeyId, Conv),
    Seen = maps:get(seen, C),
    case lists:member(MsgId, Seen) of
        true -> {reply, seen, S};
        false ->
            ets:insert(?CONVS, {{KeyId, Conv}, C#{seen := lists:sublist([MsgId | Seen], ?MAX_SEEN), at := now_ms()}}),
            {reply, new, dirty(S)}
    end;
handle_call({reply, KeyId, Conv, Text}, _From, S) ->
    {R, S1} = put_reply(KeyId, Conv, Text, S),
    {reply, R, S1};
handle_call(_, _From, S) -> {reply, {error, unknown}, S}.

handle_cast({heard, KeyId, Conv, From, Text}, S) ->
    C = conv(KeyId, Conv),
    Line = #{at => now_ms(), from => From, text => clip(Text, 2000)},
    ets:insert(?CONVS, {{KeyId, Conv}, C#{heard => lists:sublist([Line | maps:get(heard, C, [])], ?MAX_HEARD),
                                          new_heard => maps:get(new_heard, C, 0) + 1, at => now_ms()}}),
    {noreply, schedule(KeyId, Conv, ?QUIET_MS, dirty(S))};
handle_cast({analysed, Key}, #{analysing := A} = S) ->
    {noreply, S#{analysing := maps:remove(Key, A)}};
handle_cast({event, #{type := T, instance := I} = E}, #{last := Last} = S) ->
    Now = now_ms(),
    Keys = [K || {_, #{instance := In, notify := true} = K} <- ets:tab2list(?KEYS),
                 In =:= I orelse lists:member(I, maps:get(notify_for, K, [])) orelse maps:get(notify_for, K, []) =:= [<<"*">>]],
    %% a commerce request is a card to decide, each its own (no cooldown hides one);
    %% an alert, per alert: a second, different one is not hidden by the first
    {What, Extra} = case E of
        #{type := <<"approval.requested">>, data := #{kind := <<"commerce">>, id := ApprId}} ->
            {ApprId, #{kind => proposal, proposal => ApprId}};
        #{type := <<"alert.opened">>, data := #{key := AK}} -> {{T, AK}, #{}};
        _ -> {T, #{}}
    end,
    S1 = lists:foldl(fun(#{id := KeyId}, Acc0) ->
                 lists:foldl(fun(Conv, Acc = #{last := L}) ->
                     Cool = {KeyId, Conv, What},
                     case Now - maps:get(Cool, L, 0) >= ?COOLDOWN_MS of
                         false -> Acc;
                         true -> notice_to(KeyId, Conv, E, Extra, Now, Acc#{last := L#{Cool => Now}})
                     end
                 end, Acc0, notify_targets(KeyId))
             end, S#{last := prune_last(Last, Now)}, Keys),
    {noreply, S1};
handle_cast(_, S) -> {noreply, S}.

handle_info({analyse, {KeyId, Conv} = Key}, #{timers := Ts, analysing := A} = S) ->
    S1 = S#{timers := maps:remove(Key, Ts)},
    C = conv(KeyId, Conv),
    N = maps:get(new_heard, C, 0),
    case {N > 0 andalso answers(context(KeyId, Conv)), maps:is_key(Key, A), key_info(KeyId)} of
        {true, false, {ok, Info}} ->
            New = lists:reverse(lists:sublist(maps:get(heard, C, []), N)),
            ets:insert(?CONVS, {Key, C#{new_heard => 0, analysed_at => now_ms()}}),
            Self = self(),
            spawn(fun() -> _ = (catch analyse(Info, KeyId, Conv, New)), gen_server:cast(Self, {analysed, Key}) end),
            {noreply, S1#{analysing := A#{Key => true}}};
        _ -> {noreply, S1}
    end;
handle_info(save, S) ->
    erlang:send_after(?SAVE_MS, self(), save),
    {noreply, save(S)};
handle_info(sweep, S) ->
    erlang:send_after(?SWEEP_MS, self(), sweep),
    Cut = now_ms() - ?KEEP_MS,
    Old = [K || {K, #{at := At}} <- ets:tab2list(?CONVS), At < Cut],
    [ets:delete(?CONVS, K) || K <- Old],
    {noreply, case Old of [] -> S; _ -> dirty(S) end};
handle_info(_, S) -> {noreply, S}.

terminate(_, S) -> _ = save(S), ok.

%% -- helpers ------------------------------------------------------------------------------

%% The cooldowns still running, and the notices of the last hour.
prune_last(Last, Now) ->
    maps:filtermap(fun({sent, _, _}, Ats) when is_list(Ats) ->
                           case [A || A <- Ats, A > Now - 3_600_000] of [] -> false; Keep -> {true, Keep} end;
                      (_, At) when is_integer(At) -> At > Now - ?COOLDOWN_MS;
                      (_, _) -> false
                   end, Last).

%% A notice into a conversation, within its hourly cap: past it, one line
%% that more wait on the dashboard, then nothing until the hour has room.
notice_to(KeyId, Conv, E, Extra, Now, S) ->
    Sent = [At || At <- maps:get({sent, KeyId, Conv}, maps:get(last, S), []), At > Now - 3_600_000],
    Last = maps:get(last, S),
    case length(Sent) of
        N when N < ?MAX_NOTICES_HOUR ->
            {_, S1} = put_reply(KeyId, Conv, notice(E), Extra, S),
            S1#{last := (maps:get(last, S1))#{{sent, KeyId, Conv} => [Now | Sent]}};
        ?MAX_NOTICES_HOUR ->
            {_, S1} = put_reply(KeyId, Conv, iolist_to_binary([<<"More notifications this hour wait on the dashboard (">>,
                                                               dashboard(), <<").">>]), #{}, S),
            S1#{last := (maps:get(last, S1))#{{sent, KeyId, Conv} => [Now | Sent]}};
        _ -> S#{last := Last}
    end.

put_reply(KeyId, Conv, Text, S) -> put_reply(KeyId, Conv, Text, #{}, S).

put_reply(KeyId, Conv, Text, Extra, S) ->
    C = #{seq := Seq0, replies := Rs} = conv(KeyId, Conv),
    Seq = Seq0 + 1,
    R = (maps:with([kind, proposal, item, frame], Extra))#{id => <<"r-", (integer_to_binary(Seq))/binary>>, seq => Seq, text => clip(Text),
          at => list_to_binary(calendar:system_time_to_rfc3339(now_ms(), [{unit, millisecond}, {offset, "Z"}]))},
    ets:insert(?CONVS, {{KeyId, Conv}, C#{seq := Seq, replies := lists:sublist([R | Rs], ?MAX_REPLIES), at := now_ms()}}),
    {R, dirty(S)}.

%% Weigh in on what was heard: QUIET_MS after the last thing, but no sooner
%% than MIN_GAP_MS after the last analysis (Delay 0: as soon as allowed).
schedule(KeyId, Conv, Delay, #{timers := Ts} = S) ->
    Key = {KeyId, Conv},
    _ = case maps:get(Key, Ts, undefined) of undefined -> ok; Ref -> erlang:cancel_timer(Ref) end,
    Last = maps:get(analysed_at, conv(KeyId, Conv), 0),
    At = max(now_ms() + Delay, Last + ?MIN_GAP_MS),
    S#{timers := Ts#{Key => erlang:send_after(max(0, At - now_ms()), self(), {analyse, Key})}}.

%% The model weighs what was heard against what it knows; what it has to say
%% goes into the conversation.
analyse(#{instance := I} = Info, KeyId, Conv, New) ->
    Profile = case catch device_profiles:get_profile(I) of {ok, P} -> P; _ -> #{} end,
    Prompt = analysis_prompt(Profile, context(KeyId, Conv), New),
    Schema = #{<<"type">> => <<"object">>, <<"required">> => [<<"say">>, <<"proposal">>],
               <<"properties">> => #{<<"say">> => #{<<"type">> => [<<"string">>, <<"null">>]},
                                     <<"proposal">> => #{<<"type">> => [<<"string">>, <<"null">>]}}},
    Opts = #{conversation => <<"averato:", KeyId/binary, ":", Conv/binary>>,
             requester => <<"averato:", (maps:get(person, Info, <<"owner">>))/binary>>,
             work => #{output_schema => Schema}},
    case catch eagent_chat:chat(I, Prompt, Opts) of
        {ok, #{reply := R}} ->
            case catch jsx:decode(R, [return_maps]) of
                #{} = M ->
                    case maps:get(<<"say">>, M, null) of
                        Say when is_binary(Say), Say =/= <<>> -> add_reply(KeyId, Conv, Say);
                        _ -> ok
                    end,
                    case maps:get(<<"proposal">>, M, null) of
                        Pr when is_binary(Pr), Pr =/= <<>> -> add_proposal(KeyId, Conv, Pr);
                        _ -> ok
                    end;
                _ -> logger:notice("[averato] an analysis that isn't JSON: ~0p", [R])
            end;
        Other -> logger:notice("[averato] an analysis failed: ~0p", [Other])
    end.

key_info(KeyId) ->
    case [K || {_, #{id := Id} = K} <- tab(?KEYS), Id =:= KeyId] of
        [K | _] -> {ok, K};
        [] -> error
    end.

time_of(Ms) ->
    {_, {H, M, Sec}} = calendar:system_time_to_universal_time(Ms, millisecond),
    io_lib:format("[~2..0B:~2..0B:~2..0B]", [H, M, Sec]).

clip(T, N) when is_binary(T), byte_size(T) > N -> <<(binary:part(T, 0, N - 3))/binary, "...">>;
clip(T, _) -> T.

conv(KeyId, Conv) ->
    case ets:lookup(?CONVS, {KeyId, Conv}) of
        [{_, C}] -> C;
        [] -> #{seen => [], replies => [], seq => 0, at => now_ms()}
    end.

%% A notification's text: the same words as the owner's mail (eagent_notify).
notice(#{type := <<"commerce.unknown">>, instance := I, data := D}) ->
    iolist_to_binary([I, <<": a sale may have been paid, but its answer was lost: ">>, txt(maps:get(qty, D, <<>>)), <<" x ">>,
                      txt(maps:get(product, D, <<>>)), <<" (order ">>, txt(maps:get(order, D, <<>>)), <<").\n\n">>,
                      <<"Look the payer up on the chain, then decide on the dashboard's Commerce page (Needs a decision). ">>,
                      <<"Its stock stays held until then.">>]);
notice(#{type := <<"commerce.purchase">>, instance := I, data := D}) ->
    iolist_to_binary([I, <<": a purchase may have been paid, but its answer was lost: ">>, txt(maps:get(qty, D, <<>>)), <<" x ">>,
                      txt(maps:get(sku, D, <<>>)), <<" for at most ">>, txt(maps:get(amount, D, <<>>)), <<" ">>,
                      txt(maps:get(currency, D, <<>>)), <<".\n\nLook it up on the chain, then decide on the dashboard's Commerce page ">>,
                      <<"(Needs a decision). It counts toward today's limit until then.">>]);
notice(E) ->
    {Subject, Body} = eagent_notify:message(E, #{dashboard => dashboard()}),
    iolist_to_binary([Subject, <<"\n\n">>, Body]).

dashboard() ->
    case os:getenv("EAGENT_DASHBOARD_URL") of
        U when is_list(U), U =/= "" -> list_to_binary(U);
        _ -> <<"the eagent dashboard">>
    end.

txt(B) when is_binary(B) -> B;
txt(I) when is_integer(I) -> integer_to_binary(I);
txt(T) -> iolist_to_binary(io_lib:format("~0p", [T])).

clip(T) when is_binary(T), byte_size(T) > ?MAX_TEXT -> <<(binary:part(T, 0, ?MAX_TEXT - 3))/binary, "...">>;
clip(T) when is_binary(T) -> T;
clip(T) -> iolist_to_binary(io_lib:format("~0p", [T])).

hash(Key) -> crypto:hash(sha256, Key).

tab(T) -> try ets:tab2list(T) catch _:_ -> [] end.

dirty(S) -> S#{dirty := true}.

save(#{dirty := false} = S) -> S;
save(#{dir := Dir} = S) -> _ = ets_snapshot:save([?KEYS, ?CONVS], Dir), S#{dirty := false}.

now_ms() -> erlang:system_time(millisecond).
