// eagent's chat page (/public/chat/<id>): conversations in this browser, answers from the instance's public chat
// (/api/public/<id>: no sign-in, read-only tools, nothing learned). Every text is inserted as text, never as HTML.
(function () {
  "use strict";
  var id = decodeURIComponent(location.pathname.split("/").filter(Boolean).pop() || "assistant");
  var API = "/api/public/" + encodeURIComponent(id);
  var KEY = "eagent.chat." + id, info = null, busy = false;
  var $ = function (x) { return document.getElementById(x); };

  function el(tag, cls, text) { var n = document.createElement(tag); if (cls) n.className = cls; if (text !== undefined) n.textContent = text; return n; }
  function clear(n) { while (n.firstChild) n.removeChild(n.firstChild); return n; }

  // -- Markdown: paragraphs, headings, lists, tables, code; **bold**, *italic*, `code`, [links](https://…) --
  function inline(s, parent) {
    var re = /(\*\*([^*]+)\*\*|`([^`]+)`|\*([^*\s][^*]*)\*|\[([^\]]+)\]\((https?:\/\/[^)\s]+)\))/g, last = 0, m;
    while ((m = re.exec(s))) {
      if (m.index > last) parent.appendChild(document.createTextNode(s.slice(last, m.index)));
      var n;
      if (m[2] !== undefined) n = el("strong", "", m[2]);
      else if (m[3] !== undefined) n = el("code", "", m[3]);
      else if (m[4] !== undefined) n = el("em", "", m[4]);
      else { n = el("a", "", m[5]); n.href = m[6]; n.target = "_blank"; n.rel = "noopener noreferrer"; }
      parent.appendChild(n); last = re.lastIndex;
    }
    if (last < s.length) parent.appendChild(document.createTextNode(s.slice(last)));
    return parent;
  }
  function md(text) {
    var root = el("div", "md"), lines = String(text || "").replace(/\r/g, "").split("\n"), i = 0, list = null, para = [];
    function flush() { if (para.length) { root.appendChild(inline(para.join(" "), el("p"))); para = []; } }
    while (i < lines.length) {
      var l = lines[i];
      if (/^```/.test(l)) {
        flush(); list = null; var code = []; i++;
        while (i < lines.length && !/^```/.test(lines[i])) code.push(lines[i++]);
        var pre = el("pre"); pre.appendChild(el("code", "", code.join("\n"))); root.appendChild(pre); i++; continue;
      }
      if (/^\s*\|.*\|\s*$/.test(l) && i + 1 < lines.length && /^\s*\|[\s:|-]+\|\s*$/.test(lines[i + 1])) {
        flush(); list = null;
        var cells = function (r) { return r.trim().replace(/^\||\|$/g, "").split("|").map(function (c) { return c.trim(); }); };
        var t = el("table"), tr = el("tr");
        cells(l).forEach(function (c) { tr.appendChild(inline(c, el("th"))); });
        t.appendChild(tr); i += 2;
        while (i < lines.length && /^\s*\|.*\|\s*$/.test(lines[i])) {
          var r = el("tr"); cells(lines[i]).forEach(function (c) { r.appendChild(inline(c, el("td"))); }); t.appendChild(r); i++;
        }
        root.appendChild(t); continue;
      }
      var h = /^(#{1,4})\s+(.*)$/.exec(l), li = /^\s*(?:[-*+]|\d+[.)])\s+(.*)$/.exec(l);
      if (h) { flush(); list = null; root.appendChild(inline(h[2], el("h" + Math.min(6, h[1].length + 2)))); }
      else if (li) { flush(); if (!list) { list = el(/^\s*\d/.test(l) ? "ol" : "ul"); root.appendChild(list); } list.appendChild(inline(li[1], el("li"))); }
      else if (!l.trim()) { flush(); list = null; }
      else { list = null; para.push(l.trim()); }
      i++;
    }
    flush();
    return root;
  }

  // -- conversations, kept in this browser --------------------------------------------
  function load() { try { return JSON.parse(localStorage.getItem(KEY)) || { list: [], current: null }; } catch (e) { return { list: [], current: null }; } }
  function save(s) { try { localStorage.setItem(KEY, JSON.stringify(s)); } catch (e) { /* storage may be off */ } }
  var S = load();
  function current() { return S.list.filter(function (c) { return c.id === S.current; })[0] || null; }
  function newChat() { S.current = null; save(S); render(); $("input").focus(); closeSide(); }
  function renderConvs() {
    var box = clear($("convs"));
    S.list.forEach(function (c) {
      var row = el("div", "conv" + (c.id === S.current ? " active" : ""));
      row.appendChild(el("span", "", c.title || "New chat"));
      var del = el("button", "", "✕"); del.title = "Delete";
      del.addEventListener("click", function (e) {
        e.stopPropagation();
        S.list = S.list.filter(function (x) { return x.id !== c.id; });
        if (S.current === c.id) S.current = null;
        save(S); render();
      });
      row.appendChild(del);
      row.addEventListener("click", function () { S.current = c.id; save(S); render(); closeSide(); });
      box.appendChild(row);
    });
  }
  function bubble(m) {
    if (m.role === "user") return el("div", "msg me", m.text);
    var d = el("div", "msg them" + (m.error ? " error" : ""));
    d.appendChild(m.error ? el("div", "", m.text) : md(m.text));
    if (m.meta) d.appendChild(el("div", "meta", m.meta));
    return d;
  }
  function render() {
    renderConvs();
    var log = clear($("log")), c = current();
    if (!c || !c.messages.length) {
      var w = el("div", "welcome");
      w.appendChild(el("h2", "", (info && info.title) || "Chat"));
      if (info && info.greeting) w.appendChild(el("p", "", info.greeting));
      var ex = el("div", "examples");
      ((info && info.examples) || []).forEach(function (q) {
        var b = el("button", "", q); b.addEventListener("click", function () { ask(q); }); ex.appendChild(b);
      });
      w.appendChild(ex); log.appendChild(w); return;
    }
    c.messages.forEach(function (m) { log.appendChild(bubble(m)); });
    log.scrollTop = log.scrollHeight;
  }

  // -- asking ---------------------------------------------------------------------------
  function api(method, path, body) {
    var o = { method: method, headers: { accept: "application/json" } };
    if (body !== undefined) { o.headers["content-type"] = "application/json"; o.body = JSON.stringify(body); }
    return fetch(API + path, o).then(function (r) {
      return r.json().catch(function () { return {}; }).then(function (j) {
        if (!r.ok) throw new Error(r.status === 429 ? "Too many questions: wait a little and ask again." : (j.error || "HTTP " + r.status));
        return j;
      });
    });
  }
  function ask(q) {
    if (busy || !q.trim()) return;
    var c = current();
    if (!c) { c = { id: "c" + Date.now().toString(36), title: q.slice(0, 48), messages: [] }; S.list.unshift(c); S.current = c.id; }
    c.messages.push({ role: "user", text: q }); save(S); render();
    busy = true; $("send").disabled = true;
    var wait = el("div", "msg them thinking", "Thinking…"); $("log").appendChild(wait); $("log").scrollTop = $("log").scrollHeight;
    var t0 = Date.now(), timer = setInterval(function () { wait.textContent = "Thinking… " + Math.round((Date.now() - t0) / 1000) + " s"; }, 1000);
    api("POST", "/ask", { message: q, conversation: c.id }).then(function (j) {
      return new Promise(function (res, rej) {
        (function poll() {
          api("GET", "/jobs/" + encodeURIComponent(j.job_id)).then(function (s) { if (s.status === "running") setTimeout(poll, 1200); else res(s); }, rej);
        })();
      });
    }).then(function (s) {
      if (s.status === "done") c.messages.push({ role: "assistant", text: s.reply || "(no answer)", meta: (s.seconds ? s.seconds + " s" : "") });
      else c.messages.push({ role: "assistant", text: s.error || "The question could not be answered.", error: true });
    }, function (e) { c.messages.push({ role: "assistant", text: e.message, error: true }); }).then(function () {
      clearInterval(timer); busy = false; $("send").disabled = false; save(S); render(); $("input").focus();
    });
  }

  // -- documents ------------------------------------------------------------------------
  function loadDocs() {
    if (!info || !info.uploads) return;
    $("docs-box").hidden = false;
    api("GET", "/documents").then(function (d) {
      var box = clear($("docs"));
      if (!d.documents.length) box.appendChild(el("div", "muted small", "None yet: the assistant can answer from files you add."));
      d.documents.forEach(function (x) {
        var row = el("div", "doc"); row.appendChild(el("span", "", x.source));
        var b = el("button", "", "✕"); b.title = "Remove";
        b.addEventListener("click", function () { if (confirm("Remove " + x.source + "?")) api("DELETE", "/documents?source=" + encodeURIComponent(x.source)).then(loadDocs); });
        row.appendChild(b); box.appendChild(row);
      });
    }, function () {});
  }
  function upload(f) {
    var msg = $("doc-msg");
    if (f.size > 2 * 1024 * 1024) { msg.textContent = f.name + ": at most 2 MB of text."; return; }
    msg.textContent = "Adding " + f.name + "…";
    f.text().then(function (t) { return api("POST", "/documents", { name: f.name, text: t }); })
      .then(function (r) { msg.textContent = r.name + " added (" + r.chunks + " parts)."; loadDocs(); },
            function (e) { msg.textContent = e.message; });
  }

  // -- start ----------------------------------------------------------------------------
  function closeSide() { $("side").classList.remove("open"); }
  $("form").addEventListener("submit", function (e) { e.preventDefault(); var q = $("input").value; $("input").value = ""; $("input").style.height = ""; ask(q); });
  $("input").addEventListener("keydown", function (e) { if (e.key === "Enter" && !e.shiftKey) { e.preventDefault(); $("form").requestSubmit(); } });
  $("input").addEventListener("input", function () { this.style.height = ""; this.style.height = Math.min(200, this.scrollHeight) + "px"; });
  $("new-chat").addEventListener("click", newChat);
  $("menu").addEventListener("click", function () { $("side").classList.toggle("open"); });
  $("doc-file").addEventListener("change", function () { if (this.files[0]) upload(this.files[0]); this.value = ""; });
  fetch(API, { headers: { accept: "application/json" } }).then(function (r) { return r.ok ? r.json() : null; }).then(function (j) {
    info = j;
    if (!j) { clear($("log")).appendChild(el("div", "welcome", "There is no chat here.")); $("send").disabled = true; return; }
    document.title = j.title || j.name; $("title").textContent = j.title || j.name;
    render(); loadDocs();
  });
})();
