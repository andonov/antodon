%% eagent_calc.erl — the agents' `calculate` tool: arithmetic done exactly
%% instead of in the model's head (planning across owners went wrong on it:
%% 6,000 parts at 218 an hour, kilograms with scrap, hours left to a service).
%%
%% Its own small parser; nothing is ever evaluated as code. Accepted:
%%   numbers (1, 2.5, 1e3; the decimal point is a dot), + - * / ^ %,
%%   unary minus, parentheses, and the functions
%%   min(a, b, ...), max(...), sum(...), round(x) or round(x, digits),
%%   floor(x), ceil(x), abs(x), sqrt(x).
%% `%` after a number is a percentage (50% = 0.5).
-module(eagent_calc).

-export([eval/1]).

-define(MAX_LEN, 500).
-define(MAX_DEPTH, 50).

-spec eval(binary() | string()) -> {ok, number()} | {error, binary()}.
eval(Expr) when is_list(Expr) -> eval(unicode:characters_to_binary(Expr));
eval(Expr) when is_binary(Expr), byte_size(Expr) > ?MAX_LEN ->
    {error, <<"expression too long (at most 500 characters)">>};
eval(Expr) when is_binary(Expr) ->
    try
        Tokens = tokens(binary_to_list(Expr), []),
        case expr(Tokens, 0) of
            {V, []} -> {ok, tidy(V)};
            {_, [T | _]} -> {error, iolist_to_binary(["unexpected ", show(T)])}
        end
    catch
        throw:{calc, Why} -> {error, Why};
        error:badarith -> {error, <<"arithmetic error (division by zero or overflow)">>}
    end;
eval(_) ->
    {error, <<"expression must be text">>}.

%% -- tokens ---------------------------------------------------------------------

tokens([], Acc) -> lists:reverse(Acc);
tokens([C | R], Acc) when C =:= $\s; C =:= $\t; C =:= $\n -> tokens(R, Acc);
tokens([C | _] = S, Acc) when (C >= $0 andalso C =< $9) orelse C =:= $. ->
    {N, R} = number(S),
    tokens(R, [{num, N} | Acc]);
tokens([C | _] = S, Acc) when C >= $a, C =< $z; C >= $A, C =< $Z ->
    {Name, R} = lists:splitwith(fun(X) -> (X >= $a andalso X =< $z) orelse (X >= $A andalso X =< $Z) end, S),
    tokens(R, [{name, string:lowercase(Name)} | Acc]);
tokens([C | R], Acc) when C =:= $+; C =:= $-; C =:= $*; C =:= $/; C =:= $^; C =:= $%;
                          C =:= $(; C =:= $); C =:= $, ->
    tokens(R, [C | Acc]);
tokens([C | _], _) ->
    throw({calc, iolist_to_binary(["unknown character: ", unicode:characters_to_binary([C])])}).

number(S) ->
    {Int, R1} = lists:splitwith(fun(X) -> X >= $0 andalso X =< $9 end, S),
    {Frac, R2} = case R1 of
        [$. | T] -> {F, T2} = lists:splitwith(fun(X) -> X >= $0 andalso X =< $9 end, T), {[$. | F], T2};
        _ -> {"", R1}
    end,
    {Exp, R3} = case R2 of
        [E | T3] when E =:= $e; E =:= $E ->
            case T3 of
                [Sg | T4] when Sg =:= $+; Sg =:= $- ->
                    {D, T5} = lists:splitwith(fun(X) -> X >= $0 andalso X =< $9 end, T4),
                    D =/= "" orelse throw({calc, <<"bad number">>}),
                    {[E, Sg | D], T5};
                _ ->
                    {D, T5} = lists:splitwith(fun(X) -> X >= $0 andalso X =< $9 end, T3),
                    D =/= "" orelse throw({calc, <<"bad number">>}),
                    {[E | D], T5}
            end;
        _ -> {"", R2}
    end,
    (Int =/= "" orelse length(Frac) > 1) orelse throw({calc, <<"bad number">>}),
    N = case Frac =:= "" andalso Exp =:= "" of
        true -> list_to_integer(Int);
        false -> list_to_float(normal(Int, Frac, Exp))
    end,
    {N, R3}.

