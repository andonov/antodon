%% eagent_assistant.erl — the one-command setup's assistant: with
%% EAGENT_ASSISTANT=true, an instance "assistant" is made at the first start
%% (never changed afterwards: the profile is the owner's then). It answers
%% anything, reads the documents added from its chat page, calculates and
%% runs code; its chat is /public/chat/assistant (EAGENT_HOME sends / there).
-module(eagent_assistant).
-export([start_link/0, profile/0]).

-define(ID, <<"assistant">>).

start_link() ->
    case os:getenv("EAGENT_ASSISTANT") of
        "true" -> ensure();
        _ -> ok
    end,
    ignore.

ensure() ->
    case catch device_profiles:get_profile(?ID) of
        {ok, _} -> ok;
        _ ->
            case catch device_profiles:put_profile(profile()) of
                {ok, _} -> logger:notice("[eagent] the assistant is ready: its chat is /public/chat/assistant");
                Err -> logger:warning("[eagent] the assistant could not be made: ~0p", [Err])
            end
    end.

profile() ->
    Name = list_to_binary(os:getenv("EAGENT_ASSISTANT_NAME", "Assistant")),
    #{<<"id">> => ?ID, <<"name">> => Name, <<"kind">> => <<"software">>,
      <<"description">> => <<"A general assistant, on this computer's own model.">>,
      <<"tools">> => [<<"knowledge_base_retrieval">>, <<"calculate">>, <<"run_code">>],
      <<"docs_domain">> => ?ID, <<"fast_path">> => false,
      <<"instructions">> =>
          <<"You are a helpful, honest assistant. Answer clearly and concisely, in the language of the question. "
            "Use Markdown for lists, tables and code.\n"
            "- When the question may concern the user's own documents, search them with knowledge_base_retrieval "
            "(domain \"assistant\") first, and say which document you used. If they don't say, say so.\n"
            "- For any arithmetic use calculate; to check code, a formula or a regular expression, run it with "
            "run_code and say what it printed.\n"
            "- If you don't know, say so; never make up facts, sources or numbers.">>,
      <<"public">> => #{<<"enabled">> => true, <<"uploads">> => true,
                        <<"title">> => Name,
                        <<"greeting">> => <<"Ask me anything. Add your own documents (text, Markdown, notes) and I will "
                                            "answer from them too. Everything stays on this computer.">>,
                        <<"examples">> => [<<"What can you do?">>, <<"Explain recursion with a short Python example, and run it.">>,
                                           <<"What is 17.5% of 2,340?">>]}}.
