// eagent's sign-in page: a token (POST /auth/token, so it is in no URL) or Gitea, then back where the browser was.
(function () {
  "use strict";
  var $ = function (id) { return document.getElementById(id); };
  var q = new URLSearchParams(location.search);
  var back = q.get("return");
  if (!back || back.charAt(0) !== "/" || back.charAt(1) === "/") back = "/eagents";
  if (q.get("signed_out")) { $("note").hidden = false; $("note").textContent = "Signed out."; }
  fetch("/auth/status").then(function (r) { return r.ok ? r.json() : {}; }).then(function (s) {
    if (s.gitea) { var g = $("gitea"); g.hidden = false; g.href = "/auth/login?return=" + encodeURIComponent(back); $("or").hidden = false; }
  }, function () {});
  $("form").addEventListener("submit", function (e) {
    e.preventDefault();
    var err = $("error"); err.hidden = true; $("go").disabled = true;
    fetch("/auth/token", { method: "POST", headers: { "content-type": "application/json" }, credentials: "same-origin",
                           body: JSON.stringify({ token: $("token").value, "return": back }) })
      .then(function (r) { return r.json().then(function (j) { return { ok: r.ok, j: j }; }); })
      .then(function (x) {
        if (x.ok) { location.href = x.j.go; return; }
        err.textContent = x.j.error || "Not signed in."; err.hidden = false; $("go").disabled = false;
      }, function () { err.textContent = "eagent did not answer."; err.hidden = false; $("go").disabled = false; });
  });
})();
