%% eagent_strategy.erl — what a request is, and how the model should reason
%% about it (the STEM Agent paper's Perceive and strategy selection,
%% docs/STEM.md).
%%
%% perceive/2  the request's intent (one of ten) and complexity (simple,
%%             medium, complex), by rules on its words: no model, no cost
%% select/3    the reasoning strategy, by the paper's rules:
%%               a request that needs the instance's tools  -> react
%%               a complex one                              -> reflexion
%%               an analysis or a creative request          -> debate
%%               otherwise                                  -> cot
%%             The profile's "reasoning" (auto, the default, or one of the
%%             four) fixes it for an instance.
%% instruction/1  what the model is told for each strategy (its system
%%             prompt, eagent_chat's work); reflexion also gets a second
%%             pass in agent_instance: the draft reviewed against what the
%%             tools returned, then the final answer.
-module(eagent_strategy).

-export([perceive/2, select/3, instruction/1, strategies/0]).

-type intent() :: status | diagnosis | action | howto | explain | analysis | creative | code | proof | chat.
-type complexity() :: simple | medium | complex.
-type strategy() :: react | cot | reflexion | debate.
-export_type([intent/0, complexity/0, strategy/0]).

strategies() -> [react, cot, reflexion, debate].

%% The intent and complexity of Message for the instance with profile P.
-spec perceive(binary(), map()) -> #{intent := intent(), complexity := complexity(), needs_tools := boolean()}.
perceive(Message, P) ->
    M = string:lowercase(Message),
    Intent = intent(M),
    Metrics = [N || #{<<"name">> := N} <- maps:get(<<"metrics">>, P, []), binary:match(M, string:lowercase(N)) =/= nomatch],
    Live = has_any(M, [<<"now">>, <<"current">>, <<"right now">>, <<"at the moment">>, <<"currently">>, <<"reading">>,
                       <<"today">>, <<"last ">>, <<"latest">>]),
    NeedsTools = Metrics =/= [] orelse lists:member(Intent, [status, diagnosis, action])
                 orelse (Live andalso maps:get(<<"metrics">>, P, []) =/= []),
    #{intent => Intent, complexity => complexity(M), needs_tools => NeedsTools}.

%% The strategy: the profile's "reasoning" when it names one, else the rules.
-spec select(map(), map(), [atom() | binary()]) -> strategy().
select(Perception, P, Tools) ->
    case maps:get(<<"reasoning">>, P, <<"auto">>) of
        <<"auto">> -> rules(Perception, Tools);
        S when is_binary(S) ->
            case [X || X <- strategies(), atom_to_binary(X) =:= S] of
                [X] -> X;
                [] -> rules(Perception, Tools)
            end
    end.

rules(#{needs_tools := true}, Tools) when Tools =/= [] -> react;
rules(#{complexity := complex}, _) -> reflexion;
rules(#{intent := I}, _) when I =:= analysis; I =:= creative -> debate;
rules(_, _) -> cot.

%% What the model is told for a strategy.
-spec instruction(strategy()) -> binary().
instruction(react) ->
    <<"Reasoning: work in steps. Decide what you need to know, call the tool that tells you, read its result, "
      "and repeat until you can answer from what the tools returned. Do not state a value you have not read.">>;
instruction(cot) ->
    <<"Reasoning: think the question through step by step before you answer, then give the answer briefly; "
      "show the steps only where they help the reader.">>;
instruction(reflexion) ->
    <<"Reasoning: this is a complex request. Work out a draft answer step by step; then check the draft against "
      "the facts and tool results you have, look for mistakes and gaps, and correct them before you answer.">>;
instruction(debate) ->
    <<"Reasoning: before you answer, consider the question from two different, well-argued points of view "
      "(for example the operator's and the maintainer's, or the cautious and the ambitious one); weigh them, "
      "then give one answer that says which view wins and why.">>.

%% -- the rules ---------------------------------------------------------------

intent(M) ->
    Rules = [
        {proof,     [<<"prove">>, <<"proof">>, <<"theorem">>, <<"lemma">>, <<"is it true that">>]},
        {code,      [<<"code">>, <<"function">>, <<"script">>, <<"erlang">>, <<"python">>, <<"compile">>, <<"bug">>,
                     <<"stack trace">>, <<"regex">>]},
        {action,    [<<"set ">>, <<"turn on">>, <<"turn off">>, <<"switch">>, <<"start ">>, <<"stop ">>, <<"open the">>,
                     <<"close the">>, <<"increase">>, <<"decrease">>, <<"reset">>, <<"restart">>]},
        {diagnosis, [<<"why ">>, <<"cause">>, <<"wrong">>, <<"fault">>, <<"alarm">>, <<"failing">>, <<"failed">>,
                     <<"error">>, <<"abnormal">>, <<"problem">>, <<"broken">>]},
        {creative,  [<<"write a">>, <<"draft">>, <<"poem">>, <<"story">>, <<"slogan">>, <<"name for">>, <<"ideas for">>,
                     <<"brainstorm">>]},
        {analysis,  [<<"compare">>, <<"analy">>, <<"trade-off">>, <<"tradeoff">>, <<"pros and cons">>, <<"evaluate">>,
                     <<"assess">>, <<"which is better">>, <<"should we">>, <<"recommend">>]},
        {status,    [<<"what is the">>, <<"what are the">>, <<"how much">>, <<"how many">>, <<"current">>, <<" now">>,
                     <<"status">>, <<"reading">>, <<"level">>, <<"pressure">>, <<"temperature">>, <<"value">>]},
        {howto,     [<<"how do i">>, <<"how to">>, <<"how can i">>, <<"steps to">>, <<"procedure for">>]},
        {explain,   [<<"what is a">>, <<"what does">>, <<"explain">>, <<"meaning of">>, <<"difference between">>,
                     <<"how does">>]}],
    case [I || {I, Ws} <- Rules, has_any(M, Ws)] of
        [I | _] -> I;
        [] -> chat
    end.

%% Complex: long, several questions or conditions; simple: one short question.
complexity(M) ->
    Words = length(string:lexemes(M, " \t\n")),
    Questions = length(binary:matches(M, <<"?">>)),
    Clauses = length([C || C <- [<<" and then ">>, <<" if ">>, <<" unless ">>, <<" while ">>, <<" because ">>,
                                <<" compare">>, <<" versus ">>, <<" vs ">>, <<"; ">>], binary:match(M, C) =/= nomatch]),
    if
        Words > 60; Questions >= 3; Clauses >= 3; Words > 30 andalso Clauses >= 2 -> complex;
        Words =< 12, Questions =< 1, Clauses =:= 0 -> simple;
        true -> medium
    end.

has_any(M, Ws) -> lists:any(fun(W) -> binary:match(M, W) =/= nomatch end, Ws).
