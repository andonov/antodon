// sandbox page: the editor runs code through /ws/sandbox (nova_sandbox_ws_handler,
// sandbox_manager); examples through /api/v2/sandbox/examples.
(function () {
  "use strict";

  var $ = function (id) { return document.getElementById(id); };
  var ws = null, reconnect = 1000, info = null, kept = null, pending = null, runSeq = 0, listTimer = null;

  var TEMPLATES = {
    python: {
      "Hello": "import sys, os\nprint('Hello from the sandbox')\nprint('Python', sys.version.split()[0], '| pid', os.getpid(), '| cwd', os.getcwd())\n",
      "Try the network": "import socket\ntry:\n    socket.create_connection(('1.1.1.1', 443), timeout=2)\n    print('network reachable')\nexcept OSError as e:\n    print('no network:', e)\n",
      "Write a file": "with open('notes.txt', 'a') as f:\n    f.write('one more line\\n')\nprint(open('notes.txt').read())\n# with 'keep files' on, run again: the file grows\n",
      "Hit the CPU limit": "# set CPU time to 2 s under Limits\nwhile True:\n    pass\n"
    },
    erlang: {
      "Hello": "main(_) ->\n    io:format(\"Hello from the sandbox~n\"),\n    io:format(\"OTP ~s, ~p schedulers~n\",\n              [erlang:system_info(otp_release), erlang:system_info(schedulers)]).\n",
      "Processes": "main(_) ->\n    Parent = self(),\n    [spawn(fun() -> Parent ! {N, N * N} end) || N <- lists:seq(1, 5)],\n    Results = lists:sort([receive R -> R end || _ <- lists:seq(1, 5)]),\n    io:format(\"~p~n\", [Results]).\n"
    },
    elixir: {
      "Hello": "IO.puts \"Hello from the sandbox, Elixir #{System.version()}\"\n",
      "Tasks": "1..5\n|> Enum.map(fn n -> Task.async(fn -> n * n end) end)\n|> Enum.map(&Task.await/1)\n|> IO.inspect(label: \"squares\")\n"
    },
    shell: {
      "Hello": "echo \"Hello from the sandbox\"\nid\nhostname\npwd\nls /\n",
      "Look around": "echo \"processes:\"; ps\necho \"limits:\"; ulimit -a\necho \"env:\"; env\nwget -q -T 2 -O- http://1.1.1.1 >/dev/null 2>&1 && echo \"network reachable\" || echo \"no network\"\n"
    },
    lua: {
      "Hello": "print('Hello from the sandbox', _VERSION)\n",
      "Fibonacci": "local function fib(n) if n < 2 then return n end return fib(n-1) + fib(n-2) end\nfor i = 0, 20 do io.write(fib(i), ' ') end\nprint()\n"
    }
  };

  // -- WebSocket -------------------------------------------------------------

  function connect() {
    var proto = location.protocol === "https:" ? "wss:" : "ws:";
    ws = new WebSocket(proto + "//" + location.host + "/ws/sandbox");
    ws.onopen = function () { reconnect = 1000; send({ type: "sandbox_info" }); };
    ws.onmessage = function (e) {
      var m; try { m = JSON.parse(e.data); } catch (x) { return; }
      onMessage(m);
    };
    ws.onclose = function () {
      setStatus("err", "disconnected", "reconnecting…");
      $("run").disabled = true;
      setTimeout(connect, reconnect);
      reconnect = Math.min(reconnect * 2, 30000);
    };
  }

  function send(m) { if (ws && ws.readyState === 1) ws.send(JSON.stringify(m)); }

  function onMessage(m) {
    switch (m.type) {
      case "sandbox_info": showInfo(m.info); break;
      case "sandbox_list": renderRuns(m.sandboxes || []); break;
      case "sandbox_result": showResult(m); break;
      case "sandbox_kept":                            // our sandbox_create
        if (pending && pending.create) { kept = { id: m.sandbox_id, lang: pending.lang }; execute(pending); }
        break;
      case "error":
        if (pending) { endRun("err", "error", m.message); pending = null; }
        else line(m.message, "err");
        break;
      default:
        if (/^sandbox_/.test(m.type)) refreshList();   // created / running / done / timeout / destroyed
    }
  }

  function refreshList() {
    clearTimeout(listTimer);
    listTimer = setTimeout(function () { send({ type: "sandbox_list" }); }, 300);
  }

  // -- Status and limits -----------------------------------------------------

  function showInfo(i) {
    info = i;
    var ok = i.status === "ok";
    setStatus(ok ? "ok" : (i.status === "disabled" ? "warn" : "err"),
              ok ? "ready" : i.status === "disabled" ? "disabled" : "unavailable",
              ok ? "languages: " + i.languages.join(", ") : i.status);
    $("sb-running").textContent = i.running + " of " + i.max_running + " running";
    var sel = $("lang"), cur = sel.value;
    sel.innerHTML = "";
    (i.languages.length ? i.languages : Object.keys(TEMPLATES)).forEach(function (l) {
      var o = document.createElement("option"); o.value = l; o.textContent = l; sel.appendChild(o);
    });
    if (cur && i.languages.indexOf(cur) >= 0) sel.value = cur;
    else if (i.languages.indexOf("python") >= 0) sel.value = "python";
    fillTemplates();
    var L = i.limits || {}, M = i.max_limits || {};
    ["memory_mb", "cpu_time_sec", "max_procs", "max_files", "max_filesize_kb"].forEach(function (k) {
      var el = $("lim-" + k); if (!el.value) el.value = L[k] || ""; if (M[k]) el.max = M[k];
    });
    var w = $("lim-wall_time_s"); if (!w.value && L.wall_time_ms) w.value = Math.round(L.wall_time_ms / 1000);
    if (M.wall_time_ms) w.max = Math.round(M.wall_time_ms / 1000);
    $("lim-max").textContent = "Upper bounds: " + (M.memory_mb || "?") + " MB, " + (M.cpu_time_sec || "?") + " s CPU, " +
      Math.round((M.wall_time_ms || 0) / 1000) + " s wall, " + (M.max_procs || "?") + " processes.";
    $("run").disabled = !ok;
    send({ type: "sandbox_list" });
  }

  function setStatus(cls, label, detail) {
    var p = $("sb-status"); p.className = "pill " + cls; p.textContent = label;
    $("sb-detail").textContent = detail || "";
  }

  function limits() {
    var out = {};
    ["memory_mb", "cpu_time_sec", "max_procs", "max_files", "max_filesize_kb"].forEach(function (k) {
      var v = parseInt($("lim-" + k).value, 10); if (v > 0) out[k] = v;
    });
    var w = parseInt($("lim-wall_time_s").value, 10); if (w > 0) out.wall_time_ms = w * 1000;
    return out;
  }

  // -- Editor ----------------------------------------------------------------

  function fillTemplates() {
    var t = TEMPLATES[$("lang").value] || {}, sel = $("template");
    sel.innerHTML = "";
    Object.keys(t).forEach(function (k) { var o = document.createElement("option"); o.value = k; o.textContent = k; sel.appendChild(o); });
    loadTemplate();
  }

  function loadTemplate() {
    var t = TEMPLATES[$("lang").value] || {};
    $("code").value = t[$("template").value] || "";
  }

  function forgetKept() {
    if (kept) { send({ type: "sandbox_destroy", sandbox_id: kept.id }); kept = null; }
  }

  function run() {
    if (pending) return;
    var lang = $("lang").value;
    var r = { lang: lang, code: $("code").value, limits: limits(), run_id: "r" + (++runSeq) };
    $("out").textContent = "";
    $("out-meta").textContent = "";
    setOut("warn", "running");
    $("run").disabled = true;
    if ($("keep").checked) {
      if (kept && kept.lang !== lang) forgetKept();
      if (!kept) {
        r.create = true; pending = r;
        send({ type: "sandbox_create", agent_id: "dashboard", lang: lang, limits: r.limits });
        return;
      }
      r.sandbox_id = kept.id;
    } else {
      forgetKept();
    }
    execute(r);
  }

  function execute(r) {
    pending = r;
    var m = { type: "sandbox_execute", agent_id: "dashboard", lang: r.lang, code: r.code, limits: r.limits, run_id: r.run_id };
    if (r.sandbox_id || kept) m.sandbox_id = r.sandbox_id || kept.id;
    send(m);
  }

  function showResult(m) {
    if (!pending || m.run_id !== pending.run_id) return;
    pending = null;
    if (m.output) line(m.output);
    var meta = (m.ms != null ? m.ms + " ms" : "") + (kept ? " · sandbox " + kept.id.slice(0, 8) : "");
    $("out-meta").textContent = meta;
    switch (m.status) {
      case "ok": endRun("ok", "exit 0"); break;
      case "exit": endRun("warn", "exit " + m.exit_code); break;
      case "timeout": endRun("err", "wall-time limit"); break;
      default: endRun("err", "failed", m.error);
    }
  }

  function endRun(cls, label, err) {
    setOut(cls, label);
    if (err) line(err, "err");
    if (!$("out").textContent) line("(no output)", "sys");
    $("run").disabled = !(info && info.status === "ok");
  }

  function setOut(cls, label) { var p = $("out-status"); p.className = "pill " + cls; p.textContent = label; }

  function line(text, cls) {
    var s = document.createElement("span");
    if (cls) s.className = cls;
    s.textContent = text.endsWith("\n") ? text : text + "\n";
    $("out").appendChild(s);
  }

  // -- Recent runs -----------------------------------------------------------

  function renderRuns(list) {
    var tb = $("runs");
    tb.innerHTML = "";
    if (!list.length) { tb.innerHTML = '<tr><td colspan="7" class="dim">No runs yet.</td></tr>'; return; }
    list.sort(function (a, b) { return (b.started_at || b.created_at) - (a.started_at || a.created_at); });
    list.slice(0, 30).forEach(function (s) {
      var tr = document.createElement("tr");
      var ms = s.finished_at && s.started_at ? (s.finished_at - s.started_at) + " ms" : "";
      [s.sandbox_id.slice(0, 10) + (s.persistent ? " (kept)" : ""), s.lang, s.agent_id || "", s.state,
       s.exit || "", ms].forEach(function (v, i) {
        var td = document.createElement("td"); td.textContent = v; if (i === 0) td.className = "mono"; tr.appendChild(td);
      });
      var td = document.createElement("td");
      if (s.persistent) {
        var b = document.createElement("button"); b.textContent = "destroy";
        b.onclick = function () {
          if (kept && kept.id === s.sandbox_id) kept = null;
          send({ type: "sandbox_destroy", sandbox_id: s.sandbox_id });
        };
        td.appendChild(b);
      }
      tr.appendChild(td);
      tb.appendChild(tr);
    });
  }

  // -- Examples --------------------------------------------------------------

  function loadExamples() {
    fetch("/api/v2/sandbox/examples", { credentials: "same-origin" })
      .then(function (r) { return r.json(); })
      .then(function (d) {
        var box = $("examples");
        box.innerHTML = "";
        (d.examples || []).forEach(function (e) {
          var div = document.createElement("div"); div.className = "example";
          var h = document.createElement("h3"); h.textContent = e.title;
          var p = document.createElement("p"); p.textContent = e.description;
          var row = document.createElement("div"); row.className = "row";
          var l = document.createElement("span"); l.className = "lang"; l.textContent = e.lang + " · " + e.category;
          var b = document.createElement("button"); b.textContent = "Run";
          b.onclick = function () { runExample(e, b); };
          row.appendChild(l); row.appendChild(b);
          div.appendChild(h); div.appendChild(p); div.appendChild(row);
          box.appendChild(div);
        });
      })
      .catch(function () { $("examples").textContent = "Could not load the examples."; });
  }

  function runExample(e, btn) {
    var out = $("example-out");
    out.hidden = false;
    out.textContent = "Running " + e.title + "…";
    btn.disabled = true;
    fetch("/api/v2/sandbox/examples/" + encodeURIComponent(e.id) + "/run",
          { method: "POST", credentials: "same-origin", headers: { "content-type": "application/json" }, body: "{}" })
      .then(function (r) { return r.json(); })
      .then(function (d) { out.textContent = e.title + "\n\n" + formatExample(d); })
      .catch(function (x) { out.textContent = e.title + ": " + x; })
      .then(function () { btn.disabled = false; });
  }

  // Outputs as text, the rest as JSON.
  function formatExample(d) {
    var parts = [];
    (function walk(v, path) {
      if (v && typeof v === "object" && !Array.isArray(v)) {
        Object.keys(v).forEach(function (k) { walk(v[k], path ? path + "." + k : k); });
      } else if (Array.isArray(v)) {
        v.forEach(function (x, i) { walk(x, path + "[" + i + "]"); });
      } else if (typeof v === "string" && v.indexOf("\n") >= 0) {
        parts.push("── " + path + "\n" + v.replace(/\s+$/, ""));
      } else {
        parts.push(path + ": " + v);
      }
    })(d, "");
    return parts.join("\n");
  }

  // -- Start -----------------------------------------------------------------

  $("lang").onchange = function () { forgetKept(); fillTemplates(); };
  $("template").onchange = loadTemplate;
  $("keep").onchange = function () { if (!$("keep").checked) forgetKept(); };
  $("run").onclick = run;
  $("code").addEventListener("keydown", function (e) {
    if ((e.ctrlKey || e.metaKey) && e.key === "Enter") { e.preventDefault(); run(); }
    if (e.key === "Tab" && !e.shiftKey) {
      e.preventDefault();
      var t = e.target, s = t.selectionStart;
      t.value = t.value.slice(0, s) + "    " + t.value.slice(t.selectionEnd);
      t.selectionStart = t.selectionEnd = s + 4;
    }
  });
  connect();
  loadExamples();
})();
