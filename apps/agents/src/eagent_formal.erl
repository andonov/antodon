%% eagent_formal.erl
%% Formal verification for eagent's reasoning: the formal_check tool.
%%
%% The model states a step of its reasoning as a Lean 4 theorem (Mathlib
%% available) with a proof; lean-check (github.com/quanterall/erlang-lean4,
%% behind its own HTTP front, e.g. on another machine) checks it with
%% Lean's kernel. The verdict goes back to the model: valid, or Lean's
%% errors and goals, to revise the statement or the proof and check again
%% within its tool rounds.
%%
%% valid means Lean proved that statement, from Lean's standard axioms. It
%% says nothing about whether the statement says what the model meant: the
%% tool's answer asks the model to quote the statement in its answer, so a
%% person can read what was proved.
%%
%% Configured by the node's environment, off without it:
%%   LEAN_CHECK_URL         e.g. http://10.0.0.2:8530 (local addresses only
%%                          in local-only mode, outbound_policy)
%%   LEAN_CHECK_TOKEN       the bearer token (at least 32 characters), else
%%   LEAN_CHECK_TOKEN_FILE  a file holding it (default
%%                          /run/secrets/lean_check_token)
-module(eagent_formal).

-export([configured/0, tool/1, tool_schema/0]).
-ifdef(TEST).
-export([summarize/1, statement_kind/1, single_statement/1]).
-endif.

-include_lib("kernel/include/logger.hrl").

-define(TIMEOUT_MS, 120000).
-define(PROVE_TIMEOUT_MS, 180000).        %% lean-check's advice when exact? is among the tactics
%% lean-check's own notes on current notation (lean_check:syntax_notes/0, 0.2.0): the model's Lean is older
-define(NOTES, <<"Lean 4 (v4.36.0) and Mathlib (v4.36.0) notation: theorem name (x : ℝ) (h : 0 ≤ x) : statement := by "
                 "tactics (no begin/end); fun x => e (not λ x, e); ∑ i ∈ Finset.range (n + 1), f i (∈, not in); names "
                 "capitalised: Nat.succ, Real.sqrt, Finset.sum_range_succ (not nat., real.); intro x (not assume); "
                 "obtain ⟨a, b⟩ := h (not cases h with a b); focus a goal with ·; induction n with | zero => tac | "
                 "succ k ih => tac; types (2 : ℝ), (n : ℕ); ℕ subtraction truncates at 0; Even n, Odd n, |x|, x⁻¹, "
                 "Real.sqrt x, x ^ 2."/utf8>>).
-define(MAX_SOURCE, 64 * 1024).
-define(MAX_ERRORS, 6).

configured() ->
    url() =/= undefined.

url() ->
    case os:getenv("LEAN_CHECK_URL") of
        false -> undefined;
        "" -> undefined;
        U -> string:trim(U, trailing, "/")
    end.

token() ->
    case os:getenv("LEAN_CHECK_TOKEN") of
        T when is_list(T), length(T) >= 32 -> {ok, list_to_binary(string:trim(T))};
        _ -> token_file()
    end.

token_file() ->
    File = os:getenv("LEAN_CHECK_TOKEN_FILE", "/run/secrets/lean_check_token"),
    case file:read_file(File) of
        {ok, T} -> {ok, string:trim(T)};
        {error, Why} -> {error, {token_file, Why}}
    end.

