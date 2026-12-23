%% SPDX-FileCopyrightText: 2026 The Antodon authors
%% SPDX-License-Identifier: Apache-2.0
%%
%% antodon_login_handler.erl — the owner signs in (R0 W9.1; antodon_owner
%% checks the password and the authenticator code). Under /auth/, so it
%% needs no token (nova_auth).
%%
%%   GET  /auth/owner/login?return=/antodon   the sign-in page
%%   POST /auth/owner/login  {"name", "password", "code"}  (application/json)
%%        200 {"return"} and the session cookie (eagent_session; HttpOnly,
%%        SameSite=Strict, 12 h) | 401 | 423 {"retry_after_s"} | 503
%%   POST /auth/owner/logout                 the session ends
%%
%% The session is the owner as a person with the operator's rights
%% (eagent_sessions, nova_auth), named in what they decide.
-module(antodon_login_handler).
-export([init/2]).
-export([safe_return/1]).   %% for tests

init(Req0, State) ->
    Req = handle(cowboy_req:method(Req0), cowboy_req:binding(action, Req0), Req0),
    {ok, Req, State}.

handle(<<"GET">>, <<"login">>, Req) ->
    Return = safe_return(proplists:get_value(<<"return">>, cowboy_req:parse_qs(Req))),
    cowboy_req:reply(200, #{<<"content-type">> => <<"text/html; charset=utf-8">>, <<"cache-control">> => <<"no-store">>,
                            <<"x-frame-options">> => <<"DENY">>,
                            <<"content-security-policy">> =>
                                <<"default-src 'none'; script-src 'self' 'unsafe-inline'; style-src 'unsafe-inline'; "
                                  "connect-src 'self'; form-action 'self'; frame-ancestors 'none'">>},
                     page(Return), Req);
