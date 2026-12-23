// eagent's instances directory: GET /api/v1/map (each instance, its owner and state) and /api/v1/instances (its node).
(function () {
  "use strict";
  var $ = EA.$, el = EA.el, clear = EA.clear;
  var all = [], sort = { key: "state", dir: 1 };
  var RANK = { abnormal: 0, ok: 1, unknown: 2 };

  function load() {
    Promise.all([EA.api("GET", "/api/v1/map"), EA.api("GET", "/api/v1/instances")]).then(function (r) {
      var nodeOf = {};
      (r[1].profiles || []).forEach(function (p) { nodeOf[p.id] = p.node || ""; });
      all = (r[0].nodes || []).map(function (n) {
        var h = n.health || {};
        return { id: n.id, name: n.name || n.id, kind: n.kind || "", owner: n.owner || "", state: h.state || "unknown",
                 alerts: h.open_alerts || 0, abnormal: h.abnormal || [], node: nodeOf[n.id] || "" };
      });
      options("kind", all.map(function (x) { return x.kind; }));
      var nodes = all.map(function (x) { return x.node; }).filter(Boolean);
      if (nodes.length) { $("node-pick").hidden = false; options("node", nodes); }
      restore(); render();
    }, function (e) { $("error").hidden = false; $("error").textContent = e.message; });
  }
  function options(id, values) {
    var sel = $(id);
    Array.from(new Set(values)).filter(Boolean).sort().forEach(function (v) { sel.appendChild(el("option", { value: v, text: v })); });
  }
  function shown() {
    var q = $("q").value.trim().toLowerCase(), k = $("kind").value, s = $("state").value, n = $("node").value;
    return all.filter(function (x) {
      return (!q || (x.id + " " + x.name + " " + x.owner).toLowerCase().indexOf(q) >= 0) &&
             (!k || x.kind === k) && (!s || x.state === s) && (!n || x.node === n);
    }).sort(function (a, b) {
      var A = sort.key === "state" ? RANK[a.state] * 1000 - a.alerts : String(a[sort.key]).toLowerCase(),
          B = sort.key === "state" ? RANK[b.state] * 1000 - b.alerts : String(b[sort.key]).toLowerCase();
      return (A < B ? -1 : A > B ? 1 : (a.name < b.name ? -1 : 1)) * sort.dir;
    });
  }
  function render() {
    var list = shown(), box = clear($("list"));
    $("count").textContent = list.length === all.length ? "(" + all.length + ")" : "(" + list.length + " of " + all.length + ")";
    if (!list.length) { box.appendChild(el("p", { cls: "muted", text: all.length ? "None matches." : "No instances yet." })); return; }
    var cols = [["name", "Instance"], ["kind", "Kind"], ["state", "State"], ["owner", "Owner"]];
    if (all.some(function (x) { return x.node; })) cols.push(["node", "Node"]);
    var tr = el("tr");
    cols.forEach(function (c) {
      var th = el("th", { cls: "sortable", text: c[1] + (sort.key === c[0] ? (sort.dir > 0 ? " ▲" : " ▼") : "") });
      th.addEventListener("click", function () { sort = { key: c[0], dir: sort.key === c[0] ? -sort.dir : 1 }; render(); });
      tr.appendChild(th);
    });
    var t = el("table", {}, [el("thead", {}, [tr])]), body = el("tbody");
    list.forEach(function (x) {
      var state = x.state === "abnormal" ? "abnormal" + (x.abnormal.length ? ": " + x.abnormal.slice(0, 3).join(", ") : "")
                : x.state === "ok" ? "ok" : "not checked";
      var row = el("tr", {}, [el("td", {}, [el("div", {}, [EA.instanceLink(x.id, x.name)]), el("div", { cls: "mono muted", style: "font-size:0.85em", text: x.id })]),
        el("td", { text: x.kind }),
        el("td", { cls: "state-" + x.state }, [state, x.alerts ? el("span", { cls: "pill err", style: "margin-left:6px", text: x.alerts + " open" }) : null]),
        el("td", { text: x.owner || "–" })]);
      if (cols.length > 4) row.appendChild(el("td", { cls: "mono", text: x.node || "–" }));
      body.appendChild(row);
    });
    t.appendChild(body); box.appendChild(t);
    save();
  }
  function save() { try { localStorage.setItem("eagents.dir", JSON.stringify({ q: $("q").value, kind: $("kind").value, state: $("state").value, node: $("node").value, sort: sort })); } catch (e) { /* storage may be off */ } }
  function restore() {
    try { var s = JSON.parse(localStorage.getItem("eagents.dir") || "{}");
          ["q", "kind", "state", "node"].forEach(function (k) { if (s[k]) $(k).value = s[k]; }); if (s.sort) sort = s.sort; } catch (e) { /* storage may be off */ }
  }
  ["q", "kind", "state", "node"].forEach(function (id) { $(id).addEventListener("input", render); });
  load();
})();
