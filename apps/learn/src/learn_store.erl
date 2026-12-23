%% learn_store.erl
%%
%% Facade over learn_kstore. The SQLite-backed learn_store was
%% replaced by the mem0 store, but the engine, injectors, worker and eagents/
%% bridges still call learn_store:*. Every function here delegates 1:1.

-module(learn_store).

-export([
    start_link/0,
    start_link/1,
    store_knowledge/2, get_item/2, update_item/2,
    list_all/2, list_pinned/2,
    query/4, hybrid_query/4,
    update_effectiveness/3, deprecate/3,
    store_trace/2, get_trace/2, get_traces/2,
    get_unanalyzed_traces/3, mark_trace_analyzed/2, mark_trace_analyzed/3, store_trace_if/3,
    store_eval_case/2, list_eval_cases/2, count_eval_cases/1,
    store_eval_run/2, get_eval_run/2,
    count_by_status/1, count_traces/1,
    raw_exec/3, raw_query/3
]).

-define(M, learn_kstore).

start_link()                         -> ?M:start_link().
start_link(Opts)                     -> ?M:start_link(Opts).
store_knowledge(S, Item)             -> ?M:store_knowledge(S, Item).
get_item(S, Id)                      -> ?M:get_item(S, Id).
update_item(S, Item)                 -> ?M:update_item(S, Item).
list_all(S, Status)                  -> ?M:list_all(S, Status).
list_pinned(S, Status)               -> ?M:list_pinned(S, Status).
query(S, Q, Status, K)               -> ?M:query(S, Q, Status, K).
hybrid_query(S, Q, Status, K)        -> ?M:hybrid_query(S, Q, Status, K).
update_effectiveness(S, Id, Helped)  -> ?M:update_effectiveness(S, Id, Helped).
deprecate(S, Id, Reason)             -> ?M:deprecate(S, Id, Reason).
store_trace(S, Trace)                -> ?M:store_trace(S, Trace).
get_trace(S, Id)                     -> ?M:get_trace(S, Id).
get_traces(S, Opts)                  -> ?M:get_traces(S, Opts).
get_unanalyzed_traces(S, A, B)       -> ?M:get_unanalyzed_traces(S, A, B).
mark_trace_analyzed(S, Id)           -> ?M:mark_trace_analyzed(S, Id).
%% Only if its outcome is still Seen, the one the analysis read: an outcome
%% that came in meanwhile (a person's correction) leaves it for the next cycle.
mark_trace_analyzed(S, Id, Seen)     -> ?M:mark_trace_analyzed(S, Id, Seen).
%% Store Trace only if the stored one still has outcome Seen (what the writer
%% read): ok | changed. Two writers of one outcome (a person's verdict and a
%% signal) can no longer overwrite each other unseen.
store_trace_if(S, Trace, Seen)       -> ?M:store_trace_if(S, Trace, Seen).
store_eval_case(S, Case)             -> ?M:store_eval_case(S, Case).
list_eval_cases(S, Tags)             -> ?M:list_eval_cases(S, Tags).
count_eval_cases(S)                  -> ?M:count_eval_cases(S).
store_eval_run(S, Run)               -> ?M:store_eval_run(S, Run).
get_eval_run(S, Id)                  -> ?M:get_eval_run(S, Id).
count_by_status(S)                   -> ?M:count_by_status(S).
count_traces(S)                      -> ?M:count_traces(S).
raw_exec(S, Sql, Params)             -> ?M:raw_exec(S, Sql, Params).
raw_query(S, Sql, Params)            -> ?M:raw_query(S, Sql, Params).
