%% agent_logging.hrl
%% The standard logger macros (kernel's logger.hrl: ?LOG_DEBUG, ?LOG_INFO,
%% ?LOG_WARNING, ?LOG_ERROR, with the caller's mfa), plus ?LOG_SUCCESS (info).
%% Logs go through the default handler: JSON lines (eagent_log_formatter),
%% credentials filtered (secret_redact).
-ifndef(AGENT_LOGGING_HRL).
-define(AGENT_LOGGING_HRL, true).

-include_lib("kernel/include/logger.hrl").

-define(LOG_SUCCESS(Msg), ?LOG_INFO(Msg)).
-define(LOG_SUCCESS(Msg, Args), ?LOG_INFO(Msg, Args)).

-endif.
