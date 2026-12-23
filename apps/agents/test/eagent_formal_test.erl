-module(eagent_formal_test).
-include_lib("eunit/include/eunit.hrl").
-include_lib("inets/include/httpd.hrl").

%% formal_check: verdicts summarised for the model, the tool off without a
%% checker, and a round trip to a fake lean-check (its HTTP front's protocol).

-export([do/1]).

summarize_test() ->
    V = eagent_formal:summarize(#{<<"status">> => <<"valid">>, <<"reason">> => <<"none">>, <<"elapsed_ms">> => 240,
                                  <<"theorems">> => [#{<<"name">> => <<"eagent_a">>, <<"axioms">> => []}]}),
    ?assertMatch(#{<<"verified">> := true, <<"theorems">> := [<<"eagent_a">>], <<"note">> := _}, V),
    ?assertNot(maps:is_key(<<"errors">>, V)),
    Long = binary:copy(<<"é"/utf8>>, 700),
    I = eagent_formal:summarize(#{<<"status">> => <<"invalid">>, <<"reason">> => <<"errors">>,
                                  <<"errors">> => [#{<<"line">> => N, <<"message">> => Long} || N <- lists:seq(1, 9)]}),
    ?assertMatch(#{<<"verified">> := false, <<"reason">> := <<"errors">>}, I),
    Es = maps:get(<<"errors">>, I),
    ?assertEqual(6, length(Es)),
    [#{<<"message">> := M} | _] = Es,
    ?assertEqual(603, string:length(M)),               %% 600 characters and "..."
    _ = json:encode(I),                                %% still valid UTF-8
    %% not UTF-8 at all: clipped by bytes, never a crash
    B = eagent_formal:summarize(#{<<"status">> => <<"invalid">>,
                                  <<"errors">> => [#{<<"message">> => binary:copy(<<233>>, 900)}]}),
    [#{<<"message">> := BM}] = maps:get(<<"errors">>, B),
    ?assert(byte_size(BM) =< 603),
    T = eagent_formal:summarize(#{<<"status">> => <<"timeout">>, <<"reason">> => <<"timeout">>}),
    ?assertMatch(#{<<"verified">> := false, <<"note">> := _}, T).

%% lean-check 0.2.0's richer verdicts: goals left, hints, statements, the proof found, a counterexample.
summarize_v2_test() ->
    I = eagent_formal:summarize(#{<<"status">> => <<"invalid">>, <<"reason">> => <<"errors">>,
                                  <<"errors">> => [#{<<"line">> => 3, <<"message">> => <<"linarith failed">>}],
                                  <<"goals">> => [#{<<"line">> => 3, <<"column">> => 2, <<"error">> => <<"linarith failed">>,
                                                    <<"goals">> => [<<"x : ℝ\nh : 2 ≤ x\n⊢ 2 * x ≤ x ^ 2"/utf8>>]}],
                                  <<"hints">> => [#{<<"line">> => 1, <<"found">> => <<"∑ i in"/utf8>>, <<"use">> => <<"∑ i ∈"/utf8>>,
                                                    <<"why">> => <<"Mathlib">>}],
                                  <<"theorems">> => [#{<<"name">> => <<"t">>, <<"statement">> => <<"∀ (x : ℝ), 2 ≤ x → 2 * x ≤ x ^ 2"/utf8>>}]}),
    ?assertMatch(#{<<"goals_left">> := [#{<<"line">> := 3, <<"goals">> := [_]}],
                   <<"hints">> := [#{<<"use">> := _}],
                   <<"statements">> := [#{<<"name">> := <<"t">>}]}, I),
    _ = json:encode(I),
    P = eagent_formal:summarize(#{<<"status">> => <<"valid">>, <<"proof">> => <<"by exact Nat.even_mul_succ_self n">>,
                                  <<"theorems">> => [#{<<"name">> => <<"t">>, <<"axioms">> => []}]}),
    ?assertMatch(#{<<"verified">> := true, <<"proof">> := <<"by exact", _/binary>>}, P),
    ?assertNot(maps:is_key(<<"goals_left">>, P)),
    C = eagent_formal:summarize(#{<<"status">> => <<"invalid">>, <<"reason">> => <<"no_proof_found">>,
                                  <<"counterexample">> => <<"n := 2">>}),
    ?assertMatch(#{<<"verified">> := false, <<"counterexample">> := <<"n := 2">>}, C).

%% What the model sends as a statement, made what /prove expects.
statement_kind_test() ->
    ?assertEqual(theorem, eagent_formal:statement_kind(<<"theorem t : (6000 : ℚ) / 250 = 24"/utf8>>)),
    ?assertEqual(theorem, eagent_formal:statement_kind(<<"  lemma t2 (q : ℚ) : q = q"/utf8>>)),
    ?assertEqual(bare, eagent_formal:statement_kind(<<"(6000 : ℚ) / 250 = 24"/utf8>>)),
    ?assertEqual(with_proof, eagent_formal:statement_kind(<<"theorem b : (6000 : ℚ) / 250 = 24 := by norm_num"/utf8>>)).

%% The statement of a one-theorem source, for the proof search; none when it defines things.
single_statement_test() ->
    ?assertEqual({ok, <<"theorem e (n : ℕ) : Even (n * (n + 1))"/utf8>>},
                 eagent_formal:single_statement(<<"theorem e (n : ℕ) : Even (n * (n + 1)) := by\n  linarith"/utf8>>)),
    ?assertEqual({ok, <<"lemma l : 2 + 2 = 4">>}, eagent_formal:single_statement(<<"  lemma l : 2 + 2 = 4 := by simp">>)),
    ?assertEqual(none, eagent_formal:single_statement(<<"def d (n : ℕ) := 2 * n\ntheorem t : d 1 = 2 := rfl"/utf8>>)),
    ?assertEqual(none, eagent_formal:single_statement(<<"theorem a : 1 = 1 := rfl\ntheorem b : 2 = 2 := rfl">>)),
    ?assertEqual(none, eagent_formal:single_statement(<<"theorem a : 1 = 1">>)).

unconfigured_test() ->
    os:unsetenv("LEAN_CHECK_URL"),
    ?assertNot(eagent_formal:configured()),
    ?assertMatch({error, _}, eagent_formal:tool(#{<<"source">> => <<"theorem eagent_t : 1 = 1 := rfl">>})),
    ?assertMatch({error, _}, eagent_formal:tool(#{})),
    ?assertMatch({error, _}, eagent_formal:tool(#{<<"source">> => binary:copy(<<"x">>, 70000)})).

round_trip_test_() ->
    {setup,
     fun() ->
             {ok, _} = application:ensure_all_started(inets),
             Tok = filename:join("/tmp", "eagent_formal_tok_" ++ integer_to_list(erlang:unique_integer([positive]))),
             ok = file:write_file(Tok, <<"secret-token-for-the-test-0123456789\n">>),
             {ok, Pid} = inets:start(httpd, [{port, 0}, {bind_address, {127, 0, 0, 1}}, {server_name, "t"},
                                             {server_root, "/tmp"}, {document_root, "/tmp"}, {modules, [?MODULE]}]),
             [{port, Port}] = httpd:info(Pid, [port]),
             os:putenv("LEAN_CHECK_URL", "http://127.0.0.1:" ++ integer_to_list(Port) ++ "/"),
             os:putenv("LEAN_CHECK_TOKEN_FILE", Tok),
             {Pid, Tok}
     end,
     fun({Pid, Tok}) ->
             inets:stop(httpd, Pid), file:delete(Tok),
             os:unsetenv("LEAN_CHECK_URL"), os:unsetenv("LEAN_CHECK_TOKEN_FILE")
     end,
     fun(_) ->
             [?_assert(eagent_formal:configured()),
              ?_assertMatch({ok, #{<<"verified">> := true, <<"theorems">> := [<<"eagent_ok">>]}},
                            eagent_formal:tool(#{<<"source">> => <<"theorem eagent_ok : 1 = 1 := rfl">>})),
              ?_assertMatch({ok, #{<<"verified">> := false, <<"errors">> := [#{<<"line">> := 1}]}},
                            eagent_formal:tool(#{<<"source">> => <<"theorem eagent_bad : 1 = 2 := rfl">>,
                                                 <<"theorems">> => [<<"eagent_bad">>]})),
              %% statement only: /prove, the proof it found
              ?_assertMatch({ok, #{<<"verified">> := true, <<"proof">> := <<"by norm_num">>}},
                            eagent_formal:tool(#{<<"statement">> => <<"theorem eagent_p : 2 + 2 = 4">>})),
              ?_assertMatch({ok, #{<<"verified">> := false, <<"counterexample">> := <<"n := 2">>}},
                            eagent_formal:tool(#{<<"statement">> => <<"theorem eagent_q (n : ℕ) : n * n ≠ 4"/utf8>>,
                                                 <<"lemmas">> => [<<"x">>]})),
              %% a bare proposition is made a theorem; one with its proof goes to /check
              ?_assertMatch({ok, #{<<"verified">> := true, <<"proof">> := <<"by norm_num">>}},
                            eagent_formal:tool(#{<<"statement">> => <<"2 + 2 = 4">>})),
              ?_assertMatch({ok, #{<<"verified">> := true, <<"theorems">> := [<<"eagent_wp">>]}},
                            eagent_formal:tool(#{<<"statement">> => <<"theorem eagent_wp : 1 = 1 := rfl">>})),
              %% the model's proof refused: the proof search gets its statement, and its proof stands
              ?_assertMatch({ok, #{<<"verified">> := true, <<"proof">> := <<"by norm_num">>, <<"note">> := _}},
                            eagent_formal:tool(#{<<"source">> => <<"theorem eagent_fb : 2 + 2 = 4 := by bogus_tactic">>})),
              %% the token from the environment, no file at all
              ?_test(begin
                         os:putenv("LEAN_CHECK_TOKEN", "secret-token-for-the-test-0123456789"),
                         os:putenv("LEAN_CHECK_TOKEN_FILE", "/nonexistent/token"),
                         ?assertMatch({ok, #{<<"verified">> := true}},
                                      eagent_formal:tool(#{<<"source">> => <<"theorem eagent_env : 1 = 1 := rfl">>})),
                         os:unsetenv("LEAN_CHECK_TOKEN")
                     end)]
     end}.

%% The fake checker: the token, then valid unless the source says 1 = 2.
do(#mod{method = "POST", request_uri = "/prove", parsed_header = H, entity_body = Body}) ->
    "Bearer secret-token-for-the-test-0123456789" = proplists:get_value("authorization", H, ""),
    In = json:decode(list_to_binary(Body)),
    180000 = maps:get(<<"timeout">>, In),
    true = maps:get(<<"counterexample">>, In),
    St = maps:get(<<"statement">>, In),
    true = binary:match(St, <<"theorem">>) =/= nomatch,          %% always a theorem by now
    Out = case {binary:match(St, <<"≠"/utf8>>), binary:match(St, <<"1 = 2">>)} of
              {nomatch, {_, _}} -> #{status => invalid, reason => no_proof_found, elapsed_ms => 5};   %% false: no proof
              {nomatch, nomatch} -> #{status => valid, reason => none, proof => <<"by norm_num">>, elapsed_ms => 5,
                                      theorems => [#{name => <<"eagent_p">>, axioms => []}]};
              _ -> #{status => invalid, reason => no_proof_found, counterexample => <<"n := 2">>, elapsed_ms => 5}
          end,
    J = iolist_to_binary(json:encode(Out)),
    {proceed, [{response, {response, [{code, 200}, {content_type, "application/json"},
                                      {content_length, integer_to_list(byte_size(J))}], binary_to_list(J)}}]};
do(#mod{method = "POST", request_uri = "/check", parsed_header = H, entity_body = Body}) ->
    Auth = proplists:get_value("authorization", H, ""),
    {Code, Out} =
        case Auth of
            "Bearer secret-token-for-the-test-0123456789" ->
                In = json:decode(list_to_binary(Body)),
                Src = maps:get(<<"source">>, In),
                120000 = maps:get(<<"timeout">>, In),
                Name = hd(binary:split(lists:last(binary:split(Src, <<"theorem ">>)), <<" ">>)),
                case binary:match(Src, [<<"1 = 2">>, <<"bogus_tactic">>]) of
                    nomatch -> {200, #{status => valid, reason => none, errors => [], elapsed_ms => 5,
                                       theorems => [#{name => Name, axioms => []}]}};
                    _ -> {200, #{status => invalid, reason => errors, elapsed_ms => 5,
                                 theorems => [#{name => Name, axioms => []}],
                                 errors => [#{line => 1, column => 30, message => <<"type mismatch">>}]}}
                end;
            _ -> {401, #{error => <<"a bearer token is needed">>}}
        end,
    J = iolist_to_binary(json:encode(Out)),
    {proceed, [{response, {response, [{code, Code}, {content_type, "application/json"},
                                      {content_length, integer_to_list(byte_size(J))}], binary_to_list(J)}}]};
do(_) ->
    {proceed, [{response, {404, "no"}}]}.

%% what the model reads about the tool is valid UTF-8, with Lean's symbols
%% intact: written without /utf8, "ℕ" became the single byte 16#15
schema_text_is_utf8_test() ->
    #{<<"description">> := D} = eagent_formal:tool_schema(),
    ?assert(is_binary(unicode:characters_to_binary(D))),
    [?assertNotEqual(nomatch, binary:match(D, S)) || S <- [<<"ℕ"/utf8>>, <<"ℝ"/utf8>>, <<"≤"/utf8>>, <<"∑"/utf8>>]].