%% list_to_float wants digits on both sides of the point and a point before e
normal(Int, Frac, Exp) ->
    I = case Int of "" -> "0"; _ -> Int end,
    F = case Frac of "" -> ".0"; "." -> ".0"; _ -> Frac end,
    I ++ F ++ Exp.

%% -- grammar: expr = term {(+|-) term}; term = power {(*|/) power};
%%    power = unary [^ power]; unary = -unary | +unary | postfix;
%%    postfix = primary [%]; primary = number | name ( args ) | ( expr )

expr(Ts, D) ->
    {V, R} = term(Ts, D),
    expr_rest(V, R, D).

expr_rest(V, [$+ | R], D) -> {W, R1} = term(R, D), expr_rest(V + W, R1, D);
expr_rest(V, [$- | R], D) -> {W, R1} = term(R, D), expr_rest(V - W, R1, D);
expr_rest(V, R, _) -> {V, R}.

term(Ts, D) ->
    {V, R} = power(Ts, D),
    term_rest(V, R, D).

term_rest(V, [$* | R], D) -> {W, R1} = power(R, D), term_rest(V * W, R1, D);
term_rest(V, [$/ | R], D) ->
    {W, R1} = power(R, D),
    W == 0 andalso throw({calc, <<"division by zero">>}),
    term_rest(V / W, R1, D);
term_rest(V, R, _) -> {V, R}.

power(Ts, D) ->
    {B, R} = unary(Ts, D),
    case R of
        [$^ | R1] ->
            {E, R2} = power(R1, D),
            {math:pow(B, E), R2};
        _ -> {B, R}
    end.

unary([$- | R], D) -> {V, R1} = unary(R, D), {-V, R1};
unary([$+ | R], D) -> unary(R, D);
unary(Ts, D) ->
    {V, R} = primary(Ts, D),
    case R of
        [$% | R1] -> {V / 100, R1};
        _ -> {V, R}
    end.

primary(_, D) when D > ?MAX_DEPTH -> throw({calc, <<"expression nested too deeply">>});
primary([{num, N} | R], _) -> {N, R};
primary([$( | R], D) ->
    case expr(R, D + 1) of
        {V, [$) | R1]} -> {V, R1};
        _ -> throw({calc, <<"missing )">>})
    end;
primary([{name, F}, $( | R], D) ->
    {Args, R1} = args(R, D + 1, []),
    {func(F, Args), R1};
primary([{name, F} | _], _) ->
    throw({calc, iolist_to_binary(["unknown name: ", F])});
primary([], _) -> throw({calc, <<"incomplete expression">>});
primary([T | _], _) -> throw({calc, iolist_to_binary(["unexpected ", show(T)])}).

args([$) | R], _, []) -> {[], R};
args(Ts, D, Acc) ->
    {V, R} = expr(Ts, D),
    case R of
        [$, | R1] -> args(R1, D, [V | Acc]);
        [$) | R1] -> {lists:reverse([V | Acc]), R1};
        _ -> throw({calc, <<"missing ) after the arguments">>})
    end.

func("min", [_ | _] = A) -> lists:min(A);
func("max", [_ | _] = A) -> lists:max(A);
func("sum", A) -> lists:sum(A);
func("abs", [X]) -> abs(X);
func("floor", [X]) -> floor(X);
func("ceil", [X]) -> ceil(X);
func("sqrt", [X]) when X >= 0 -> math:sqrt(X);
func("sqrt", [_]) -> throw({calc, <<"square root of a negative number">>});
func("round", [X]) -> round(X);
func("round", [X, Digits]) when is_integer(Digits), Digits >= 0, Digits =< 12 ->
    P = math:pow(10, Digits), round(X * P) / P;
func(F, A) ->
    throw({calc, iolist_to_binary(io_lib:format("~s takes other arguments (got ~b)", [F, length(A)]))}).

%% 6.0 -> 6; keep other floats, cut float noise (0.1+0.2)
tidy(V) when is_float(V) ->
    R = round(V),
    case abs(V - R) < 1.0e-9 andalso abs(V) < 1.0e15 of
        true -> R;
        false -> list_to_float(float_to_list(V, [{decimals, 10}, compact]))
    end;
tidy(V) -> V.

show({num, N}) -> io_lib:format("~p", [N]);
show({name, N}) -> N;
show(C) when is_integer(C) -> [C].
