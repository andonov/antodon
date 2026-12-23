%% learn_kstore_injector.erl
%%
%% Knowledge injector over the learning store (learn_kstore).
%%
%% Search strategy:
%%   1. Pinned items   always injected first
%%   2. the best of the rest, ranked by the store (learn_kb_index in the node's vector store,
%%      a keyword scan when that is unavailable), with the filter inside the ranking: active
%%      items this instance may be offered, so other instances' items never take a place
%%      (they were ranked first and filtered after, until 20 December 2026)

%% Instances. inject/3 gets the run's environment: with an instance in it
%% (`profile`, as learn_profile_runner sets it), only items for that
%% instance are offered — items tagged "instance:<id>" (the engine tags what
%% it learns from an instance's runs) or untagged (general rules).

-module(learn_kstore_injector).
-behaviour(learn_injector).
-include("learn.hrl").

-export([inject/2, inject/3, for_instance/2]).
-ifdef(TEST).
-export([format_block/2]).
-endif.

-define(MAX_ITEMS, 10).

-spec inject(binary(), pid()) -> #injection_result{}.
inject(TaskInput, StorePid) ->
    inject(TaskInput, StorePid, #{}).

-spec inject(binary(), pid(), map()) -> #injection_result{}.
inject(TaskInput, StorePid, Env) ->
    Instance = case maps:get(profile, Env, undefined) of
        P when is_binary(P) -> P;
        _ -> undefined
    end,
    Mine = fun(Items) -> [I || I <- Items, for_instance(I, Instance)] end,
    %% 1. Pinned items always go in first
    Pinned    = Mine(safe(fun() -> learn_kstore:list_pinned(StorePid, <<"active">>) end, [])),
    PinnedIds = [I#knowledge_item.item_id || I <- Pinned],
    Remaining = max(0, ?MAX_ITEMS - length(Pinned)),

    %% 2. The best of the rest: the store ranks only active items this instance may be
    %% offered (the filter is inside the ranking, so other instances' items take no place);
    %% pinned ones are already in, so as many more are asked for and left out.
    Relevant = case Remaining > 0 of
        false -> [];
        true  ->
            Found = safe(fun() -> learn_kstore:query(StorePid, TaskInput, <<"active">>,
                                                     Remaining + length(PinnedIds), #{instance => Instance})
                         end, []),
            lists:sublist([I || I <- Found, not lists:member(I#knowledge_item.item_id, PinnedIds)], Remaining)
    end,

    case Pinned =:= [] andalso Relevant =:= [] of
        true  -> #injection_result{};
        false ->
            Text   = format_block(Pinned, Relevant),
            AllIds = PinnedIds ++ [I#knowledge_item.item_id || I <- Relevant],
            #injection_result{
                system_prompt_additions = Text,
                items_injected          = AllIds
            }
    end.

%% True if Item may be offered to Instance (undefined: a run of no instance,
%% which gets only untagged items).
-spec for_instance(#knowledge_item{}, binary() | undefined) -> boolean().
for_instance(#knowledge_item{tags = Tags}, Instance) ->
    case [T || <<"instance:", T/binary>> <- Tags] of
        []    -> true;
        Insts -> Instance =/= undefined andalso lists:member(Instance, Insts)
    end.

%% ---------------------------------------------------------------------------
%% Internal
%% ---------------------------------------------------------------------------




format_block([], []) -> <<>>;
format_block(Pinned, Relevant) ->
    P = case Pinned of
        [] -> [];
        _  -> [<<"=== CORE RULES ===\n\n">>,
               [fmt(I) || I <- Pinned],
               <<"=== END CORE RULES ===\n\n">>]
    end,
    R = case Relevant of
        [] -> [];
        _  -> [<<"=== RELEVANT KNOWLEDGE ===\n\n">>,
               [fmt_eff(I) || I <- Relevant],
               <<"=== END RELEVANT KNOWLEDGE ===">>]
    end,
    iolist_to_binary(P ++ R).

fmt(#knowledge_item{fix_type = FT, item_id = Id, content = C}) ->
    iolist_to_binary([
        "[", string:uppercase(atom_to_list(FT)), "] ",
        learn_utils:short_id(Id), "\n", C, "\n\n"]).

fmt_eff(#knowledge_item{fix_type = FT, item_id = Id, content = C,
                         effectiveness_rate = ER, times_injected = TI}) ->
    Eff = case TI > 0 of
        true  -> <<(integer_to_binary(round(ER * 100)))/binary, "%">>;   %% ~.0f is a badarg
        false -> <<"new">>
    end,
    iolist_to_binary([
        "[", string:uppercase(atom_to_list(FT)), "] ",
        learn_utils:short_id(Id), " (eff: ", Eff, ")\n", C, "\n\n"]).

safe(Fun, Default) ->
    try Fun() catch _:_ -> Default end.
