// eagent web interface: helpers shared by its pages (dashboard, instance page, editor).
// Every text from the API is inserted as text: md() builds DOM nodes, never HTML from strings.
(function () {
  "use strict";
  var EA = window.EA = {};

  EA.$ = function (id) { return document.getElementById(id); };
  EA.el = function (tag, attrs, children) {
    var n = document.createElement(tag);
    Object.keys(attrs || {}).forEach(function (k) {
      if (k === "text") n.textContent = attrs[k];
      else if (k === "cls") n.className = attrs[k];
      else if (k.slice(0, 2) === "on") n.addEventListener(k.slice(2), attrs[k]);
      else n.setAttribute(k, attrs[k]);
    });
    (children || []).forEach(function (c) { if (c !== null && c !== undefined) n.appendChild(typeof c === "string" ? document.createTextNode(c) : c); });
    return n;
  };
  EA.clear = function (n) { while (n.firstChild) n.removeChild(n.firstChild); return n; };

  // fetch JSON from eagent's API with the page's cookie; rejects with the API's error text
  EA.api = function (method, path, body) {
    var o = { method: method, credentials: "same-origin", headers: { accept: "application/json" } };
    if (body !== undefined) { o.headers["content-type"] = "application/json"; o.body = JSON.stringify(body); }
    return fetch(path, o).then(function (r) {
      return r.text().then(function (t) {
        var j = null; try { j = t ? JSON.parse(t) : null; } catch (e) { j = null; }
        if (r.status === 401) EA.toLogin();
        if (!r.ok) { var err = new Error((j && j.error) ? (typeof j.error === "string" ? j.error : JSON.stringify(j.error)) : "HTTP " + r.status); err.status = r.status; throw err; }
        return j;
      });
    });
  };

  EA.fmtAgo = function (t) {
    if (!t) return "–";
    var s = Math.max(0, (Date.now() - t) / 1000);
    if (s < 60) return Math.round(s) + " s ago";
    if (s < 3600) return Math.round(s / 60) + " min ago";
    if (s < 86400) return (s / 3600).toFixed(1) + " h ago";
    return (s / 86400).toFixed(1) + " days ago";
  };
  EA.fmtTime = function (t) {
    if (!t) return "–";
    var d = new Date(t), p = function (n) { return (n < 10 ? "0" : "") + n; };
    return d.getFullYear() + "-" + p(d.getMonth() + 1) + "-" + p(d.getDate()) + " " + p(d.getHours()) + ":" + p(d.getMinutes());
  };
  EA.num = function (v) { return typeof v === "number" ? (Math.abs(v) >= 100 ? v.toFixed(0) : String(Math.round(v * 1000) / 1000)) : (v === null || v === undefined ? "–" : String(v)); };

  // A small Markdown renderer for the model's answers: paragraphs, #-headings, - and 1. lists,
  // **bold**, *italic*, `code`, ``` blocks. Anything else stays as text.
  EA.md = function (text) {
    var root = document.createElement("div"); root.className = "md";
    var lines = String(text || "").replace(/\r/g, "").split("\n"), i = 0, list = null, para = [];
    function inline(s, parent) {
      var re = /(\*\*([^*]+)\*\*|`([^`]+)`|\*([^*\s][^*]*)\*)/g, last = 0, m;
      while ((m = re.exec(s))) {
        if (m.index > last) parent.appendChild(document.createTextNode(s.slice(last, m.index)));
        var n = document.createElement(m[2] !== undefined ? "strong" : m[3] !== undefined ? "code" : "em");
        n.textContent = m[2] !== undefined ? m[2] : m[3] !== undefined ? m[3] : m[4];
        parent.appendChild(n); last = re.lastIndex;
      }
      if (last < s.length) parent.appendChild(document.createTextNode(s.slice(last)));
      return parent;
    }
    function flush() {
      if (para.length) { root.appendChild(inline(para.join(" "), document.createElement("p"))); para = []; }
    }
    while (i < lines.length) {
      var l = lines[i];
      if (/^```/.test(l)) {
        flush(); list = null; var code = []; i++;
        while (i < lines.length && !/^```/.test(lines[i])) code.push(lines[i++]);
        var pre = document.createElement("pre"); pre.textContent = code.join("\n"); root.appendChild(pre); i++; continue;
      }
      var h = /^(#{1,4})\s+(.*)$/.exec(l), li = /^\s*(?:[-*+]|\d+[.)])\s+(.*)$/.exec(l);
      if (h) { flush(); list = null; root.appendChild(inline(h[2], document.createElement("h" + Math.min(6, h[1].length + 2)))); }
      else if (li) {
        flush();
        if (!list) { list = document.createElement(/^\s*\d/.test(l) ? "ol" : "ul"); root.appendChild(list); }
        list.appendChild(inline(li[1], document.createElement("li")));
      }
      else if (!l.trim()) { flush(); list = null; }
      else { list = null; para.push(l.trim()); }
      i++;
    }
    flush();
    return root;
  };

  // not signed in (any more): the sign-in page, then back here
  EA.toLogin = function () {
    location.href = "/login?return=" + encodeURIComponent(location.pathname + location.search);
  };

  // who is signed in, and a way out, at the end of the page's top navigation
  EA.signedIn = function () {
    var nav = document.querySelector("nav.topnav");
    if (!nav) return;
    fetch("/api/v1/whoami", { credentials: "same-origin" }).then(function (r) { return r.ok ? r.json() : null; }).then(function (w) {
      if (!w) return;
      var who = w.role === "operator" ? (w.person ? w.person + " (operator)" : "the operator")
                                      : (w.person ? w.person + " · team " + w.name : "team " + w.name);
      nav.appendChild(EA.el("span", { cls: "whoami" }, [EA.el("span", { cls: "dim", text: who + " · " }),
                                                     EA.el("a", { href: "/auth/logout", text: "Sign out" })]));
    });
  };
  document.addEventListener("DOMContentLoaded", function () { EA.signedIn(); });

  // the instance page of an id
  EA.instanceLink = function (id, text) {
    return EA.el("a", { href: "/eagents/instance.html?id=" + encodeURIComponent(id), text: text || id });
  };
})();
