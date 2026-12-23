%% eagent_callers.erl — the Caller Profiler of the STEM Agent paper
%% (docs/STEM.md): what eagent learns about each caller from their requests,
%% and the ten behaviour parameters the adapt phase derives from it.
%%
%% A caller is who asks: a person, a team, the operator. Public visitors,
%% other owners asking, monitoring and golden runs are not profiled.
%%
%% Dimensions, each in [0, 1] (0.5 until there is a signal), in the paper's
%% four categories:
%%   style (5)       verbosity, formality, technical_depth, structure, and the
%%                   language (counted, the most used one wins)
%%   principles (4)  correctness, testing, security, evidence
%%   philosophy (8)  pragmatism, risk_tolerance, innovation, detail,
%%                   autonomy, exploration, explanation, urgency
%%   habits          requests, mean length, active hours, follow-ups
%% A request's words give signals for some dimensions; each is learned by an
%% exponential moving average, v <- (1 - 0.1) v + 0.1 s. The profile's
%% confidence is n / (n + 10) for n requests: below 5 it counts for little.
%%
%% params/2: the ten behaviour parameters for a request, each its default
%% moved towards the caller's learned value by the confidence, then by the
%% request (its complexity):
%%   reasoning_depth (3, 1..5), exploration (0.3), verbosity (0.5),
%%   confidence_threshold (0.7), tool_use_preference (0.5), creativity
%%   (0.5), proactive_suggestions (true), self_reflection_every (5 tool
%%   rounds), max_plan_steps (10), memory_breadth (10 passages)
%% instruction/1: what of them the model is told (length, structure,
%% language, alternatives, uncertainty, suggestions, checking with tools).
%%
%% Kept in ETS, saved like eagent's other tables (ets_snapshot); a caller's
%% profile can be read and forgotten (GET, DELETE /api/v1/callers/:id).
-module(eagent_callers).
-behaviour(gen_server).

-export([start_link/0, caller/1, observe/3, profile/1, list/0, forget/1, params/2, instruction/1, defaults/0]).
-export([signals/1]).   %% pure, for tests
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-define(TAB, eagent_callers).
-define(ALPHA, 0.1).
-define(KAPPA, 10).
-define(SAVE_MS, 30_000).

-define(STYLE, [verbosity, formality, technical_depth, structure]).
-define(PRINCIPLES, [correctness, testing, security, evidence]).
-define(PHILOSOPHY, [pragmatism, risk_tolerance, innovation, detail, autonomy, exploration, explanation, urgency]).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% Who a request's options name, or undefined when it is not profiled.
-spec caller(map()) -> binary() | undefined.
caller(Opts) ->
    case maps:get(requester, Opts, null) of
        <<"public">> -> undefined;
        <<"owner:", _/binary>> -> undefined;
        <<"monitor", _/binary>> -> undefined;
        <<"golden">> -> undefined;
        R when is_binary(R), R =/= <<>> -> R;
        _ -> case maps:get(mode, Opts, auto) of monitor -> undefined; _ -> <<"operator">> end
    end.

%% Learn from one request (asynchronous).
-spec observe(binary() | undefined, binary(), map()) -> ok.
observe(undefined, _, _) -> ok;
observe(Caller, Message, _Perception) when is_binary(Message) ->
    gen_server:cast(?MODULE, {observe, Caller, Message, erlang:system_time(millisecond)}).

-spec profile(binary()) -> {ok, map()} | {error, not_found}.
profile(Caller) ->
    case catch ets:lookup(?TAB, Caller) of
        [{_, P}] -> {ok, view(Caller, P)};
        _ -> {error, not_found}
    end.

