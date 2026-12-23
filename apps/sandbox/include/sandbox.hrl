%%% sandbox.hrl — a sandbox as sandbox_manager keeps it.

-ifndef(SANDBOX_HRL).
-define(SANDBOX_HRL, true).

-type sandbox_state() :: ready | running | done | error.

-record(sandbox, {
    id              :: binary(),
    agent_id        :: binary() | undefined,
    lang            :: atom(),
    work            :: string() | undefined,    %% work directory on the host; gone after a one-shot run
    state           :: sandbox_state(),
    persistent = false :: boolean(),
    resource_limits = #{} :: map(),
    created_at      :: integer(),
    started_at      :: integer() | undefined,
    finished_at     :: integer() | undefined,
    exit_code       :: integer() | null | undefined,
    last_exit       :: term(),
    stdout = <<>>   :: binary(),
    stderr = <<>>   :: binary()
}).

-endif.
