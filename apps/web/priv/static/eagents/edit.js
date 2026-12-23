// eagent profile editor: create an instance (from scratch or a template) or change one. Fields the form
// doesn't show are kept as they were. PUT /api/v1/instances/:id; DELETE asks first.
(function () {
  "use strict";
  var $ = EA.$, el = EA.el, clear = EA.clear, api = EA.api;
  var id = new URLSearchParams(location.search).get("id"), base = {};
  var TOOLS = [
    ["device_metrics", "read its device's metrics (summary, trend, compare, correlate)"],
    ["knowledge_base_retrieval", "search its documents"],
    ["device_api", "call its device's HTTP API (writes wait for the owner)"],
    ["ask_owner", "ask the owners of instances it depends on"],
    ["calculate", "exact arithmetic"],
    ["run_code", "run a short program in the sandbox"],
    ["formal_check", "prove a claim with Lean"],
    ["instance_history", "its own alerts and events"],
    ["notify_owner", "tell its human owner"],
    ["follow_up", "check something again later"],
    ["remember", "note something in its documents"],
    ["translate_de_en", "German to English"]];

  function fail(e) { var b = $("error"); b.hidden = false; b.textContent = String(e && e.message || e); }
  function list(s) { return String(s || "").split(",").map(function (x) { return x.trim(); }).filter(Boolean); }

  function toolBoxes(selected) {
    var box = clear($("f-tools")), known = TOOLS.map(function (t) { return t[0]; });
    TOOLS.concat((selected || []).filter(function (t) { return known.indexOf(t) < 0; }).map(function (t) { return [t, ""]; })).forEach(function (t) {
      var cb = el("input", { type: "checkbox", value: t[0] });
      cb.checked = (selected || []).indexOf(t[0]) >= 0;
      box.appendChild(el("label", { title: t[1] }, [cb, " " + t[0]]));
    });
  }
  function metricRow(m) {
    m = m || {};
    var f = function (k, ph, type) { var i = el("input", { type: type || "text", placeholder: ph }); if (m[k] !== undefined && m[k] !== null) i.value = m[k]; i.dataset.k = k; return i; };
    var row = el("div", { cls: "metric-row" }, [f("name", "name"), f("description", "what it measures"), f("unit", "unit"),
      f("min", "min", "number"), f("max", "max", "number"), el("button", { type: "button", text: "×", title: "remove", onclick: function () { row.remove(); } })]);
    $("f-metrics").appendChild(row);
  }
  function fill(p) {
    base = p;
    $("f-id").value = p.id || ""; $("f-id").disabled = !!id;
    $("f-name").value = p.name || ""; $("f-kind").value = p.kind || "device"; $("f-desc").value = p.description || "";
    $("f-owner").value = (p.owner || {}).name || ""; $("f-contact").value = (p.owner || {}).contact || "";
    $("f-instr").value = p.instructions || "";
    toolBoxes(p.tools || []);
    clear($("f-metrics")); (p.metrics || []).forEach(metricRow);
    $("f-deps").value = (p.depends_on || []).join(", "); $("f-consults").value = (p.consults || []).join(", ");
    $("f-docs").value = p.docs_domain || ""; $("f-fast").checked = p.fast_path !== false;
  }
  function collect() {
    var p = JSON.parse(JSON.stringify(base));
    var put = function (k, v) { if (v === "" || v === null || (Array.isArray(v) && !v.length)) delete p[k]; else p[k] = v; };
    put("name", $("f-name").value.trim()); p.kind = $("f-kind").value; put("description", $("f-desc").value.trim());
    var owner = {}; if ($("f-owner").value.trim()) owner.name = $("f-owner").value.trim(); if ($("f-contact").value.trim()) owner.contact = $("f-contact").value.trim();
    put("owner", Object.keys(owner).length ? Object.assign({}, base.owner || {}, owner) : null);
    put("instructions", $("f-instr").value.trim());
    p.tools = Array.prototype.filter.call($("f-tools").querySelectorAll("input"), function (c) { return c.checked; }).map(function (c) { return c.value; });
    var ms = [];
    Array.prototype.forEach.call($("f-metrics").querySelectorAll(".metric-row"), function (r) {
      var m = {};
      Array.prototype.forEach.call(r.querySelectorAll("input"), function (i) {
        var v = i.value.trim(); if (v === "") return;
        m[i.dataset.k] = i.type === "number" ? Number(v) : v;
      });
      if (m.name) ms.push(m);
    });
    put("metrics", ms);
    put("depends_on", list($("f-deps").value)); put("consults", list($("f-consults").value));
    put("docs_domain", $("f-docs").value.trim());
    p.fast_path = $("f-fast").checked;
    return p;
  }
  function save(e) {
    e.preventDefault();
    var pid = id || $("f-id").value.trim();
    if (!/^[a-z0-9][a-z0-9_-]{0,63}$/.test(pid)) { fail("The id: lowercase letters, digits, - and _, starting with a letter or digit."); return; }
    $("msg").textContent = "saving…";
    api("PUT", "/api/v1/instances/" + encodeURIComponent(pid), collect()).then(function () {
      location.href = "/eagents/instance.html?id=" + encodeURIComponent(pid);
    }, function (err) { $("msg").textContent = ""; fail(err); });
  }
  function remove() {
    if (!confirm("Delete " + id + "? Its profile, procedures and metrics go; its documents stay.")) return;
    api("DELETE", "/api/v1/instances/" + encodeURIComponent(id)).then(function () { location.href = "/eagents"; }, fail);
  }
  function templates() {
    api("GET", "/api/v1/templates").then(function (d) {
      var ts = d.templates || [];
      if (!ts.length) return;
      $("template-card").hidden = false;
      ts.forEach(function (t) { $("tpl").appendChild(el("option", { value: t.id, text: t.id + (t.description ? " — " + t.description : "") })); });
    }, function () {});
    $("tpl-form").addEventListener("submit", function (e) {
      e.preventDefault();
      var nid = $("tpl-id").value.trim(), vars = {};
      try { vars = $("tpl-vars").value.trim() ? JSON.parse($("tpl-vars").value) : {}; } catch (x) { fail("Values: a JSON object, e.g. {\"line\": \"3\"}"); return; }
      api("POST", "/api/v1/templates/" + encodeURIComponent($("tpl").value) + "/instances", { instances: [{ id: nid, vars: vars }] }).then(function () {
        location.href = "/eagents/instance.html?id=" + encodeURIComponent(nid);
      }, fail);
    });
  }
  $("form").addEventListener("submit", save);
  $("add-metric").addEventListener("click", function () { metricRow({}); });
  if (id) {
    $("title").textContent = "Edit " + id;
    $("delete").hidden = false; $("delete").addEventListener("click", remove);
    api("GET", "/api/v1/instances/" + encodeURIComponent(id)).then(function (o) { fill(o.profile || {}); }, fail);
  } else {
    fill({ kind: "device", tools: ["device_metrics", "knowledge_base_retrieval", "calculate"], fast_path: true });
    templates();
  }
})();