tool_schema() ->
    #{<<"name">> => <<"formal_check">>,
      <<"description">> =>
          <<"Prove a step of your reasoning with Lean 4 (Mathlib is imported; do not write import lines). Either "
            "give source: one or more theorems with their proofs, e.g. theorem flow_ok (q : ℝ) (h : 0 ≤ q) (h2 : "
            "q ≤ 40) : q / 40 ≤ 1 := by rw [div_le_one (by norm_num)]; exact h2; or give statement: one theorem "
            "WITHOUT a proof (theorem t (n : ℕ) : Even (n * (n + 1))), and the checker tries the usual tactics "
            "itself (norm_num, simp, ring, linarith, nlinarith, positivity, omega, decide, exact?) and looks for a "
            "counterexample if none works; add lemmas (hint terms such as sq_nonneg (x - 3)) when a square or a "
            "known fact is the key. Start with statement: it is often enough. The answer is valid (Lean proved "
            "exactly that statement; for statement, with the proof it found) or invalid with Lean's errors, the "
            "goals left open where the proof failed, and hints on outdated syntax: fix the statement or the proof "
            "and check again. Quote a proved statement in your answer; never claim a step is proved unless this "
            "tool said valid. "/utf8, ?NOTES/binary>>,
      <<"parameters">> =>
          #{<<"type">> => <<"object">>,
            <<"properties">> =>
                #{<<"source">> => #{<<"type">> => <<"string">>,
                                    <<"description">> => <<"Lean 4 source: theorems with their proofs">>},
                  <<"statement">> => #{<<"type">> => <<"string">>,
                                       <<"description">> => <<"One theorem without a proof: the checker searches one">>},
                  <<"lemmas">> => #{<<"type">> => <<"array">>, <<"items">> => #{<<"type">> => <<"string">>},
                                    <<"description">> => <<"With statement: hint terms, e.g. sq_nonneg (x - 3)">>},
                  <<"theorems">> => #{<<"type">> => <<"array">>, <<"items">> => #{<<"type">> => <<"string">>},
                                      <<"description">> => <<"With source: the theorems to check (default: all)">>}}}}.

