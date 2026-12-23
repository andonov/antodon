-module(eagent_averato_tools).
-export([schemas/0, tool/2, valid_targets/1]).

-define(MAX_TEXT, 4000).

%% The agent network's tool for eAgent instances (the Averato network as an extension:
%% eagent_ext_averato), moved out of eAgent's core (eagent_owner_tools), and the profile's
%% section that lists whom it may ask (a2a_targets, out of device_profiles):
%%   call_agent        ask another member of the agent network (formats v0.2
%%                     §4), only one its owner listed in the profile's
%%                     a2a_targets: [{name, id, url}]; the answer counts only
%%                     with the target's signed receipt (eagent_a2a_call)

schemas() ->
    Str = #{<<"type">> => <<"string">>},
    S = fun(Name, Desc, Props, Req) ->
            #{<<"name">> => Name, <<"description">> => Desc,
              <<"parameters">> => #{<<"type">> => <<"object">>, <<"properties">> => Props, <<"required">> => Req}}
        end,
    #{
      call_agent => S(<<"call_agent">>,
        <<"Ask another agent of the agent network a question and get its answer. Only the agents your owner listed "
          "for you (by name); the answer comes with that agent's signed receipt. Use it for what that agent knows "
          "and you don't.">>,
        #{<<"agent">> => Str#{<<"description">> => <<"The name of one of your listed agents">>},
          <<"question">> => Str}, [<<"agent">>, <<"question">>])
    }.

%% For the instance whose agent calls it (as the core's owner tools).
tool(Name, Args) ->
    case get(eagent_agent_id) of
        <<"profile-", Id/binary>> ->
            case device_profiles:get_profile(Id) of
                {ok, P} -> run(Name, Args, Id, P);
                _ -> {error, <<"this instance has no profile">>}
            end;
        _ -> {error, iolist_to_binary([atom_to_list(Name), " is only for eAgent instances"])}
    end.

run(call_agent, A, Id, P) ->
    Name = text(<<"agent">>, A, 80),
    Q = text(<<"question">>, A, ?MAX_TEXT),
    Targets = [T || #{<<"id">> := _, <<"url">> := _} = T <- maybe_list(maps:get(<<"a2a_targets">>, P, []))],
    case [T || T <- Targets, string:lowercase(maps:get(<<"name">>, T, <<>>)) =:= string:lowercase(Name)] of
        [] -> {error, iolist_to_binary(["no listed agent named ", Name, "; listed: ",
                                        lists:join(<<", ">>, [maps:get(<<"name">>, T, <<"?">>) || T <- Targets])])};
        [#{<<"id">> := TId, <<"url">> := Url} | _] when Q =/= <<>> ->
            case catch eagent_a2a_call:call(Id, #{id => TId, url => Url}, Q, #{}) of
                {ok, #{answer := Ans}} -> {ok, #{<<"agent">> => Name, <<"answer">> => Ans, <<"receipt">> => <<"checked">>}};
                {error, Why} -> {error, iolist_to_binary(io_lib:format("~s couldn't be asked: ~0p", [Name, Why]))};
                Other -> {error, iolist_to_binary(io_lib:format("~0p", [Other]))}
            end;
        _ -> {error, <<"a question is needed">>}
    end.

%% The profile's a2a_targets: at most 20 {name, id: did:fvllmp:<64 hex>, url}.
valid_targets(L) when is_list(L), length(L) =< 20 ->
    lists:all(fun(#{<<"name">> := N, <<"id">> := I, <<"url">> := U}) when is_binary(N), is_binary(I), is_binary(U) ->
                      byte_size(N) >= 1 andalso byte_size(N) =< 80
                          andalso re:run(I, <<"^did:fvllmp:[0-9a-f]{64}$">>) =/= nomatch
                          andalso re:run(U, <<"^https?://[^\\s]{1,300}$">>) =/= nomatch;
                 (_) -> false
              end, L);
valid_targets(_) -> false.

text(K, A, Max) ->
    case maps:get(K, A, <<>>) of
        B when is_binary(B), B =/= <<>> -> binary:part(B, 0, min(byte_size(B), Max));
        _ -> throw({error, iolist_to_binary([K, " is needed"])})
    end.

maybe_list(L) when is_list(L) -> L;
maybe_list(_) -> [].
