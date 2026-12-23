%% learn_kb_index.erl
%%
%% Semantic index of learned rules (knowledge items) in the node's local
%% vector store: the agents app's vector_knowledge_store (vecstore, local
%% embeddings), domain "learn_knowledge". Used by learn_kstore
%% when the knowledge backend is `local`. Each entry is the item's text with
%% its id and instance tags as metadata; what is current (status, content)
%% always comes from the store, the index only ranks.
%%
%% Without the agents app in the node (or before its vector store runs) every
%% call answers {error, unavailable} and the store falls back to keyword
%% search.

-module(learn_kb_index).

-include("learn.hrl").

-export([available/0, index/1, search/2, search/3, reindex/1]).

-define(DOMAIN, <<"learn_knowledge">>).
-define(VKS, vector_knowledge_store).

-spec available() -> boolean().
available() ->
    code:ensure_loaded(?VKS) =:= {module, ?VKS} andalso whereis(?VKS) =/= undefined.

%% Index (or re-index) one item.
-spec index(#knowledge_item{}) -> ok | {error, term()}.
index(#knowledge_item{item_id = Id, content = C, applies_when = AW, tags = Tags}) ->
    case available() of
        false -> {error, unavailable};
        true ->
            Text = <<C/binary, "\nApplies when: ", AW/binary>>,
            try ?VKS:index_document(?DOMAIN, Id, Text, #{<<"item_id">> => Id, <<"tags">> => Tags})
            catch E:R -> {error, {E, R}}
            end
    end.

%% Item ids, best match first.
-spec search(binary(), pos_integer()) -> {ok, [binary()]} | {error, term()}.
search(Query, Limit) ->
    search(Query, Limit, #{}).

%% Opts: filter => fun((DocId, Meta) -> boolean()), applied inside the ranking.
-spec search(binary(), pos_integer(), map()) -> {ok, [binary()]} | {error, term()}.
search(Query, Limit, Opts) ->
    case available() of
        false -> {error, unavailable};
        true ->
            try ?VKS:search(?DOMAIN, Query, Limit, maps:with([filter], Opts)) of
                {ok, Hits} -> {ok, [Id || {_Score, Id, _Meta} <- Hits]};
                {error, _} = E -> E
            catch E:R -> {error, {E, R}}
            end
    end.

%% Index every item (after a restart with an empty or older index). Returns
%% how many were indexed.
-spec reindex([#knowledge_item{}]) -> non_neg_integer().
reindex(Items) ->
    length([ok || I <- Items, index(I) =:= ok]).
