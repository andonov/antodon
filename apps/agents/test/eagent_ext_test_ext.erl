-module(eagent_ext_test_ext).
-behaviour(eagent_ext).
-export([extension/0, run/2, valid/1, approved/1, approved/2, rejected/1, sign_in/1, wanted/1, broken/1]).

%% A domain of its own, for eagent_ext_tests: as Antodon's would register itself.
extension() ->
    #{tools => [{ext_echo, #{<<"name">> => <<"ext_echo">>, <<"description">> => <<"echoes">>,
                             <<"parameters">> => #{<<"type">> => <<"object">>, <<"properties">> => #{}}},
                 {?MODULE, run}, #{read_only => true}}],
      sign_in => {?MODULE, sign_in},
      v1_paths => [{<<"findings">>, <<"/api/ext/findings">>}],
      approval_kinds => [{<<"action">>, ?MODULE}],
      profile_sections => [{<<"firewall">>, {?MODULE, valid}, <<"a list of rules">>}],
      public_prefixes => [<<"/ext-public/">>],
      client_paths => [{[<<"api">>, <<"ext">>], [<<"GET">>]}],
      notify_filters => [{?MODULE, wanted}, {?MODULE, broken}],
      routes => [{"/ext/:x", cowboy_static, []}]}.

%% routine alerts are not worth a notification; a filter that fails says yes
wanted(#{data := #{key := <<"routine">>}}) -> false;
wanted(_) -> true.
broken(_) -> error(oops).

run(ext_echo, Args) -> {ok, Args}.
valid(V) -> is_list(V).
approved(A) -> {ok, #{done => A}}.
%% with the whole approval: who decided; an error in the domain's own words
approved(#{<<"block">> := <<"127.0.0.1">>}, _) -> {error, <<"lockout: 127.0.0.1 is loopback">>};
approved(A, #{decided_by := By}) -> {ok, #{action => A, by => By}}.
rejected(_) -> ok.

sign_in(_Req) -> <<"/auth/owner/">>.

