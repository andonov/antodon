## What
The tank module (src/tank.erl) can compute the time to fill a tank. Add the time to drain it:

    drain_time(Litres, Outflow, Inflow) -> minutes

the minutes until a tank holding Litres (litres) is empty when Outflow litres per minute leave it and Inflow litres
per minute enter it at the same time. The tank drains only when Outflow > Inflow: otherwise the function returns the
atom never. Litres must be >= 0, and both flows >= 0; anything else is a function_clause error, like fill_time/2.

Export it, give it a -spec and a comment in the style of the module's other functions.

## Acceptance
eunit tests in test/tank_test.erl:
- drain_time(1000, 100, 0) =:= 10.0
- drain_time(1000, 150, 50) =:= 10.0
- drain_time(1000, 50, 50) =:= never, and drain_time(1000, 20, 50) =:= never
- drain_time(0, 10, 0) =:= 0.0
- drain_time(-1, 10, 0) and drain_time(100, -5, 0) raise function_clause
All tests pass with rebar3 eunit; the existing tests still pass.
