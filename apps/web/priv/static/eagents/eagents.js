// eagent dashboard: GET /api/eagents/stats, rendered without libraries.
// Every name from the API (instances, reasons) is inserted as text, never HTML.
(function () {
  "use strict";

  var state = { window: "24h", instance: "", data: null };
  var REFRESH_MS = 30000;
  var SVGNS = "http://www.w3.org/2000/svg";

  // -- small DOM helpers ------------------------------------------------------
  function $(id) { return document.getElementById(id); }
  function el(tag, attrs, children) {
    var n = document.createElement(tag);
    setAttrs(n, attrs);
    (children || []).forEach(function (c) {
      if (c === null || c === undefined) return;          // an optional part left out
      n.appendChild(typeof c === "string" ? document.createTextNode(c) : c);
    });
    return n;
  }
  function svg(tag, attrs) { var n = document.createElementNS(SVGNS, tag); setAttrs(n, attrs); return n; }
  function setAttrs(n, attrs) {
    Object.keys(attrs || {}).forEach(function (k) {
      if (k === "text") n.textContent = attrs[k];
      else if (k === "cls") n.setAttribute("class", attrs[k]);
      else n.setAttribute(k, attrs[k]);
    });
  }
  function clear(n) { while (n.firstChild) n.removeChild(n.firstChild); return n; }

  // -- formatting -------------------------------------------------------------
  function fmtMs(ms) {
    if (ms === null || ms === undefined) return "–";
    if (ms < 1000) return Math.round(ms) + " ms";
    if (ms < 60000) return (ms / 1000).toFixed(ms < 10000 ? 2 : 1) + " s";
    return (ms / 60000).toFixed(1) + " min";
  }
  // Axis ticks: whole values without trailing zeros (1 s, 2.5 s, 500 ms).
  function fmtMsAxis(ms) {
    if (ms < 1000) return Math.round(ms) + " ms";
    if (ms < 60000) return String(+(ms / 1000).toFixed(2)) + " s";
    return String(+(ms / 60000).toFixed(1)) + " min";
  }
  function fmtDur(ms) {
    if (ms === null || ms === undefined) return "–";
    var s = ms / 1000;
    if (s < 60) return Math.round(s) + " s";
    if (s < 3600) return Math.round(s / 60) + " min";
    if (s < 86400) return (s / 3600).toFixed(1) + " h";
    return (s / 86400).toFixed(1) + " days";
  }
  function fmtInt(n) { return n === null || n === undefined ? "–" : Number(n).toLocaleString("en-US"); }
  function fmtPct(x) { return x === null || x === undefined ? "–" : Math.round(x * 100) + "%"; }
  function pad(n) { return (n < 10 ? "0" : "") + n; }
  function fmtTime(t, bucket) {
    var d = new Date(t);
    if (bucket >= 86400000) return d.toLocaleDateString("en-GB", { day: "numeric", month: "short" });
    if (bucket >= 6 * 3600000) return d.toLocaleDateString("en-GB", { day: "numeric", month: "short" }) + " " + pad(d.getHours()) + ":00";
    return pad(d.getHours()) + ":" + pad(d.getMinutes());
  }
  function fmtAgo(t) {
    if (!t) return "never";
    return fmtDur(Date.now() - t) + " ago";
  }

  // Clean axis maximum and step: 1, 2 or 5 × 10^n.
  function niceScale(max, ticks) {
    if (!max || max <= 0) return { max: 1, step: 1 };
    var raw = max / ticks, mag = Math.pow(10, Math.floor(Math.log10(raw))), step = mag;
    [1, 2, 5, 10].some(function (m) { step = m * mag; return step >= raw; });
    return { max: Math.ceil(max / step) * step, step: step };
  }

  // -- tooltip ----------------------------------------------------------------
  var tip = $("tooltip");
  function showTip(evt, title, rows) {
    clear(tip);
    tip.appendChild(el("div", { cls: "t-title", text: title }));
    rows.forEach(function (r) {
      var row = el("div", { cls: "t-row" });
      if (r.color) row.appendChild(el("i", { cls: "key key-line", style: "background:" + r.color }));
      row.appendChild(el("b", { text: r.value }));
      row.appendChild(el("span", { text: r.label }));
      tip.appendChild(row);
    });
    tip.hidden = false;
    var x = evt.clientX + 14, y = evt.clientY + 14, w = tip.offsetWidth, h = tip.offsetHeight;
    if (x + w > window.innerWidth - 8) x = evt.clientX - w - 14;
    if (y + h > window.innerHeight - 8) y = evt.clientY - h - 14;
    tip.style.left = x + "px"; tip.style.top = y + "px";
  }
  function hideTip() { tip.hidden = true; }

  // -- chart frame ------------------------------------------------------------
  function frame(container, height, yMax, yFmt) {
    var W = Math.max(320, container.clientWidth || 600), H = height;
    var m = { top: 10, right: 12, bottom: 24, left: 56 };
    var s = svg("svg", { viewBox: "0 0 " + W + " " + H, role: "img" });
    var scale = niceScale(yMax, 4);
    var ih = H - m.top - m.bottom, iw = W - m.left - m.right;
    var y = function (v) { return m.top + ih - (v / scale.max) * ih; };
    var axis = svg("g", { cls: "axis" });
    for (var v = 0; v <= scale.max + 1e-9; v += scale.step) {
      if (v > 0) s.appendChild(svg("line", { cls: "gridline", x1: m.left, x2: W - m.right, y1: y(v), y2: y(v) }));
      axis.appendChild(svg("text", { x: m.left - 8, y: y(v) + 4, "text-anchor": "end", text: yFmt(v) }));
    }
    s.appendChild(svg("line", { cls: "baseline", x1: m.left, x2: W - m.right, y1: y(0), y2: y(0) }));
    s.appendChild(axis);
    return { svg: s, W: W, H: H, m: m, iw: iw, ih: ih, y: y, axis: axis };
  }
  function xLabels(f, series, bucket, xOf) {
    var every = Math.max(1, Math.ceil(series.length / Math.max(2, Math.floor(f.iw / 90))));
    series.forEach(function (p, i) {
      if (i % every === 0) f.axis.appendChild(svg("text", { x: xOf(i), y: f.H - 6, "text-anchor": "middle", text: fmtTime(p.t, bucket) }));
    });
  }
  function empty(f, text) {
    f.svg.appendChild(svg("text", { cls: "empty", x: f.m.left + f.iw / 2, y: f.m.top + f.ih / 2, "text-anchor": "middle", text: text }));
  }

  // Path for a column segment: rounded data-end only at the top of the stack.
  function colPath(x, yTop, w, h, round) {
    var r = round ? Math.min(4, w / 2, h) : 0;
    return "M" + x + "," + (yTop + h) + "V" + (yTop + r) +
      (r ? "Q" + x + "," + yTop + " " + (x + r) + "," + yTop : "") +
      "H" + (x + w - r) +
      (r ? "Q" + (x + w) + "," + yTop + " " + (x + w) + "," + (yTop + r) : "") +
      "V" + (yTop + h) + "Z";
  }

  // -- runs: stacked columns, local below, model above -----------------------
  function runsChart(d) {
    var box = clear($("runs-chart")), series = d.series, bucket = d.bucket_ms;
    var max = Math.max.apply(null, series.map(function (p) { return p.fast + p.deep; }).concat([0]));
    var f = frame(box, 220, max, fmtInt);
    var band = f.iw / Math.max(1, series.length), w = Math.max(2, Math.min(24, band * 0.62));
    var xOf = function (i) { return f.m.left + band * i + band / 2; };
    var GAP = 2;
    series.forEach(function (p, i) {
      var x = xOf(i) - w / 2, base = f.y(0);
      var hf = base - f.y(p.fast), hd = base - f.y(p.deep);
      var g = svg("g", { cls: "col" });
      if (p.fast > 0) g.appendChild(svg("path", { d: colPath(x, base - hf, w, hf, p.deep === 0), fill: "var(--series-fast)" }));
      if (p.deep > 0) {
        var top = base - hf - (p.fast > 0 ? GAP : 0) - hd;
        g.appendChild(svg("path", { d: colPath(x, top, w, hd, true), fill: "var(--series-deep)" }));
      }
      var hit = svg("rect", { cls: "hit", x: f.m.left + band * i, y: f.m.top, width: band, height: f.ih, tabindex: 0,
        "aria-label": fmtTime(p.t, bucket) + ": " + p.fast + " local, " + p.deep + " through the model" });
      var on = function (e) {
        g.classList.add("hover");
        var r = hit.getBoundingClientRect(), ev = e.clientX ? e : { clientX: r.left + r.width / 2, clientY: r.top };
        showTip(ev, fmtTime(p.t, bucket), [
          { value: fmtInt(p.fast), label: "answered locally", color: "var(--series-fast)" },
          { value: fmtInt(p.deep), label: "through the model", color: "var(--series-deep)" },
          { value: fmtInt(p.escalated), label: "of them escalated from the fast path" }]);
      };
      var off = function () { g.classList.remove("hover"); hideTip(); };
      hit.addEventListener("pointermove", on); hit.addEventListener("focus", on);
      hit.addEventListener("pointerleave", off); hit.addEventListener("blur", off);
      f.svg.appendChild(g); f.svg.appendChild(hit);
    });
    xLabels(f, series, bucket, xOf);
    if (max === 0) empty(f, "No runs in this window");
    f.svg.setAttribute("aria-label", "Runs per interval, answered locally and through the model");
    box.appendChild(f.svg);

    var rows = series.filter(function (p) { return p.fast + p.deep > 0; }).map(function (p) {
      return [fmtTime(p.t, bucket), fmtInt(p.fast), fmtInt(p.deep), fmtInt(p.escalated)];
    });
    var t = clear($("runs-table"));
    t.appendChild(rows.length ? table(["Interval", "Locally", "Through the model", "Escalated"], rows, [1, 2, 3])
                              : el("p", { cls: "muted", text: "No runs in this window." }));
  }

  // -- answer time: one series per chart, crosshair snaps to the interval -----
  function latencyChart(id, d, key, color, label) {
    var box = clear($(id)), series = d.series, bucket = d.bucket_ms;
    var vals = series.map(function (p) { return p[key]; });
    var max = Math.max.apply(null, vals.filter(function (v) { return v !== null; }).concat([0]));
    var f = frame(box, 170, max, fmtMsAxis);
    var band = f.iw / Math.max(1, series.length);
    var xOf = function (i) { return f.m.left + band * i + band / 2; };
    var pathD = "", prev = false;
    vals.forEach(function (v, i) {
      if (v === null) { prev = false; return; }
      pathD += (prev ? "L" : "M") + xOf(i) + "," + f.y(v); prev = true;
    });
    if (pathD) f.svg.appendChild(svg("path", { d: pathD, fill: "none", stroke: color, "stroke-width": 2, "stroke-linejoin": "round", "stroke-linecap": "round" }));
    vals.forEach(function (v, i) {   // markers where a point stands alone
      var alone = v !== null && (i === 0 || vals[i - 1] === null) && (i === vals.length - 1 || vals[i + 1] === null);
      if (alone) f.svg.appendChild(svg("circle", { cx: xOf(i), cy: f.y(v), r: 4, fill: color, stroke: "var(--panel)", "stroke-width": 2 }));
    });
    xLabels(f, series, bucket, xOf);
    if (max === 0) { empty(f, "No answers of this kind in this window"); box.appendChild(f.svg); return; }

    var cross = svg("line", { cls: "crosshair", y1: f.m.top, y2: f.m.top + f.ih, visibility: "hidden" });
    var dot = svg("circle", { r: 4, fill: color, stroke: "var(--panel)", "stroke-width": 2, visibility: "hidden" });
    f.svg.appendChild(cross); f.svg.appendChild(dot);
    var hit = svg("rect", { cls: "hit", x: f.m.left, y: f.m.top, width: f.iw, height: f.ih, tabindex: 0, "aria-label": label });
    var at = function (e) {
      var r = f.svg.getBoundingClientRect(), sx = (e.clientX - r.left) * (f.W / r.width);
      var i = Math.max(0, Math.min(series.length - 1, Math.floor((sx - f.m.left) / band)));
      var p = series[i], v = p[key];
      cross.setAttribute("x1", xOf(i)); cross.setAttribute("x2", xOf(i)); cross.setAttribute("visibility", "visible");
      if (v !== null) { dot.setAttribute("cx", xOf(i)); dot.setAttribute("cy", f.y(v)); dot.setAttribute("visibility", "visible"); }
      else dot.setAttribute("visibility", "hidden");
      showTip(e, fmtTime(p.t, bucket), [{ value: fmtMs(v), label: "median", color: color },
        { value: fmtInt(key === "fast_p50" ? p.fast : p.deep), label: "answers" }]);
    };
    hit.addEventListener("pointermove", at);
    hit.addEventListener("pointerleave", function () { cross.setAttribute("visibility", "hidden"); dot.setAttribute("visibility", "hidden"); hideTip(); });
    f.svg.appendChild(hit);
    f.svg.setAttribute("aria-label", label);
    box.appendChild(f.svg);
  }

  // -- headline figures -------------------------------------------------------
  function kpis(d) {
    var t = d.totals, l = d.latency, p = d.learning.procedures, box = clear($("kpis"));
    [["Runs", fmtInt(t.runs), t.errors ? fmtInt(t.errors) + " failed" : "none failed"],
     ["Answered locally", fmtPct(t.local_share), fmtInt(t.fast) + " without the model"],
     ["Through the model", fmtInt(t.deep), fmtInt(t.escalated) + " escalated from the fast path"],
     ["Median answer, locally", fmtMs(l.fast.p50), "95th percentile " + fmtMs(l.fast.p95)],
     ["Median answer, model", fmtMs(l.deep.p50), "model part " + fmtMs(l.model.p50)],
     ["Trusted procedures", fmtInt(p.committed + p.mature), fmtInt(p.progenitor) + " learning, " + fmtInt(p.retired) + " retired"],
     ["Values stated without reading", fmtInt((d.quality || {}).unfounded_value || 0), qualityNote(d.quality)]
    ].forEach(function (k) {
      box.appendChild(el("div", { cls: "kpi" }, [el("div", { cls: "label", text: k[0] }),
        el("div", { cls: "value", text: k[1] }), el("div", { cls: "note", text: k[2] })]));
    });
  }

  // how answers were founded (eagent_quality): heuristics, for trends
  function qualityNote(q) {
    if (!q || !q.runs) return "no runs with signals yet";
    return fmtInt(q.said_unknown) + " said they don't know · docs cited in " +
      fmtInt(q.cited_source) + " of " + fmtInt(q.used_docs) + " that used them";
  }
  function qualityCell(q) {
    if (!q || !q.runs) return "–";
    var parts = [];
    if (q.unfounded_value) parts.push(q.unfounded_value + " unfounded");
    if (q.said_unknown) parts.push(q.said_unknown + " don't know");
    if (q.used_docs) parts.push("cited " + q.cited_source + "/" + q.used_docs);
    return parts.length ? parts.join(" · ") : "ok";
  }

  function metricRow(label, value) {
    return el("div", { cls: "metric-row" }, [el("span", { cls: "metric-label", text: label }), el("span", { cls: "metric-value", text: value })]);
  }

  function learning(d) {
    var L = d.learning, p = L.procedures, box = clear($("learning"));
    var n = function (o) { return o.count ? " (" + o.count + ")" : ""; };
    box.appendChild(metricRow("First model answer → procedure trusted", fmtDur(L.time_to_trusted_ms.p50) + n(L.time_to_trusted_ms)));
    box.appendChild(metricRow("First model answer → first local answer", fmtDur(L.time_to_local_ms.p50) + n(L.time_to_local_ms)));
    box.appendChild(metricRow("Model runs before trusted", (L.model_runs_to_trusted.p50 === null ? "–" : L.model_runs_to_trusted.p50) + n(L.model_runs_to_trusted)));
    box.appendChild(el("h3", { cls: "sub", text: "Procedures by maturity" }));
    [["Progenitor (learning, model still answers)", p.progenitor], ["Committed (answers locally)", p.committed],
     ["Mature (proven locally)", p.mature], ["Retired (failed, back to the model)", p.retired]].forEach(function (r) {
      box.appendChild(metricRow(r[0], fmtInt(r[1])));
    });
    box.appendChild(el("p", { cls: "muted", style: "margin-top:8px;font-size:0.82em",
      text: "Medians over all procedures of the selected instances; counts in brackets." }));
  }

  function outcomes(d) {
    var box = clear($("outcomes"));
    var order = [["success", "success"], ["partial", "partial"], ["failure", "failure"], ["pending", "not scored yet"]];
    [["fast", "Answered locally"], ["deep", "Through the model"]].forEach(function (pth) {
      var o = d.outcomes[pth[0]], total = order.reduce(function (s, k) { return s + o[k[0]]; }, 0);
      var row = el("div", { cls: "outcome-row" });
      var scored = o.success + o.failure;
      row.appendChild(metricRow(pth[1], total ? fmtPct(scored ? o.success / scored : null) + " success of " + fmtInt(scored) + " scored" : "no runs"));
      if (total) {
        var stack = el("div", { cls: "stack", role: "img", "aria-label": order.map(function (k) { return o[k[0]] + " " + k[1]; }).join(", ") });
        order.forEach(function (k) {
          if (o[k[0]] > 0) stack.appendChild(el("i", { cls: "o-" + k[0], style: "flex:" + o[k[0]], title: o[k[0]] + " " + k[1] }));
        });
        row.appendChild(stack);
        row.appendChild(el("div", { cls: "outcome-legend" }, order.filter(function (k) { return o[k[0]] > 0; }).map(function (k) {
          return el("span", {}, [el("i", { cls: "key o-" + k[0] }), " " + fmtInt(o[k[0]]) + " " + k[1]]);
        })));
      }
      box.appendChild(row);
    });
    var e = clear($("escalations"));
    e.appendChild(d.escalations.length
      ? table(["Reason", "Runs"], d.escalations.map(function (x) { return [x.reason, fmtInt(x.count)]; }), [1])
      : el("p", { cls: "muted", text: "None: every fast attempt answered." }));
  }

  function instances(d) {
    var box = clear($("instances"));
    if (!d.instances.length) { box.appendChild(el("p", { cls: "muted", text: "No instances yet." })); return; }
    var head = ["Instance", "Kind", "Runs", "Answered locally", "Median local", "Median model", "Success", "Procedures", "Answer signals", "Last active"];
    var tbl = el("table"), thead = el("tr");
    head.forEach(function (h, i) { thead.appendChild(el("th", { cls: [2, 4, 5, 6].indexOf(i) >= 0 ? "num" : "", text: h })); });
    tbl.appendChild(el("thead", {}, [thead]));
    var body = el("tbody");
    d.instances.forEach(function (x) {
      var share = el("div", { cls: "share" }, [
        el("div", { cls: "bar-track" }, [el("div", { cls: "bar-fill", style: "width:" + Math.round((x.local_share || 0) * 100) + "%" })]),
        el("span", { cls: "mono", text: fmtPct(x.local_share) })]);
      var p = x.procedures;
      var nameCell = el("td", {}, [el("div", {}, [EA.instanceLink(x.id, x.name)]), el("div", { cls: "mono muted", style: "font-size:0.85em", text: x.id })]);
      body.appendChild(el("tr", {}, [nameCell,
        el("td", { text: x.kind || "–" }),
        el("td", { cls: "num", text: fmtInt(x.runs) }),
        el("td", {}, [share]),
        el("td", { cls: "num", text: fmtMs(x.fast_p50) }),
        el("td", { cls: "num", text: fmtMs(x.deep_p50) }),
        el("td", { cls: "num", text: x.scored ? fmtPct(x.success_rate) + " of " + x.scored : "–" }),
        el("td", { cls: "mono", text: (p.committed + p.mature) + " trusted · " + p.progenitor + " learning · " + p.retired + " retired" }),
        el("td", { cls: "mono", title: "heuristics: a value stated without reading the target; 'I don't know'; documentation named as a source", text: qualityCell(x.quality) }),
        el("td", { cls: "muted", text: fmtAgo(x.last_at) })]));
    });
    tbl.appendChild(body);
    box.appendChild(tbl);
  }

  function table(head, rows, numCols) {
    var t = el("table"), tr = el("tr");
    head.forEach(function (h, i) { tr.appendChild(el("th", { cls: numCols.indexOf(i) >= 0 ? "num" : "", text: h })); });
    t.appendChild(el("thead", {}, [tr]));
    var b = el("tbody");
    rows.forEach(function (r) {
      var row = el("tr");
      r.forEach(function (c, i) { row.appendChild(el("td", { cls: numCols.indexOf(i) >= 0 ? "num" : "", text: String(c) })); });
      b.appendChild(row);
    });
    t.appendChild(b);
    return t;
  }

  function instanceOptions(d) {
    var sel = $("instance");
    if (state.instance) return;            // a single instance's view lists only itself
    var keep = sel.value;
    while (sel.options.length > 1) sel.remove(1);
    d.instances.forEach(function (x) {
      var o = document.createElement("option");
      o.value = x.id; o.textContent = x.name === x.id ? x.id : x.name + " (" + x.id + ")";
      sel.appendChild(o);
    });
    sel.value = keep;
  }

  // -- monitoring -------------------------------------------------------------
  var STATE_TEXT = { ok: "normal", abnormal: "abnormal", no_data: "no data", not_learned: "not learned yet", error: "error" };

  function alertWhat(a) {
    if (a.kind === "metric") {
      var unit = a.unit ? " " + a.unit : "";
      var range = a.min !== null && a.max !== null ? a.min + "–" + a.max : a.max !== null ? "≤ " + a.max : "≥ " + a.min;
      return a.metric + " = " + a.value + unit + " (normal " + range + unit + ")";
    }
    return a.check + " (" + (a.detail || "abnormal") + ")";
  }

  // Alerts of one incident (the same instance, opened within 10 minutes, one analysis) are one card:
  // the monitor analyses an incident once and gives each of its alerts that analysis.
  function incidents(list) {
    var groups = [];
    list.slice().sort(function (a, b) { return a.opened_at - b.opened_at; }).forEach(function (a) {
      var g = groups.filter(function (x) {
        return x.instance === a.instance && x.open === (a.status !== "resolved") &&
               Math.abs(a.opened_at - x.opened_at) < 600000 && (x.analysis || "") === (a.analysis || "");
      })[0];
      if (g) g.alerts.push(a);
      else groups.push({ instance: a.instance, open: a.status !== "resolved", opened_at: a.opened_at, analysis: a.analysis, alerts: [a] });
    });
    return groups.reverse();
  }

  // A device that stopped reporting: its open alerts describe the last value it sent.
  function staleOf(checks) {
    var st = {};
    (checks || []).forEach(function (i) {
      (i.results || []).forEach(function (r) { if (r.kind === "metric") st[i.id + "|" + r.metric] = { state: r.state, at: i.checked_at }; });
    });
    return st;
  }

  function alertCard(g, stale) {
    var first = g.alerts[0], last = g.alerts[g.alerts.length - 1];
    var status = g.alerts.some(function (a) { return a.status === "open"; }) ? "open" : g.alerts.some(function (a) { return a.status === "acknowledged"; }) ? "acknowledged" : "resolved";
    var card = el("div", { cls: "alert " + status });
    var isStale = g.open && g.alerts.every(function (a) { var c = stale[a.instance + "|" + a.metric]; return a.kind === "metric" && c && c.state === "no_data"; });
    card.appendChild(el("div", { cls: "alert-head" }, [
      el("span", { cls: "pill " + (status === "open" ? "err" : status === "acknowledged" ? "warn" : ""), text: status }),
      isStale ? el("span", { cls: "pill warn", title: "the latest checks found no data: these are the last values it sent", text: "stale: no data now" }) : null,
      el("span", { cls: "mono" }, [EA.instanceLink(g.instance)]),
      el("span", { cls: "when", text: status === "resolved" ? "resolved " + fmtAgo(last.resolved_at) + ", open " + fmtDur(last.resolved_at - first.opened_at)
                                                         : "since " + fmtAgo(first.opened_at) })]));
    g.alerts.forEach(function (a) { card.appendChild(el("div", { cls: "what", text: alertWhat(a) })); });
    if (first.analysis) card.appendChild(el("div", { cls: "analysis" }, [EA.md(first.analysis)]));
    else if (first.analysis_status === "running") card.appendChild(el("div", { cls: "analysis muted", text: "The model is analysing…" }));
    else if (first.analysis_status === "failed") card.appendChild(el("div", { cls: "analysis muted", text: "The analysis failed; the alerts stand." }));
    var toAck = g.alerts.filter(function (a) { return a.status === "open"; });
    if (toAck.length) {
      var btn = el("button", { text: toAck.length > 1 ? "Acknowledge all " + toAck.length : "Acknowledge" });
      btn.addEventListener("click", function () {
        btn.disabled = true;
        Promise.all(toAck.map(function (a) {
          return fetch("/api/eagents/alerts/" + encodeURIComponent(a.id) + "/ack", { method: "POST", credentials: "same-origin",
            headers: { "content-type": "application/json" }, body: JSON.stringify({ by: decider() }) });
        })).then(load);
      });
      card.appendChild(el("div", { cls: "actions" }, [btn]));
    } else if (first.acked_by || first.acked_at) {
      card.appendChild(el("div", { cls: "muted", style: "margin-top:6px;font-size:0.84em",
        text: "acknowledged " + fmtAgo(first.acked_at) + (first.acked_by ? " by " + first.acked_by : "") }));
    }
    return card;
  }

  function renderAlerts(list, checks) {
    var box = clear($("alerts")), stale = staleOf(checks);
    var groups = incidents(list), open = groups.filter(function (g) { return g.open; }), done = groups.filter(function (g) { return !g.open; });
    if (!open.length) box.appendChild(el("p", { cls: "state-ok", text: "No open alerts." }));
    open.forEach(function (g) { box.appendChild(alertCard(g, stale)); });
    if (done.length) {
      var det = el("details", {}, [el("summary", { text: done.length + " resolved incident" + (done.length > 1 ? "s" : "") + " (" +
        done.reduce(function (n, g) { return n + g.alerts.length; }, 0) + " alerts)" })]);
      done.slice(0, 20).forEach(function (g) { det.appendChild(alertCard(g, stale)); });
      box.appendChild(det);
    }
  }

  // A routine check is answered only from a trusted procedure.
  function checkDetail(r) {
    if (r.state !== "not_learned") return r.detail || "";
    return /not_trusted/.test(r.detail || "") ? "learned, waiting to be trusted (feedback or a good outcome)"
                                              : "ask it once in a chat so the instance can learn it";
  }

  function renderChecks(instances) {
    var box = clear($("checks")), rows = [];
    instances.sort(function (a, b) { return a.id < b.id ? -1 : 1; }).forEach(function (i) {
      (i.results || []).forEach(function (r) {
        rows.push([i.id, r.kind === "metric" ? r.metric : r.check, r.state,
                   r.kind === "metric" ? (r.value === null ? "–" : r.value + (r.unit ? " " + r.unit : "")) : checkDetail(r),
                   fmtAgo(i.checked_at)]);
      });
    });
    if (!rows.length) { box.appendChild(el("p", { cls: "muted", text: "No checks yet: instances with metric ranges or monitor checks are checked every few minutes." })); return; }
    var t = el("table"), tr = el("tr");
    ["Instance", "Check", "State", "Value", "Checked"].forEach(function (h) { tr.appendChild(el("th", { text: h })); });
    t.appendChild(el("thead", {}, [tr]));
    var body = el("tbody");
    rows.forEach(function (r) {
      body.appendChild(el("tr", {}, [el("td", { cls: "mono", text: r[0] }), el("td", { text: r[1] }),
        el("td", { cls: "state-" + r[2], text: STATE_TEXT[r[2]] || r[2] }),
        el("td", { cls: "mono", text: String(r[3]).slice(0, 120) }), el("td", { cls: "muted", text: r[4] })]));
    });
    t.appendChild(body);
    box.appendChild(t);
  }

  // -- inside a request: the 8 phases of one run ----------------------------------
  var PHASES = ["perceive", "adapt", "skill_match", "reason", "plan", "execute", "learn", "respond"];
  var PHASE_NAME = { perceive: "Perceive", adapt: "Adapt", skill_match: "Skill match", reason: "Reason",
                     plan: "Plan", execute: "Execute", learn: "Learn", respond: "Respond" };
  var runs = { list: [], selected: null, phase: null };

  function short(s, n) { s = String(s === null || s === undefined ? "" : s); return s.length > n ? s.slice(0, n - 1) + "…" : s; }
  function whyText(w) {
    w = String(w || "");
    if (/no_procedure/.test(w)) return "no procedure yet";
    if (/not_trusted/.test(w)) return "procedure not trusted yet";
    if (/different_numbers/.test(w)) return "different numbers";
    if (/stale_answer/.test(w)) return "answer too old";
    if (/writes_need_the_model/.test(w)) return "would change the target";
    return w || "none fits";
  }

  // What the phase did, in a few words, and how to colour it.
  function phaseView(p) {
    var d = p.data || {};
    switch (p.phase) {
      case "perceive":
        return { cls: "", what: d.metrics && d.metrics.length ? "mentions " + d.metrics.join(", ")
                                : d.numbers && d.numbers.length ? "numbers " + d.numbers.join(", ") : "plain request" };
      case "adapt":
        return { cls: "", what: d.mode === "deep" ? "model only (asked)" : d.mode === "monitor" ? "fast path only (monitor)"
                                : "fast path allowed, ≥ " + d.threshold };
      case "skill_match":
        if (d.skipped) return { cls: "skipped", what: "skipped" };
        if (d.matched) return { cls: "fast", what: (d.maturity || "") + " procedure, match " + Number(d.score).toFixed(2) };
        return { cls: "", what: whyText(d.why) };
      case "reason":
        return d.model ? { cls: "model", what: "the model" } : { cls: "skipped", what: "skipped: procedure" };
      case "plan":
        return { cls: d.source === "model" ? "model" : "fast",
                 what: (d.steps && d.steps.length ? d.steps.join(", ") : "no tools") + (d.source === "model" ? " (model)" : "") };
      case "execute":
        if (d.escalate) return { cls: "fast", what: "abnormal → hand over" };
        return { cls: "", what: (d.steps || []).length + " tool call" + ((d.steps || []).length === 1 ? "" : "s") +
                 ((d.steps || []).some(function (x) { return !x.ok; }) ? ", some failed" : ", ok") };
      case "learn":
        if (d.uses) return { cls: "fast", what: "use counted" };
        var pr = d.procedure || {};
        return { cls: "", what: pr.learned ? "new procedure" : pr.merged ? "procedure confirmed again" : "nothing learned" };
      case "respond":
        return { cls: d.path === "fast" ? "fast" : d.path === "deep" ? "model" : "", what: d.path === "fast" ? "answered locally" : "model's answer" };
    }
    return { cls: "", what: "" };
  }

  function lanesOf(trace) {
    var lanes = [[]];
    (trace || []).forEach(function (p) {
      var lane = lanes[lanes.length - 1];
      if (lane.some(function (q) { return q.phase === p.phase; })) { lane = []; lanes.push(lane); }
      lane.push(p);
    });
    return lanes;
  }

  function renderPipeline(run) {
    var box = clear($("pipeline"));
    if (!run) { box.appendChild(el("p", { cls: "muted", text: "No runs yet. Chat with an instance (POST /api/profiles/:id/chat) and its run appears here." })); return; }
    var lanes = lanesOf(run.trace);
    var W = Math.max(640, box.clientWidth || 900), left = 4, colW = (W - left) / 8;
    var bw = colW - 18, bh = 76, laneGap = 46, top = 14;
    var H = top + lanes.length * bh + (lanes.length - 1) * laneGap + 10;
    var s = svg("svg", { viewBox: "0 0 " + W + " " + H, role: "img", "aria-label": "The 8 phases of the selected run" });
    var defs = svg("defs");
    ["flow", "escalate"].forEach(function (k) {
      var m = svg("marker", { id: "arrow-" + k, viewBox: "0 0 10 10", refX: 9, refY: 5, markerWidth: 7, markerHeight: 7, orient: "auto-start-reverse" });
      m.appendChild(svg("path", { d: "M0,0 L10,5 L0,10 z", style: "fill:" + (k === "flow" ? "var(--text-faint)" : "var(--series-deep)") }));
      defs.appendChild(m);
    });
    s.appendChild(defs);
    var pos = function (laneIdx, phase) {
      return { x: left + PHASES.indexOf(phase) * colW + 9, y: top + laneIdx * (bh + laneGap) };
    };
    lanes.forEach(function (lane, li) {
      lane.forEach(function (p, i) {
        var o = pos(li, p.phase), v = phaseView(p);
        if (i > 0) {
          var prev = pos(li, lane[i - 1].phase);
          s.appendChild(svg("path", { cls: "flow", d: "M" + (prev.x + bw) + "," + (o.y + bh / 2) + " L" + (o.x - 2) + "," + (o.y + bh / 2),
                                      "marker-end": "url(#arrow-flow)" }));
        }
        var g = svg("g", { cls: "phase-box " + v.cls + (runs.phase === p ? " selected" : ""), tabindex: 0,
                           "aria-label": PHASE_NAME[p.phase] + ": " + v.what + ", " + p.ms + " ms" });
        g.appendChild(svg("rect", { cls: "body", x: o.x, y: o.y, width: bw, height: bh, rx: 4 }));
        g.appendChild(svg("text", { cls: "name", x: o.x + 8, y: o.y + 18, text: (PHASES.indexOf(p.phase) + 1) + " " + PHASE_NAME[p.phase] }));
        var chars = Math.max(8, Math.floor((bw - 14) / 6.1));
        var words = v.what, line1 = short(words, chars), line2 = "";
        if (words.length > chars) {
          var cut = words.lastIndexOf(" ", chars);
          if (cut > chars / 2) { line1 = words.slice(0, cut); line2 = short(words.slice(cut + 1), chars); }
        }
        g.appendChild(svg("text", { cls: "what", x: o.x + 8, y: o.y + 36, text: line1 }));
        if (line2) g.appendChild(svg("text", { cls: "what", x: o.x + 8, y: o.y + 50, text: line2 }));
        g.appendChild(svg("text", { cls: "ms", x: o.x + 8, y: o.y + bh - 9, text: p.ms + " ms" }));
        var pick = function () { runs.phase = p; renderPipeline(run); renderRunDetail(run); };
        g.addEventListener("click", pick);
        g.addEventListener("keydown", function (e) { if (e.key === "Enter" || e.key === " ") { e.preventDefault(); pick(); } });
        s.appendChild(g);
      });
      if (li > 0) {
        var from = pos(li - 1, lanes[li - 1][lanes[li - 1].length - 1].phase), to = pos(li, lane[0].phase);
        var midY = from.y + bh + laneGap / 2;
        s.appendChild(svg("path", { cls: "flow escalate", d: "M" + (from.x + bw / 2) + "," + (from.y + bh) + " L" + (from.x + bw / 2) + "," + midY +
                                    " L" + (to.x + bw / 2) + "," + midY + " L" + (to.x + bw / 2) + "," + (to.y - 2), "marker-end": "url(#arrow-escalate)" }));
        s.appendChild(svg("text", { cls: "flow-label", x: Math.min(from.x, to.x) + bw / 2 + 8, y: midY - 6,
                                    text: "hands over to the model: " + short(run.escalated_reason || "something did not fit", 60) }));
      }
    });
    box.appendChild(s);
  }

  function renderRunDetail(run) {
    var box = clear($("run-detail"));
    if (!run) return;
    var mk = function (title, children) { return el("div", { cls: "box" }, [el("h4", { text: title })].concat(children)); };
    var proc = runProcedure(run);
    box.appendChild(mk("Request · " + run.instance, [el("p", { text: run.message || "–" })]));
    box.appendChild(mk((run.path === "fast" ? "Answered locally" : run.path === "deep" ? "The model's answer" : "Result") +
                       " · " + fmtMs(run.duration_ms) + (run.model_ms ? " (model " + fmtMs(run.model_ms) + ")" : "") +
                       (proc ? " · " + proc : ""), [run.reply ? EA.md(run.reply) : el("p", { text: run.error ? "failed" : "–" })]));
    var p = runs.phase;
    box.appendChild(mk(p ? "Phase " + (PHASES.indexOf(p.phase) + 1) + " " + PHASE_NAME[p.phase] + " · data" : "Phase data",
                       [p ? el("pre", { text: JSON.stringify(p.data, null, 2) }) : el("p", { cls: "muted", text: "Click a phase to see what it recorded." })]));
  }

  // -- the learning loop ------------------------------------------------------------
  function renderLoop(current) {
    var box = clear($("loop")), d = state.data;
    if (!d) return;
    var P = d.learning.procedures, T = d.totals;
    var W = Math.max(640, box.clientWidth || 940), colW = W / 4, nw = Math.min(210, colW - 70), nh = 70;
    var topY = 56, botY = 230, H = botY + nh + 8;
    var s = svg("svg", { viewBox: "0 0 " + W + " " + H, role: "img", "aria-label": "The learning loop with counts per stage" });
    var defs = svg("defs"), m = svg("marker", { id: "arrow-loop", viewBox: "0 0 10 10", refX: 9, refY: 5, markerWidth: 7, markerHeight: 7, orient: "auto-start-reverse" });
    m.appendChild(svg("path", { d: "M0,0 L10,5 L0,10 z", style: "fill:var(--text-faint)" }));
    defs.appendChild(m); s.appendChild(defs);
    var X = function (col) { return col * colW + 4; };
    var N = {
      model:     { x: X(0), y: topY, cls: "model",   title: "Model answers",       sub: "runs through the model",    n: T.deep },
      learned:   { x: X(1), y: topY, cls: "",        title: "Procedure learned",   sub: "progenitor",            n: P.progenitor },
      awaiting:  { x: X(2), y: topY, cls: "",        title: "Waits for the owner", sub: "owner decides",         n: P.awaiting_approval || 0 },
      committed: { x: X(3) + colW - nw - 8, y: topY, cls: "local", title: "Committed", sub: fmtInt(T.fast) + " local answers", n: P.committed },
      mature:    { x: X(3) + colW - nw - 8, y: botY, cls: "local", title: "Mature",    sub: "proven locally",   n: P.mature },
      retired:   { x: X(1), y: botY, cls: "retired", title: "Retired",             sub: "failed",                n: P.retired }
    };
    var mid = function (k) { var n = N[k]; return { l: [n.x, n.y + nh / 2], r: [n.x + nw, n.y + nh / 2], t: [n.x + nw / 2, n.y], b: [n.x + nw / 2, n.y + nh] }; };
    var line = function (pts) { return "M" + pts.map(function (p) { return p[0] + "," + p[1]; }).join(" L"); };
    // A label of up to two lines, centred on (x, y); anchor overrides.
    var label = function (text, x, y, maxPx, anchor) {
      var maxChars = Math.max(6, Math.floor(maxPx / 6.2)), words = text.split(" "), lines = [""];
      words.forEach(function (w) {
        var cur = lines[lines.length - 1];
        if ((cur + " " + w).trim().length > maxChars && cur) lines.push(w); else lines[lines.length - 1] = (cur + " " + w).trim();
      });
      lines.slice(0, 3).forEach(function (ln, i) {
        s.appendChild(svg("text", { cls: "flow-label", x: x, y: y + i * 13, "text-anchor": anchor || "middle", text: ln }));
      });
    };
    var arrow = function (pts) { s.appendChild(svg("path", { cls: "flow", d: line(pts), "marker-end": "url(#arrow-loop)" })); };
    // top row, left to right
    [["model", "learned", "learns from the answer"], ["learned", "awaiting", "an outcome confirms it"],
     ["awaiting", "committed", "owner approves"]].forEach(function (e) {
      var a = mid(e[0]).r, b = mid(e[1]).l;
      arrow([[a[0], a[1]], [b[0] - 2, b[1]]]);
      label(e[2], (a[0] + b[0]) / 2, a[1] + 18, b[0] - a[0] - 8);
    });
    // confirmed without owner approval: over the top
    var lt = mid("learned").t, ct = mid("committed").t;
    s.appendChild(svg("path", { cls: "flow", d: "M" + lt[0] + "," + lt[1] + " C" + lt[0] + ",34 " + ct[0] + ",34 " + ct[0] + "," + (ct[1] - 2),
                                "marker-end": "url(#arrow-loop)" }));
    label("confirmed by metrics or feedback, no owner approval needed", (lt[0] + ct[0]) / 2, 12, ct[0] - lt[0]);
    // committed -> mature, committed -> retired, mature -> retired, retired -> model
    var cb = mid("committed").b, mt = mid("mature").t;
    arrow([[cb[0], cb[1]], [mt[0], mt[1] - 2]]);
    label("fast runs without a failure", cb[0] - 8, (cb[1] + mt[1]) / 2, colW - 40, "end");
    var rr = mid("retired").r, ml = mid("mature").l;
    arrow([[ml[0], ml[1]], [rr[0] + 2, rr[1]]]);
    label("its fast runs fell below 70% success", (rr[0] + ml[0]) / 2, rr[1] + 18, ml[0] - rr[0] - 10);
    var cl = [N.committed.x + 12, N.committed.y + nh], rt = mid("retired").t;
    arrow([[cl[0], cl[1]], [rt[0] + nw / 4, rt[1] - 2]]);
    label("a fast run failed", (cl[0] + rt[0] + nw / 4) / 2 + 30, (cl[1] + rt[1]) / 2 - 4, 140, "start");
    var rl = mid("retired").l, mb = mid("model").b;
    arrow([[rl[0], rl[1]], [mb[0], rl[1]], [mb[0], mb[1] + 2]]);
    label("asked again: back to the model", mb[0] + 8, rl[1] - 8, rl[0] - mb[0] - 12, "start");
    Object.keys(N).forEach(function (k) {
      var n = N[k], g = svg("g", { cls: "loop-node " + n.cls + (current === k ? " current" : "") });
      g.appendChild(svg("rect", { x: n.x, y: n.y, width: nw, height: nh, rx: 6 }));
      g.appendChild(svg("text", { cls: "title", x: n.x + 10, y: n.y + 19, text: n.title }));
      g.appendChild(svg("text", { cls: "sub", x: n.x + 10, y: n.y + 35, text: n.sub }));
      g.appendChild(svg("text", { cls: "count", x: n.x + 10, y: n.y + 61, text: fmtInt(n.n) }));
      s.appendChild(g);
    });
    box.appendChild(s);
  }

  // The procedure a run used, or taught (older rows: from the learn phase).
  function runProcedure(run) {
    if (run.procedure || run.learned_procedure) return run.procedure || run.learned_procedure;
    var l = (run.trace || []).filter(function (p) { return p.phase === "learn"; }).pop();
    var d = l && l.data && l.data.procedure;
    return (d && (d.learned || d.merged)) || null;
  }

  function procedureStage(run, done) {
    var proc = run && runProcedure(run);
    if (!run) return done(null);
    if (!proc) return done(run.path === "deep" ? "model" : null);
    fetch("/api/profiles/" + encodeURIComponent(run.instance) + "/procedures", { credentials: "same-origin" })
      .then(function (r) { return r.ok ? r.json() : { procedures: [] }; })
      .then(function (d) {
        var p = (d.procedures || []).filter(function (x) { return x.id === proc; })[0];
        var map = { progenitor: "learned", awaiting_approval: "awaiting", committed: "committed", mature: "mature", retired: "retired" };
        done(p ? map[p.status] || null : null);
      }).catch(function () { done(null); });
  }

  function showRun(run) {
    runs.selected = run; runs.phase = null;
    renderPipeline(run); renderRunDetail(run);
    procedureStage(run, renderLoop);
  }

  function runLabel(r) {
    var d = new Date(r.ts);
    return pad(d.getHours()) + ":" + pad(d.getMinutes()) + " · " + r.instance + " · " + short(r.message, 48) + " · " +
           (r.path === "fast" ? "local" : r.escalated ? "escalated → model" : "model");
  }

  // -- history: the selected instance's events (eagent_events) ----------------
  var EVENT_TEXT = {
    "alert.opened": "Alert opened", "alert.analysed": "Alert analysed", "alert.acknowledged": "Alert acknowledged",
    "alert.resolved": "Alert resolved", "approval.requested": "Waits for the owner", "approval.decided": "Owner decided",
    "approval.expired": "Request expired", "procedure.committed": "Procedure trusted", "procedure.retired": "Procedure retired",
    "golden.finished": "Golden run", "owner.asked": "Asked by another owner", "profile.changed": "Profile changed"
  };
  function eventDetail(e) {
    var d = e.data || {};
    switch (e.type) {
      case "alert.opened": case "alert.resolved": case "alert.acknowledged":
        return d.metric ? d.metric + " = " + d.value + (d.unit ? " " + d.unit : "") : (d.detail || d.key || "");
      case "alert.analysed": return (d.analysis || d.analysis_status || "").slice(0, 400);
      case "approval.requested": return d.summary || "";
      case "approval.decided": return (d.status || "") + (d.decided_by ? " by " + d.decided_by : "") + (d.summary ? ": " + d.summary : "");
      case "procedure.committed": case "procedure.retired": return "\u201c" + (d.example || "") + "\u201d" + (d.reason ? " (" + d.reason + ")" : "");
      case "golden.finished": return d.passed + " of " + d.total + " pass" + (d.regressions && d.regressions.length ? ", regressed: " + d.regressions.join(", ") : "");
      case "owner.asked": return (d.from || "") + ": " + (d.question || "").slice(0, 200);
      case "profile.changed": return (d.fields || []).join(", ");
      default: return "";
    }
  }
  function loadHistory() {
    var box = clear($("history"));
    if (!state.instance) { box.appendChild(el("p", { cls: "muted", text: "Pick an instance (above, or on the owners map) to see its history." })); return Promise.resolve(); }
    return fetch("/api/profiles/" + encodeURIComponent(state.instance) + "/timeline?limit=60", { credentials: "same-origin" })
      .then(function (r) { return r.ok ? r.json() : null; })
      .then(function (d) {
        if (!d || !d.events.length) { box.appendChild(el("p", { cls: "muted", text: "Nothing recorded yet." })); return; }
        box.appendChild(table(["When", "What", "Detail"], d.events.map(function (e) {
          return [fmtAgo(e.at), EVENT_TEXT[e.type] || e.type, eventDetail(e)];
        }), []));
      });
  }

  function loadRuns() {
    var q = state.instance ? "&instance=" + encodeURIComponent(state.instance) : "";
    return fetch("/api/eagents/runs?limit=50" + q, { credentials: "same-origin" })
      .then(function (r) { return r.ok ? r.json() : { runs: [] }; })
      .then(function (d) {
        runs.list = d.runs || [];
        var sel = $("run-pick"), keep = runs.selected && runs.selected.id;
        clear(sel);
        runs.list.forEach(function (r) {
          var o = document.createElement("option"); o.value = r.id; o.textContent = runLabel(r); sel.appendChild(o);
        });
        var pickRun = runs.list.filter(function (r) { return r.id === keep; })[0] || runs.list[0] || null;
        if (pickRun) sel.value = pickRun.id;
        if (!runs.selected || !pickRun || pickRun.id !== runs.selected.id) showRun(pickRun);
        else procedureStage(pickRun, renderLoop);
      });
  }

  // -- waiting for the owner ----------------------------------------------------
  function decider() { var v = $("decider").value.trim(); return v || null; }

  function renderApprovals(list) {
    var box = clear($("approvals"));
    var pending = list.filter(function (a) { return a.status === "pending"; });
    var decided = list.filter(function (a) { return a.status !== "pending"; }).slice(0, 5);
    if (!pending.length) box.appendChild(el("p", { cls: "state-ok", text: "Nothing waits for an owner." }));
    pending.concat(decided).forEach(function (a) {
      var card = el("div", { cls: "approval" + (a.status === "pending" ? "" : " decided") });
      var owner = a.owner && a.owner.name ? a.owner.name : "the owner";
      var what = { write: "Change on the target", api_url: "A team asks to call a URL" }[a.kind] || "Answer without the model";
      if (a.kind === "api_url") owner = "the operator";
      card.appendChild(el("div", { cls: "alert-head" }, [
        el("span", { cls: "pill " + ({ pending: "warn", executed: "ok", approved: "ok", rejected: "err", failed: "err" }[a.status] || ""), text: a.status }),
        el("span", { cls: "what", text: what + ": " + (a.summary || "") }),
        el("span", { cls: "mono muted", text: a.instance + " · owner " + owner }),
        el("span", { cls: "when", text: a.status === "pending"
          ? "asked " + fmtAgo(a.requested_at) + (a.expires_at ? ", expires in " + fmtDur(a.expires_at - Date.now()) : "")
          : (a.decided_by ? a.decided_by + ", " : "") + fmtAgo(a.decided_at) })]));
      if (a.kind === "write" && a.action) {
        var act = a.action, body = act.body ? JSON.stringify(act.body, null, 2) : "";
        card.appendChild(el("pre", { text: (act.method || "") + " " + (act.path || "") +
          (act.query ? "  query " + JSON.stringify(act.query) : "") + (body ? "\n" + body : "") }));
      }
      if (a.result) card.appendChild(el("pre", { text: "result: " + String(a.result).slice(0, 2000) }));
      if (a.note) card.appendChild(el("div", { cls: "muted", style: "margin-top:6px", text: "note: " + a.note }));
      if (a.status === "pending") {
        var mk = function (label, cls, action) {
          var b = el("button", { cls: cls, text: label });
          b.addEventListener("click", function () {
            Array.prototype.forEach.call(card.querySelectorAll("button"), function (x) { x.disabled = true; });
            fetch("/api/eagents/approvals/" + encodeURIComponent(a.id) + "/" + action, { method: "POST",
              credentials: "same-origin", headers: { "content-type": "application/json" },
              body: JSON.stringify({ by: decider() }) }).then(load);
          });
          return b;
        };
        card.appendChild(el("div", { cls: "actions" }, [mk(a.kind === "write" ? "Approve and run" : "Approve", "approve", "approve"),
                                                        mk("Reject", "reject", "reject")]));
      }
      box.appendChild(card);
    });
  }

  // -- tools (MCP servers) -------------------------------------------------------
  function renderTools(d) {
    var box = clear($("tools"));
    if (!d.servers.length) {
      box.appendChild(el("p", { cls: "muted", text: "No MCP servers configured (tools app env mcp_servers, or EAGENT_MCP_SERVERS)." }));
      return;
    }
    var byServer = {};
    d.tools.forEach(function (t) {
      var s = byServer[t.server] || (byServer[t.server] = { read: 0, change: 0 });
      if (t.read_only) s.read++; else s.change++;
    });
    var t = el("table"), tr = el("tr");
    ["Server", "Transport", "Target", "State", "Tools (read-only / may change)", "Last error"].forEach(function (h) {
      tr.appendChild(el("th", { text: h }));
    });
    t.appendChild(el("thead", {}, [tr]));
    var body = el("tbody");
    d.servers.forEach(function (s) {
      var c = byServer[s.name] || { read: 0, change: 0 };
      body.appendChild(el("tr", {}, [el("td", { cls: "mono", text: s.name }), el("td", { text: s.transport }),
        el("td", { cls: "mono muted", text: String(s.target || "").slice(0, 80) }),
        el("td", { cls: s.status === "connected" ? "state-ok" : "state-error", text: s.status }),
        el("td", { cls: "mono", text: s.status === "connected" ? c.read + " / " + c.change : "–" }),
        el("td", { cls: "muted", text: s.error ? String(s.error).slice(0, 120) : "" })]));
    });
    t.appendChild(body);
    box.appendChild(t);
  }

  // -- component owners map ----------------------------------------------------
  var ownersMap = null;

  function loadMap() {
    return fetch("/api/eagents/map", { credentials: "same-origin" })
      .then(function (r) { return r.ok ? r.json() : null; })
      .then(function (d) { if (d) { ownersMap = d; renderMap(d); } });
  }

  // Columns: an instance's dependencies to its right (column = longest chain
  // of instances depending on it); rows in id order.
  function renderMap(d) {
    var box = $("map");
    box.innerHTML = "";
    if (!d.nodes.length) { box.appendChild(el("p", { cls: "empty", text: "No instances yet." })); return; }
    var deps = {}, byId = {};
    d.nodes.forEach(function (n) { byId[n.id] = n; deps[n.id] = []; });
    d.edges.forEach(function (e) { if (e.kind === "depends_on" && deps[e.from]) deps[e.from].push(e.to); });
    var col = {};
    function colOf(id, seen) {
      if (col[id] !== undefined) return col[id];
      if (seen[id]) return 0;                       // a cycle: stop
      seen[id] = true;
      var c = 0;
      d.nodes.forEach(function (n) { if (deps[n.id].indexOf(id) >= 0) c = Math.max(c, colOf(n.id, seen) + 1); });
      delete seen[id];
      return (col[id] = c);
    }
    d.nodes.forEach(function (n) { colOf(n.id, {}); });
    var cols = [];
    d.nodes.forEach(function (n) { (cols[col[n.id]] = cols[col[n.id]] || []).push(n); });
    var W = Math.max(box.clientWidth || 900, 320), nw = 230, nh = 64, gapY = 18;
    var gapX = cols.length > 1 ? Math.max(60, Math.min(160, (W - cols.length * nw) / (cols.length - 1))) : 0;
    var rows = Math.max.apply(null, cols.map(function (c) { return c ? c.length : 0; }));
    var width = Math.max(W, cols.length * nw + (cols.length - 1) * gapX), height = rows * (nh + gapY) + 10;
    var s = svg("svg", { width: width, height: height, role: "img",
                         "aria-label": "Component owners: " + d.nodes.length + " instances, " + d.edges.length + " links" });
    var defs = svg("defs", {});
    var mk = svg("marker", { id: "arr", viewBox: "0 0 10 10", refX: 9, refY: 5, markerWidth: 7, markerHeight: 7, orient: "auto-start-reverse" });
    mk.appendChild(svg("path", { d: "M0,0 L10,5 L0,10 z", fill: "var(--text-dim)" }));
    defs.appendChild(mk); s.appendChild(defs);
    var pos = {};
    cols.forEach(function (c, ci) {
      (c || []).forEach(function (n, ri) { pos[n.id] = { x: ci * (nw + gapX), y: 5 + ri * (nh + gapY) }; });
    });
    d.edges.forEach(function (e) {
      var a = pos[e.from], b = pos[e.to];
      if (!a || !b) return;
      var x1, x2, y1 = a.y + nh / 2, y2 = b.y + nh / 2;
      if (b.x > a.x) { x1 = a.x + nw; x2 = b.x - 2; }
      else if (b.x < a.x) { x1 = a.x; x2 = b.x + nw + 2; }
      else { x1 = a.x + nw; x2 = b.x + nw + 2; }               // same column: loop round the right
      var mx = b.x === a.x ? a.x + nw + 40 : (x1 + x2) / 2;
      s.appendChild(svg("path", { cls: e.kind === "consults" ? "consult" : "dep",
                                  d: "M" + x1 + "," + y1 + " C" + mx + "," + y1 + " " + mx + "," + y2 + " " + x2 + "," + y2,
                                  "marker-end": "url(#arr)" }));
    });
    d.nodes.forEach(function (n) {
      var p = pos[n.id], st = (n.health && n.health.state) || "unknown";
      var g = svg("g", { cls: "owner-node " + st + (state.instance === n.id ? " selected" : ""),
                         transform: "translate(" + p.x + "," + p.y + ")", tabindex: 0, role: "button",
                         "aria-label": n.name + ", " + st + (n.owner ? ", owner " + n.owner : "") });
      var title = svg("title", {});
      title.textContent = n.name + " (" + n.id + ", " + n.kind + ")" +
        (n.owner ? "\nowner: " + n.owner : "") +
        (n.health && n.health.abnormal.length ? "\n" + n.health.abnormal.join("\n") : "");
      g.appendChild(title);
      g.appendChild(svg("rect", { width: nw, height: nh }));
      var label = st === "ok" ? "\u2713 ok" : st === "abnormal" ? "! abnormal" : "? unknown";
      g.appendChild(svg("text", { cls: "state", x: nw - 10, y: 19, "text-anchor": "end", text: label }));
      g.appendChild(svg("text", { cls: "name", x: 10, y: 19, text: short(n.name, st === "abnormal" ? 17 : 22) }));
      g.appendChild(svg("text", { cls: "meta", x: 10, y: 37, text: short(n.id + " · " + n.kind, 34) }));
      g.appendChild(svg("text", { cls: "meta", x: 10, y: 54, text: short(n.owner ? "owner: " + n.owner : "no owner set", 34) }));
      var pick = function () {
        var sel = $("instance");
        var v = state.instance === n.id ? "" : n.id;
        if (!Array.prototype.some.call(sel.options, function (o) { return o.value === v; })) {
          var o = document.createElement("option"); o.value = o.textContent = v; sel.appendChild(o);
        }
        sel.value = v; sel.dispatchEvent(new Event("change"));
      };
      g.addEventListener("click", pick);
      g.addEventListener("keydown", function (ev) { if (ev.key === "Enter" || ev.key === " ") { ev.preventDefault(); pick(); } });
      s.appendChild(g);
    });
    box.appendChild(s);
    if (!d.edges.length) box.appendChild(el("p", { cls: "empty",
      text: "No dependencies yet: set \"depends_on\" (and \"consults\") in the profiles, and the owners can ask each other (ask_owner)." }));
  }

  function loadMonitoring() {
    var q = state.instance ? "&instance=" + encodeURIComponent(state.instance) : "";
    var get = function (u) { return fetch(u, { credentials: "same-origin" }).then(function (r) { return r.ok ? r.json() : null; }); };
    return Promise.all([get("/api/eagents/alerts?status=all" + q), get("/api/eagents/monitor?" + q.slice(1)),
                        get("/api/eagents/approvals?status=all" + q), get("/api/eagents/tools")])
      .then(function (res) {
        if (res[0]) renderAlerts(res[0].alerts, res[1] ? res[1].instances : []);
        if (res[1]) renderChecks(res[1].instances);
        if (res[2]) renderApprovals(res[2].approvals);
        if (res[3]) renderTools(res[3]);
      });
  }

  function render() {
    var d = state.data;
    if (!d) return;
    kpis(d); runsChart(d);
    latencyChart("fast-latency", d, "fast_p50", "var(--series-fast)", "Median answer time, locally");
    latencyChart("deep-latency", d, "deep_p50", "var(--series-deep)", "Median answer time, through the model");
    learning(d); outcomes(d); instances(d); instanceOptions(d);
    $("updated").textContent = "updated " + new Date(d.generated_at).toLocaleTimeString("en-GB");
  }

  // -- data -------------------------------------------------------------------
  // -- the cluster's nodes (GET /api/v1/cluster: the operator's; hidden when not clustered) --
  function bar(frac) {
    return el("div", { cls: "bar-track" }, [el("div", { cls: "bar-fill", style: "width:" + Math.round(Math.min(1, frac || 0) * 100) + "%" })]);
  }
  function loadNodes() {
    var get = function (u) { return fetch(u, { credentials: "same-origin" }).then(function (r) { return r.ok ? r.json() : null; }); };
    return Promise.all([get("/api/v1/cluster"), get("/api/v1/instances")]).then(function (res) {
      var c = res[0], card = $("nodes-card");
      if (!c || !c.clustered) { card.hidden = true; return; }
      card.hidden = false;
      var byNode = {};
      ((res[1] && res[1].profiles) || []).forEach(function (p) { (byNode[p.node] = byNode[p.node] || []).push(p); });
      var box = clear($("nodes"));
      c.nodes.forEach(function (n) {
        var cpus = n.cpus || 1, here = byNode[n.node] || [];
        var row = function (label, frac, text) {
          return el("div", { cls: "node-row" }, [el("span", { cls: "dim", text: label }), bar(frac), el("span", { cls: "mono", text: text })]);
        };
        var list = el("div", { cls: "muted", style: "font-size:0.84em;margin-top:6px" });
        here.slice(0, 12).forEach(function (p, i) { if (i) list.appendChild(document.createTextNode(", ")); list.appendChild(EA.instanceLink(p.id)); });
        if (here.length > 12) list.appendChild(document.createTextNode(" and " + (here.length - 12) + " more"));
        box.appendChild(el("div", { cls: "metric" + (n.up ? "" : " abnormal") }, [
          el("div", { cls: "metric-head" }, [el("span", { cls: "mono", text: (n.node === c.node ? "* " : "") + n.node }),
                                             el("span", { cls: n.up ? "state-ok" : "state-abnormal", text: n.up ? "up" : "DOWN" })]),
          el("div", { cls: "muted", style: "font-size:0.84em", text: (n.model || "no model") + " · score " + (n.score || 0).toFixed(2) +
                                                                     (n.node === c.next_instance_on ? " · the next new instance goes here" : "") }),
          row("model calls", n.model_inflight / (n.model_slots || 1), n.model_inflight + "/" + n.model_slots),
          row("jobs", n.jobs_running / (n.job_slots || 1), n.jobs_running + "/" + n.job_slots),
          row("cpu load", (n.load1 || 0) / cpus, (n.load1 || 0).toFixed(1) + "/" + cpus),
          el("div", { cls: "muted", style: "font-size:0.84em", text: Math.round((n.mem_available_mb || 0) / 1024) + " GB free · " +
            (n.model_calls || 0) + " model calls run (" + (n.model_calls_for_peers || 0) + " for the other node), " + (n.model_calls_sent || 0) + " sent away" }),
          el("div", { style: "margin-top:4px" }, [el("span", { cls: "dim", text: here.length + " instance" + (here.length === 1 ? "" : "s") })]), list]));
      });
    });
  }

  function load() {
    var view = $("view"), err = $("error");
    view.classList.add("loading-data");             // hold the previous render
    var q = "window=" + encodeURIComponent(state.window) + (state.instance ? "&instance=" + encodeURIComponent(state.instance) : "");
    fetch("/api/eagents/stats?" + q, { credentials: "same-origin", headers: { accept: "application/json" } })
      .then(function (r) {
        if (r.status === 401) { EA.toLogin(); throw new Error("Not signed in: opening the sign-in page…"); }
        if (!r.ok) throw new Error("The statistics could not be loaded (HTTP " + r.status + ").");
        return r.json();
      })
      .then(function (d) { state.data = d; err.hidden = true; render(); return Promise.all([loadMonitoring(), loadRuns(), loadMap(), loadHistory(), loadNodes()]); })
      .catch(function (e) { err.textContent = e.message; err.hidden = false; })
      .then(function () { view.classList.remove("loading-data"); });
  }

  function remember() {
    try { localStorage.setItem("eagents.window", state.window); } catch (e) { /* storage may be off */ }
    var h = "#window=" + state.window + (state.instance ? "&instance=" + encodeURIComponent(state.instance) : "");
    if (location.hash !== h) history.replaceState(null, "", h);
  }

  // who is looking: a client team sees its own instances only (the server
  // keeps to its prefix); the operator's pages and decisions are hidden
  function whoami() {
    fetch("/api/whoami", { credentials: "same-origin" }).then(function (r) { return r.ok ? r.json() : null; })
      .then(function (w) {
        if (!w) return;
        // a person's token records the decider: no name to type
        if (w.person) {
          document.body.classList.add("named");
          // signed in with Gitea (or a personal token): a way out
          var out = el("a", { href: "/auth/logout", text: "Sign out " + w.person });
          document.querySelector(".topnav").appendChild(out);
        }
        if (w.role !== "client") return;
        document.body.classList.add("team-view");
        if (w.may_decide) document.body.classList.add("may-decide");
        var b = $("team-badge");
        b.textContent = (w.person ? w.person + " · " : "") + w.name + " · " + w.prefix + "…";
        b.hidden = false;
      }).catch(function () { /* the operator's view */ });
  }

  function init() {
    whoami();
    var h = new URLSearchParams(location.hash.slice(1));
    var saved = null;
    try { saved = localStorage.getItem("eagents.window"); } catch (e) { /* ignore */ }
    state.window = h.get("window") || saved || "24h";
    state.instance = h.get("instance") || "";
    Array.prototype.forEach.call(document.querySelectorAll("#windows button"), function (b) {
      b.setAttribute("aria-pressed", String(b.dataset.window === state.window));
      b.addEventListener("click", function () {
        state.window = b.dataset.window;
        Array.prototype.forEach.call(document.querySelectorAll("#windows button"), function (o) {
          o.setAttribute("aria-pressed", String(o === b));
        });
        remember(); load();
      });
    });
    var who = $("decider");
    try { who.value = localStorage.getItem("eagents.decider") || ""; } catch (e) { /* ignore */ }
    who.addEventListener("change", function () {
      try { localStorage.setItem("eagents.decider", who.value.trim()); } catch (e) { /* ignore */ }
    });
    $("run-pick").addEventListener("change", function () {
      var id = $("run-pick").value;
      showRun(runs.list.filter(function (r) { return r.id === id; })[0] || null);
    });
    var sel = $("instance");
    if (state.instance) {
      var o = document.createElement("option"); o.value = o.textContent = state.instance; sel.appendChild(o); sel.value = state.instance;
    }
    sel.addEventListener("change", function () { state.instance = sel.value; remember(); load(); });
    var t;
    window.addEventListener("resize", function () { clearTimeout(t); t = setTimeout(function () {
      render(); renderPipeline(runs.selected); procedureStage(runs.selected, renderLoop);
      if (ownersMap) renderMap(ownersMap);
    }, 150); });
    load();
    setInterval(function () { if (!document.hidden) load(); }, REFRESH_MS);
  }

  init();
})();