-spec list() -> [map()].
list() ->
    case catch ets:tab2list(?TAB) of
        L when is_list(L) -> lists:sort(fun(#{caller := A}, #{caller := B}) -> A =< B end,
                                        [view(C, P) || {C, P} <- L]);
        _ -> []
    end.

%% Forget a caller entirely (the paper's "forget-me").
-spec forget(binary()) -> ok.
forget(Caller) -> gen_server:call(?MODULE, {forget, Caller}).

%% -- the behaviour parameters --------------------------------------------------

defaults() ->
    #{reasoning_depth => 3, exploration => 0.3, verbosity => 0.5, confidence_threshold => 0.7,
      tool_use_preference => 0.5, creativity => 0.5, proactive_suggestions => true,
      self_reflection_every => 5, max_plan_steps => 10, memory_breadth => 10}.

%% The ten parameters for Caller's request with Perception (eagent_strategy).
-spec params(binary() | undefined, map()) -> map().
params(Caller, Perception) ->
    {Dims, Conf} = case Caller =/= undefined andalso catch ets:lookup(?TAB, Caller) of
        [{_, #{dims := D, n := N}}] -> {D, N / (N + ?KAPPA)};
        _ -> {#{}, 0.0}
    end,
    D0 = defaults(),
    V = fun(K) -> maps:get(K, Dims, 0.5) end,
    Avg = fun(Ks) -> lists:sum([V(K) || K <- Ks]) / length(Ks) end,
    Blend = fun(K, Learned) -> maps:get(K, D0) + Conf * (Learned - maps:get(K, D0)) end,
    Complex = case maps:get(complexity, Perception, medium) of complex -> 1; simple -> -1; _ -> 0 end,
    Depth = clamp(round(Blend(reasoning_depth, 2 + 3 * Avg([correctness, detail, explanation])) + Complex), 1, 5),
    Steps = clamp(round(Blend(max_plan_steps, 6 + 8 * V(detail))) + 4 * max(Complex, 0), 3, 20),
    Reflect = clamp(round(Blend(self_reflection_every, 8 - 5 * V(correctness) + 3 * V(pragmatism) - 1.5)), 2, 10),
    #{reasoning_depth => Depth,
      exploration => round2(Blend(exploration, Avg([exploration, innovation, risk_tolerance]))),
      verbosity => round2(Blend(verbosity, (V(verbosity) * 2 + V(detail)) / 3)),
      confidence_threshold => round2(Blend(confidence_threshold, 0.6 + 0.3 * V(correctness))),
      tool_use_preference => round2(Blend(tool_use_preference, Avg([evidence, correctness, testing]))),
      creativity => round2(Blend(creativity, Avg([innovation, exploration]))),
      proactive_suggestions => not (Conf > 0.3 andalso V(pragmatism) > 0.75 andalso V(verbosity) < 0.3),
      self_reflection_every => Reflect,
      max_plan_steps => Steps,
      memory_breadth => clamp(round(Blend(memory_breadth, 5 + 10 * Avg([detail, evidence]))), 3, 20),
      %% not parameters: what the instruction uses
      structure => V(structure) > 0.6 andalso Conf > 0.2,
      language => case Caller =/= undefined andalso catch ets:lookup(?TAB, Caller) of
                      [{_, #{langs := Ls}}] when map_size(Ls) > 0, Conf > 0.2 -> top(Ls);
                      _ -> undefined
                  end,
      confidence => round2(Conf)}.

%% What the model is told of the parameters (nothing when they are the defaults').
-spec instruction(map()) -> binary().
instruction(P) ->
    Lines = [
        case maps:get(verbosity, P) of
            X when X =< 0.3 -> <<"Answer briefly: the essentials only.">>;
            X when X >= 0.7 -> <<"Answer in detail: explain your reasoning and the context.">>;
            _ -> skip
        end,
        case maps:get(structure, P, false) of true -> <<"Structure the answer: lists or a table where they help.">>; _ -> skip end,
        case maps:get(language, P, undefined) of
            <<"bg">> -> <<"Answer in Bulgarian unless asked otherwise.">>;
            <<"de">> -> <<"Answer in German unless asked otherwise.">>;
            _ -> skip
        end,
        case maps:get(exploration, P) >= 0.6 of true -> <<"Mention a real alternative when there is one.">>; false -> skip end,
        case maps:get(tool_use_preference, P) of
            T when T >= 0.65 -> <<"Check facts with your tools before you state them.">>;
            T when T =< 0.3 -> <<"Answer from what you know when no tool is needed.">>;
            _ -> skip
        end,
        case maps:get(confidence_threshold, P) >= 0.8 of
            true -> <<"Say plainly how sure you are when you are not certain.">>; false -> skip end,
        case maps:get(proactive_suggestions, P) of false -> <<"Do not add suggestions nobody asked for.">>; true -> skip end],
    case [L || L <- Lines, L =/= skip] of
        [] -> <<>>;
        Ls -> iolist_to_binary([<<"For this person: ">>, lists:join(<<" ">>, Ls)])
    end.

%% -- signals ----------------------------------------------------------------

%% What one message says about its author: #{Dimension => Signal in [0, 1]}.
-spec signals(binary()) -> map().
signals(Message) ->
    M = string:lowercase(Message),
    Words = length(string:lexemes(M, " \t\n")),
    Has = fun(Ws) -> lists:any(fun(W) -> binary:match(M, W) =/= nomatch end, Ws) end,
    Pick = fun(Rules) -> case [S || {Ws, S} <- Rules, Has(Ws)] of [S | _] -> S; [] -> none end end,
    Signals = #{
        verbosity => Pick([{[<<"briefly">>, <<"short answer">>, <<"one sentence">>, <<"in one word">>, <<"tl;dr">>, <<"just the number">>], 0.0},
                           {[<<"in detail">>, <<"elaborate">>, <<"explain fully">>, <<"thoroughly">>], 1.0}]),
        formality => Pick([{[<<"please">>, <<"kindly">>, <<"could you">>, <<"would you">>], 0.8},
                           {[<<"hey">>, <<"thx">>, <<"pls">>, <<"lol">>], 0.2}]),
        technical_depth => tech(M, Words),
        structure => Pick([{[<<"as a list">>, <<"a table">>, <<"bullet">>, <<"step by step">>, <<"steps">>], 1.0}]),
        correctness => Pick([{[<<"exact">>, <<"precise">>, <<"accurate">>, <<"double-check">>, <<"make sure">>], 1.0},
                             {[<<"roughly">>, <<"approximately">>, <<"ballpark">>, <<"quick estimate">>], 0.2}]),
        testing => Pick([{[<<"test">>, <<"verify">>, <<"check that">>], 1.0}]),
        security => Pick([{[<<"secure">>, <<"safety">>, <<"safe">>, <<"risk">>, <<"danger">>, <<"permission">>], 1.0}]),
        evidence => Pick([{[<<"source">>, <<"cite">>, <<"reference">>, <<"based on">>, <<"documentation">>, <<"manual">>], 1.0}]),
        pragmatism => Pick([{[<<"quick">>, <<"just ">>, <<"simple">>, <<"asap">>, <<"fast">>], 1.0},
                            {[<<"ideally">>, <<"best practice">>, <<"properly">>], 0.2}]),
        risk_tolerance => Pick([{[<<"careful">>, <<"cautious">>, <<"don't risk">>, <<"safe">>], 0.1},
                                {[<<"experiment">>, <<"go ahead">>, <<"whatever works">>, <<"try it">>], 0.8}]),
        innovation => Pick([{[<<"new way">>, <<"alternative">>, <<"idea">>, <<"creative">>, <<"innovative">>, <<"better way">>], 1.0}]),
        detail => Pick([{[<<"detail">>, <<"thorough">>, <<"complete">>, <<"every ">>], 1.0},
                        {[<<"summary">>, <<"overview">>, <<"gist">>, <<"in short">>], 0.1}]),
        autonomy => Pick([{[<<"go ahead">>, <<"just do">>, <<"fix it">>, <<"do it">>], 0.9},
                          {[<<"should i">>, <<"what do you recommend">>, <<"can you suggest">>], 0.3}]),
        exploration => Pick([{[<<"options">>, <<"alternatives">>, <<"compare">>, <<"what else">>], 1.0}]),
        explanation => Pick([{[<<"explain">>, <<"why ">>, <<"how does">>, <<"understand">>], 1.0}]),
        urgency => Pick([{[<<"urgent">>, <<"immediately">>, <<"asap">>, <<"emergency">>, <<"right now">>], 1.0}])},
    maps:filter(fun(_, S) -> S =/= none end, Signals).

tech(M, Words) when Words > 0 ->
    Tech = length(binary:matches(M, [<<" bar">>, <<"°c"/utf8>>, <<" kw">>, <<" rpm">>, <<" hz">>, <<" mbar">>, <<"_">>,
                                     <<"()">>, <<" api">>, <<" json">>, <<" pid">>, <<" setpoint">>, <<" sensor">>])),
    case Tech of 0 when Words < 6 -> none; _ -> min(1.0, Tech / max(1, Words div 6) / 2) end;
tech(_, _) -> none.

lang(Message) ->
    case re:run(Message, "\\p{Cyrillic}", [unicode, ucp]) of
        {match, _} -> <<"bg">>;
        nomatch ->
            M = string:lowercase(Message),
            case re:run(M, "[äöüß]|\\b(und|ist|nicht|bitte|wie|warum)\\b", [unicode]) of
                {match, _} -> <<"de">>;
                nomatch -> <<"en">>
            end
    end.

%% -- the process: one writer of the table ----------------------------------------

init([]) ->
    Dir = ets_snapshot:usable_dir(eagent_stats:dir()),
    _ = ets_snapshot:restore(?TAB, Dir, fun() -> ets:new(?TAB, [named_table, protected, set, {read_concurrency, true}]) end),
    erlang:send_after(?SAVE_MS, self(), save),
    {ok, #{dir => Dir, dirty => false}}.

handle_call({forget, Caller}, _From, S) ->
    ets:delete(?TAB, Caller),
    {reply, ok, S#{dirty => true}};
handle_call(_, _From, S) -> {reply, {error, unknown}, S}.

handle_cast({observe, Caller, Message, Now}, S) ->
    P0 = case ets:lookup(?TAB, Caller) of
        [{_, P}] -> P;
        [] -> #{dims => #{}, n => 0, langs => #{}, hours => #{}, mean_words => 0.0, follow_ups => 0, last_at => 0}
    end,
    Sig = signals(Message),
    Dims = maps:fold(fun(K, St, D) -> D#{K => round4((1 - ?ALPHA) * maps:get(K, D, 0.5) + ?ALPHA * St)} end,
                     maps:get(dims, P0), Sig),
    N = maps:get(n, P0) + 1,
    Words = length(string:lexemes(Message, " \t\n")),
    {{_, _, _}, {H, _, _}} = calendar:system_time_to_universal_time(Now, millisecond),
    Follow = maps:get(follow_ups, P0) + case Now - maps:get(last_at, P0) < 600_000 of true -> 1; false -> 0 end,
    P1 = P0#{dims => Dims, n => N,
             langs => maps:update_with(lang(Message), fun(C) -> C + 1 end, 1, maps:get(langs, P0)),
             hours => maps:update_with(H, fun(C) -> C + 1 end, 1, maps:get(hours, P0)),
             mean_words => round2(maps:get(mean_words, P0) + (Words - maps:get(mean_words, P0)) / N),
             follow_ups => Follow, last_at => Now},
    ets:insert(?TAB, {Caller, P1}),
    {noreply, S#{dirty => true}};
handle_cast(_, S) -> {noreply, S}.

handle_info(save, S) ->
    erlang:send_after(?SAVE_MS, self(), save),
    {noreply, save(S)};
handle_info(_, S) -> {noreply, S}.

terminate(_, S) -> _ = save(S), ok.

save(#{dirty := false} = S) -> S;
save(#{dir := Dir} = S) -> _ = ets_snapshot:save([?TAB], Dir), S#{dirty => false}.

%% -- views -----------------------------------------------------------------------

view(Caller, #{dims := D, n := N} = P) ->
    Cat = fun(Ks) -> maps:from_list([{K, maps:get(K, D, 0.5)} || K <- Ks]) end,
    #{caller => Caller, interactions => N, confidence => round2(N / (N + ?KAPPA)),
      style => (Cat(?STYLE))#{language => case maps:get(langs, P) of L when map_size(L) > 0 -> top(L); _ -> null end},
      principles => Cat(?PRINCIPLES), philosophy => Cat(?PHILOSOPHY),
      habits => #{mean_words => maps:get(mean_words, P), follow_ups => maps:get(follow_ups, P),
                  active_hours_utc => [H || {H, _} <- lists:sublist(lists:reverse(lists:keysort(2, maps:to_list(maps:get(hours, P)))), 3)],
                  last_at => maps:get(last_at, P)},
      params => params(Caller, #{complexity => medium})}.

top(M) -> element(1, hd(lists:reverse(lists:keysort(2, maps:to_list(M))))).
clamp(V, Lo, Hi) -> max(Lo, min(Hi, V)).
round2(X) -> round(X * 100) / 100.
round4(X) -> round(X * 10000) / 10000.
