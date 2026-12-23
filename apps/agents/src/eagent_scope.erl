%% eagent_scope.erl — which instances a list is about: all, one instance id,
%% or {prefix, P} (a client team's instances, e.g. its dashboard).
-module(eagent_scope).
-export([match/2]).

-spec match(all | binary() | {prefix, binary()}, binary() | term()) -> boolean().
match(all, _) -> true;
match({prefix, P}, I) when is_binary(I) -> byte_size(I) > byte_size(P) andalso binary:part(I, 0, byte_size(P)) =:= P;
match(Id, I) when is_binary(Id) -> Id =:= I;
match(_, _) -> false.
