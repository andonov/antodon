# lean-check (github.com/quanterall/erlang-lean4, Apache-2.0) with its own HTTP front, for eagent's formal_check.
# Its base image is lean-check's own (Lean 4, the REPL, Mathlib), built first by ../up.sh:
#   docker build -t lean-check:239b850 "https://github.com/quanterall/erlang-lean4.git#239b8502588fa8e8ec8ea8f93af508ce8d8ed644:docker"
FROM lean-check:239b850
ARG REF=239b8502588fa8e8ec8ea8f93af508ce8d8ed644
RUN git clone -q https://github.com/quanterall/erlang-lean4 /src && cd /src && git checkout -q ${REF} \
 && mkdir -p /app/ebin && erlc -o /app/ebin src/*.erl && cp src/lean_check.app.src /app/ebin/lean_check.app \
 && rm -rf /src
EXPOSE 8530
# one worker (it holds Mathlib in memory); the HTTP front on 8530 with the token from a file
CMD ["erl", "-noshell", "-pa", "/app/ebin", "-eval", "application:load(lean_check), application:set_env(lean_check, workers, 1), application:set_env(lean_check, http, #{port => 8530, token_file => \"/run/secrets/lean_check_token\", bind_address => any}), {ok, _} = application:ensure_all_started(lean_check), io:format(\"lean-check: HTTP on 8530~n\")."]