tool(#{<<"statement">> := St0} = A) when is_binary(St0), St0 =/= <<>>, byte_size(St0) =< ?MAX_SOURCE,
                                         not is_map_key(<<"source">>, A) ->
    %% the model's statements, made what /prove expects (examples/formal-check on 0.2.0, 2026-11-27):
    %% one with its proof (14 times "statement_has_proof") is checked as source; a bare proposition
    %% (32 times "no_proof_found" in a millisecond: nothing parsed as a theorem) becomes a theorem
    case statement_kind(St0) of
        with_proof -> tool(maps:remove(<<"statement">>, A#{<<"source">> => St0}));
        Kind ->
            St = case Kind of theorem -> St0; bare -> <<"theorem eagent_claim : ", (string:trim(St0))/binary>> end,
            with_checker(fun(Url, Token) -> request(Url ++ "/prove", Token, prove_body(A#{<<"statement">> => St}),
                                                    ?PROVE_TIMEOUT_MS) end)
    end;
tool(#{<<"source">> := Src} = A) when is_binary(Src), Src =/= <<>>, byte_size(Src) =< ?MAX_SOURCE ->
    with_checker(fun(Url, Token) -> check_or_prove(Url, Token, A) end);
tool(#{<<"source">> := Src}) when is_binary(Src), byte_size(Src) > ?MAX_SOURCE ->
    {error, <<"formal_check: the source is longer than 64 KB">>};
tool(_) ->
    {error, <<"formal_check needs {\"statement\": \"theorem t ... : P\"} or {\"source\": \"theorem ... := by ...\"}">>}.

%% theorem: "theorem/lemma name ... : P" without a proof; with_proof: it has := ; bare: just P.
statement_kind(St) ->
    T = string:trim(St),
    HasDecl = re:run(T, "^(theorem|lemma|example)\\b", [{capture, none}, unicode]) =:= match,
    case binary:match(T, <<":=">>) of
        nomatch when HasDecl -> theorem;
        nomatch -> bare;
        _ -> with_proof
    end.

with_checker(Fun) ->
    case {url(), token()} of
        {undefined, _} -> {error, <<"formal_check is not configured on this node">>};
        {_, {error, Why}} -> {error, iolist_to_binary(io_lib:format("formal_check: ~0p", [Why]))};
        {Url, {ok, Token}} ->
            case outbound_policy:check_url(Url ++ "/check") of
                ok -> Fun(Url, Token);
                {error, Why} -> {error, iolist_to_binary(io_lib:format("formal_check: ~0p", [Why]))}
            end
    end.

%% timeout is lean-check 0.2.0's name; timeout_ms the earlier front's (FVLLMP's, until it is replaced)
check_body(A) ->
    In = #{<<"source">> => maps:get(<<"source">>, A), <<"timeout">> => ?TIMEOUT_MS, <<"timeout_ms">> => ?TIMEOUT_MS},
    case maps:get(<<"theorems">>, A, null) of
        Ts when is_list(Ts), Ts =/= [] -> In#{<<"theorems">> => [T || T <- Ts, is_binary(T)]};
        _ -> In
    end.

prove_body(A) ->
    In = #{<<"statement">> => maps:get(<<"statement">>, A), <<"timeout">> => ?PROVE_TIMEOUT_MS,
           <<"counterexample">> => true},
    case maps:get(<<"lemmas">>, A, null) of
        Ls when is_list(Ls), Ls =/= [] -> In#{<<"lemmas">> => [L || L <- Ls, is_binary(L)]};
        _ -> In
    end.

%% The model's own proof first. If Lean refuses it and the source is one
%% theorem without definitions, lean-check's proof search gets the statement
%% too: in production the model wrote six failing proofs of "n(n+1) is even",
%% which the search proves in 2 s by exact? (2026-11-27).
check_or_prove(Url, Token, A) ->
    case request_raw(Url ++ "/check", Token, check_body(A), ?TIMEOUT_MS) of
        {ok, #{<<"status">> := <<"invalid">>, <<"reason">> := R} = V} when R =:= <<"errors">>; R =:= <<"sorry">> ->
            case single_statement(maps:get(<<"source">>, A)) of
                {ok, St} ->
                    case request_raw(Url ++ "/prove", Token, prove_body(#{<<"statement">> => St}), ?PROVE_TIMEOUT_MS) of
                        {ok, #{<<"status">> := <<"valid">>} = P} ->
                            {ok, (summarize(P))#{<<"note">> =>
                                <<"Your proof was refused, but lean-check found a proof of the same statement itself "
                                  "(see proof). Lean proved exactly this statement (standard axioms only); quote it in "
                                  "your answer.">>}};
                        {ok, #{<<"counterexample">> := C}} when is_binary(C) ->
                            {ok, (summarize(V))#{<<"counterexample">> => C,
                                                 <<"note">> => <<"Not proved, and lean-check found a counterexample: "
                                                                 "the statement is false as written.">>}};
                        _ -> {ok, summarize(V)}
                    end;
                none -> {ok, summarize(V)}
            end;
        {ok, V} -> {ok, summarize(V)};
        {error, _} = E -> E
    end.

%% The statement of a source that is exactly one theorem (or lemma) and no
%% definitions: the text from its keyword to its :=, which /prove takes.
single_statement(Src) ->
    Defs = re:run(Src, "(?m)^\\s*(def|inductive|structure|instance|class|abbrev|noncomputable|namespace|section|"
                       "variable|axiom|opaque)\\b", [{capture, none}, unicode]),
    Thms = case re:run(Src, "(?m)^\\s*(theorem|lemma)\\b", [global, {capture, first, index}, unicode]) of
               {match, Ms} -> Ms;
               nomatch -> []
           end,
    case {Defs, Thms} of
        {nomatch, [[{Start, _}]]} ->
            Rest = binary:part(Src, Start, byte_size(Src) - Start),
            case binary:match(Rest, <<":=">>) of
                {Pos, _} -> {ok, string:trim(binary:part(Rest, 0, Pos))};
                nomatch -> none
            end;
        _ -> none
    end.

request(Url, Token, In, Timeout) ->
    case request_raw(Url, Token, In, Timeout) of
        {ok, V} -> {ok, summarize(V)};
        {error, _} = E -> E
    end.

request_raw(Url, Token, In, Timeout) ->
    Req = {Url, [{"authorization", "Bearer " ++ binary_to_list(Token)}], "application/json",
           iolist_to_binary(json:encode(In))},
    case httpc:request(post, Req, [{timeout, Timeout + 20000}, {connect_timeout, 5000}],
                       [{body_format, binary}]) of
        {ok, {{_, 200, _}, _, Body}} ->
            case catch json:decode(Body) of
                #{<<"status">> := St} = V ->
                    %% the reason may be an object in 0.2.0 ({"forbidden": "#eval"}): printed as a term
                    ?LOG_INFO("[FORMAL] ~ts ~ts in ~p ms (~ts) via ~ts",
                              [St, reason_text(maps:get(<<"reason">>, V, <<>>)), maps:get(<<"elapsed_ms">>, V, 0),
                               lists:join(", ", [maps:get(<<"name">>, T, <<>>) || T <- maps:get(<<"theorems">>, V, [])]),
                               lists:last(string:split(Url, "/", all))]),
                    {ok, V};
                _ -> {error, <<"formal_check: the checker's answer was not a verdict">>}
            end;
        {ok, {{_, Code, _}, _, _}} ->
            {error, iolist_to_binary(io_lib:format("formal_check: the checker answered HTTP ~b", [Code]))};
        {error, Why} ->
            {error, iolist_to_binary(io_lib:format("formal_check: the checker is not reachable (~0p)", [Why]))}
    end.

reason_text(R) when is_binary(R) -> R;
reason_text(R) -> unicode:characters_to_binary(io_lib:format("~0tp", [R])).

%% What the model needs: the verdict, Lean's first errors, and what to do.
summarize(#{<<"status">> := Status} = V) ->
    Errors = [#{<<"line">> => maps:get(<<"line">>, E, 0),
                <<"message">> => clip(maps:get(<<"message">>, E, <<>>), 600)}
              || E <- lists:sublist(maps:get(<<"errors">>, V, []), ?MAX_ERRORS)],
    Base0 = #{<<"status">> => Status,
              <<"verified">> => Status =:= <<"valid">>,
              <<"theorems">> => [maps:get(<<"name">>, T, <<>>) || T <- maps:get(<<"theorems">>, V, [])],
              <<"elapsed_ms">> => maps:get(<<"elapsed_ms">>, V, 0)},
    %% lean-check 0.2.0: each theorem as Lean understood it, the proof prove/2 found, a counterexample
    Statements = [#{<<"name">> => maps:get(<<"name">>, T, <<>>), <<"statement">> => S}
                  || T <- maps:get(<<"theorems">>, V, []), S <- [maps:get(<<"statement">>, T, null)], is_binary(S)],
    Base = maps:merge(Base0, maps:filter(fun(_, X) -> X =/= null andalso X =/= [] end,
                                         #{<<"statements">> => Statements,
                                           <<"proof">> => maps:get(<<"proof">>, V, null),
                                           <<"counterexample">> => maps:get(<<"counterexample">>, V, null)})),
    case Status of
        <<"valid">> ->
            Base#{<<"note">> => <<"Lean proved exactly these statements (standard axioms only). Quote the "
                                  "statement in your answer: the proof does not show that it says what you "
                                  "meant.">>};
        <<"invalid">> ->
            Goals = [#{<<"line">> => maps:get(<<"line">>, G, 0), <<"error">> => clip(maps:get(<<"error">>, G, <<>>), 300),
                       <<"goals">> => [clip(X, 800) || X <- lists:sublist(maps:get(<<"goals">>, G, []), 3)]}
                     || G <- lists:sublist(maps:get(<<"goals">>, V, []), 4)],
            Hints = [maps:with([<<"line">>, <<"found">>, <<"use">>], H) || H <- maps:get(<<"hints">>, V, [])],
            maps:merge(Base#{<<"reason">> => maps:get(<<"reason">>, V, <<>>), <<"errors">> => Errors,
                  <<"note">> => <<"Not proved. Fix the statement or the proof from Lean's messages, the goals left "
                                  "open and the hints, and check again; if it cannot be proved, do not assert it.">>},
                       maps:filter(fun(_, X) -> X =/= [] end, #{<<"goals_left">> => Goals, <<"hints">> => Hints}));
        _ ->
            Base#{<<"reason">> => maps:get(<<"reason">>, V, <<>>),
                  <<"note">> => <<"No verdict (the checker timed out or is busy): the step is not verified.">>}
    end.

clip(B, N) when is_binary(B) ->
    case catch string:length(B) of
        L when is_integer(L), L > N -> <<(unicode:characters_to_binary(string:slice(B, 0, N)))/binary, "...">>;
        L when is_integer(L) -> B;
        _ when byte_size(B) > N -> <<(binary:part(B, 0, N))/binary, "...">>;   %% not UTF-8
        _ -> B
    end;
clip(_, _) -> <<>>.