handle(<<"POST">>, <<"login">>, Req0) ->
    case cowboy_req:header(<<"content-type">>, Req0) of
        <<"application/json", _/binary>> ->
            {ok, Body, Req} = cowboy_req:read_body(Req0, #{length => 8192}),
            case catch jsx:decode(Body, [return_maps]) of
                #{<<"name">> := N, <<"password">> := P, <<"code">> := C} when is_binary(N), is_binary(P), is_binary(C) ->
                    login(N, P, string:trim(C), Req);
                _ -> json(400, #{error => <<"name, password and code">>}, Req)
            end;
        _ -> json(415, #{error => <<"send JSON">>}, Req0)
    end;
handle(<<"POST">>, <<"logout">>, Req) ->
    Sid = proplists:get_value(<<"eagent_session">>, cowboy_req:parse_cookies(Req)),
    eagent_sessions:delete(Sid),
    Req1 = cowboy_req:set_resp_cookie(<<"eagent_session">>, <<>>, Req, #{path => <<"/">>, max_age => 0}),
    json(200, #{signed_out => true}, Req1);
handle(_, _, Req) ->
    json(405, #{error => <<"method not allowed">>}, Req).

login(Name, Password, Code, Req) ->
    case catch antodon_owner:login(Name, Password, Code) of
        {ok, Owner} ->
            Sid = eagent_sessions:create({person, Owner}),
            Req1 = cowboy_req:set_resp_cookie(<<"eagent_session">>, Sid, Req,
                       #{http_only => true, same_site => strict, path => <<"/">>, max_age => 12 * 3600}),
            json(200, #{signed_in => Owner}, Req1);
        {error, {locked, S}} -> json(423, #{error => <<"too many failed sign-ins: try again later">>, retry_after_s => S}, Req);
        {error, not_configured} ->
            json(503, #{error => <<"no owner is set up yet: run sudo antodon setup on the server">>}, Req);
        {error, bad_credentials} -> json(401, #{error => <<"wrong name, password or code">>}, Req);
        _ -> json(503, #{error => <<"sign-in is not available">>}, Req)
    end.

%% Only a path on this server: no //host, no scheme, no backslashes.
-spec safe_return(term()) -> binary().
safe_return(<<"/", Rest/binary>> = P) when byte_size(P) =< 512 ->
    case Rest of
        <<"/", _/binary>> -> <<"/antodon">>;
        _ ->
            case binary:match(P, [<<"\\">>, <<"\r">>, <<"\n">>, <<"<">>, <<">">>, <<"\"">>, <<"'">>]) of
                nomatch -> P;
                _ -> <<"/antodon">>
            end
    end;
safe_return(_) -> <<"/antodon">>.

json(Status, Body, Req) ->
    cowboy_req:reply(Status, #{<<"content-type">> => <<"application/json">>, <<"cache-control">> => <<"no-store">>},
                     jsx:encode(Body), Req).

page(Return) ->
    [<<"<!doctype html>
<html lang=\"en\"><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">
<title>Antodon sign-in</title>
<style>
:root { color-scheme: light dark; --bg:#f6f7f9; --panel:#fff; --text:#1b1f24; --muted:#5b6573; --line:#dde1e6; --accent:#2456c9; --bad:#b3261e; }
@media (prefers-color-scheme: dark) { :root { --bg:#111418; --panel:#1a1f25; --text:#e6e9ed; --muted:#9aa4b1; --line:#2c333c; --accent:#7aa2ff; --bad:#ff7b72; } }
* { box-sizing: border-box; }
body { margin:0; min-height:100vh; display:grid; place-items:center; background:var(--bg); color:var(--text);
       font:15px/1.45 system-ui, -apple-system, \"Segoe UI\", Roboto, sans-serif; padding:16px; }
form { background:var(--panel); border:1px solid var(--line); border-radius:12px; padding:24px; width:100%; max-width:360px; }
h1 { font-size:20px; margin:0 0 4px; } p { color:var(--muted); margin:0 0 18px; font-size:14px; }
label { display:block; font-size:13px; color:var(--muted); margin:12px 0 4px; }
input { width:100%; font:inherit; color:var(--text); background:var(--bg); border:1px solid var(--line); border-radius:6px; padding:8px 10px; }
input#code { letter-spacing:4px; font-variant-numeric:tabular-nums; }
button { margin-top:18px; width:100%; font:inherit; font-weight:600; border:0; border-radius:6px; padding:9px; background:var(--accent); color:#fff; cursor:pointer; }
button:disabled { opacity:.6; }
#err { color:var(--bad); font-size:14px; min-height:20px; margin-top:12px; }
</style></head><body>
<form id=\"f\" autocomplete=\"on\">
<h1>Antodon</h1><p>Sign in as the owner of this server.</p>
<label for=\"name\">Name</label><input id=\"name\" autocomplete=\"username\" required autofocus>
<label for=\"password\">Password</label><input id=\"password\" type=\"password\" autocomplete=\"current-password\" required>
<label for=\"code\">Code from your authenticator app</label>
<input id=\"code\" inputmode=\"numeric\" autocomplete=\"one-time-code\" pattern=\"[0-9]{6}\" maxlength=\"6\" required>
<button id=\"go\" type=\"submit\">Sign in</button>
<div id=\"err\" role=\"alert\"></div>
</form>
<script>
const RETURN = ">>, jsx:encode(Return), <<";
document.getElementById('f').addEventListener('submit', async (e) => {
  e.preventDefault();
  const go = document.getElementById('go'), err = document.getElementById('err');
  go.disabled = true; err.textContent = '';
  try {
    const r = await fetch('/auth/owner/login', { method: 'POST', credentials: 'same-origin',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ name: document.getElementById('name').value,
                             password: document.getElementById('password').value,
                             code: document.getElementById('code').value }) });
    const b = await r.json().catch(() => ({}));
    if (r.ok) { location.replace(RETURN); return; }
    err.textContent = b.error || ('Sign-in failed (' + r.status + ')');
    document.getElementById('code').value = '';
  } catch (x) { err.textContent = 'The server did not answer.'; }
  go.disabled = false;
});
</script></body></html>
">>].
