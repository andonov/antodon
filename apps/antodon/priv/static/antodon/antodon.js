// SPDX-FileCopyrightText: 2026 The Antodon authors
// SPDX-License-Identifier: Apache-2.0
//
// antodon.js — the security console (/antodon). Plain JavaScript, no build
// step and nothing from outside the node. Data only ever reaches the page as
// text (textContent), never as HTML.
"use strict";

const SEV = { 1: "Informational", 2: "Low", 3: "Medium", 4: "High", 5: "Critical" };
const API = "/api/v1";
const $ = (id) => document.getElementById(id);

// -- small DOM helper: el("tag.class", {attrs}, children...) --------------------
function el(spec, attrs, ...kids) {
  const [tag, ...cls] = spec.split(".");
  const n = document.createElement(tag || "div");
  if (cls.length) n.className = cls.join(" ");
  if (attrs !== undefined && attrs !== null && (typeof attrs !== "object" || attrs instanceof Node || Array.isArray(attrs))) {
    kids.unshift(attrs); attrs = null;
  }
  for (const [k, v] of Object.entries(attrs || {})) {
    if (v === null || v === undefined || v === false) continue;
    if (k.startsWith("on")) n.addEventListener(k.slice(2), v);
    else if (k === "text") n.textContent = v;
    else n.setAttribute(k, v === true ? "" : v);
  }
  for (const k of kids.flat()) {
    if (k === null || k === undefined || k === false) continue;
    n.append(k instanceof Node ? k : document.createTextNode(String(k)));
  }
  return n;
}

// -- API ---------------------------------------------------------------------
async function get(path) {
  const r = await fetch(API + path, { credentials: "same-origin", headers: { accept: "application/json" } });
  const body = await r.json().catch(() => ({}));
  if (!r.ok) throw new Error(body.error || ("HTTP " + r.status));
  return body;
}
async function post(path, data, base) {
  const r = await fetch((base || API) + path, {
    method: "POST", credentials: "same-origin",
    headers: { "content-type": "application/json", accept: "application/json" },
    body: JSON.stringify(data || {}),
  });
  const body = await r.json().catch(() => ({}));
  if (!r.ok) throw new Error(body.error || ("HTTP " + r.status));
  return body;
}

function toast(msg, bad) {
  const t = $("toast");
  t.textContent = msg; t.className = "toast" + (bad ? " bad" : ""); t.hidden = false;
  clearTimeout(toast.t); toast.t = setTimeout(() => { t.hidden = true; }, bad ? 7000 : 3500);
}
async function act(btn, fn, ok) {
  btn.disabled = true;
  try { await fn(); if (ok) toast(ok); route(); }
  catch (e) { toast(e.message, true); }
  finally { btn.disabled = false; }
}

// -- formatting --------------------------------------------------------------
const when = (ms) => ms ? new Date(ms).toLocaleString() : "—";
function ago(ms) {
  if (!ms) return "—";
  const s = Math.round((Date.now() - ms) / 1000);
  if (s < 0) return "in " + dur(-s);
  return dur(s) + " ago";
}
function dur(s) {
  if (s < 60) return s + " s";
  if (s < 3600) return Math.round(s / 60) + " min";
  if (s < 86400) return Math.round(s / 3600) + " h";
  return Math.round(s / 86400) + " d";
}
const sev = (n) => el("span.sev.sev-" + (n || 1), SEV[n] || "Unknown");
const dot = (state) => el("span.dot." + state);
// head: ["Label", ...] or [["Label", "class"], ...] (e.g. "hide-sm": hidden on phones)
function table(head, rows, empty) {
  if (!rows.length) return el("div.empty", empty || "Nothing here.");
  return el("div.table-wrap", el("table", el("thead", el("tr", head.map((h) =>
    Array.isArray(h) ? el("th." + h[1], h[0]) : el("th", h)))), el("tbody", rows)));
}
// "src_endpoint.ip=203.0.113.5,user.name=root" → "203.0.113.5, user root"
function about(entity) {
  return String(entity || "").split(",").map((p) => p
    .replace(/^src_endpoint\.ip=/, "").replace(/^dst_endpoint\.ip=/, "to ")
    .replace(/^user\.name=/, "user ").replace(/^actor\.user\.name=/, "by ")).join(", ");
}
function ipOf(f) {
  const ev = (f.evidence || []).find((e) => e.src_ip);
  if (ev) return ev.src_ip;
  const m = /src_endpoint\.ip=([0-9a-fA-F:.]+)/.exec(f.entity || "");
  return m ? m[1] : (/^[0-9a-fA-F:.]+$/.test(f.entity || "") && (f.entity || "").match(/[.:]/) ? f.entity : null);
}

// -- header status -------------------------------------------------------------
function headerState(o) {
  const s = $("state");
  const open = o.findings.by_severity || {};
  const high = (open["4"] || 0) + (open["5"] || 0);
  const down = Object.values(o.sources || {}).filter((x) => x.state !== "ok").length;
  let text = "Protected", cls = "ok";
  if (o.guard && o.guard.kill_switch) { text = "Kill switch on: automation stopped"; cls = "bad"; }
  else if (high) { text = high + " high or critical finding" + (high > 1 ? "s" : ""); cls = "bad"; }
  else if (o.guard && o.guard.paused) { text = "Automation paused"; cls = "warn"; }
  else if (down) { text = down + " log source" + (down > 1 ? "s" : "") + " not reporting"; cls = "warn"; }
  else if (o.findings.open) { text = o.findings.open + " open finding" + (o.findings.open > 1 ? "s" : ""); cls = "warn"; }
  s.textContent = text; s.className = "state " + cls;
  $("nav-findings").textContent = o.findings.open || "";
  $("nav-approvals").textContent = o.approvals.pending || "";
  if (o.source_url) $("source").href = o.source_url;
  if (o.signed_in) { $("who-name").textContent = o.signed_in; $("who").hidden = false; }
  if (o.host) $("host").textContent = o.host;
}

// -- pages ---------------------------------------------------------------------
async function overview(main) {
  const o = await get("/overview");
  headerState(o);
  const bySev = o.findings.by_severity || {};
  const total = Object.values(bySev).reduce((a, b) => a + b, 0);
  const bar = el("div.sevbar", [5, 4, 3, 2, 1].filter((s) => bySev[s]).map((s) =>
    el("span", { style: "width:" + (100 * bySev[s] / total) + "%;background:var(--sev" + s + ")",
                 title: SEV[s] + ": " + bySev[s] })));
  const blocks = (o.firewall.blocks || []);
  const g = o.guard || {};
  main.append(
    el("div.kpis",
      el("div.kpi" + ((bySev["4"] || bySev["5"]) ? ".alert" : ""), el("div.n", o.findings.open), el("div.l", "open findings"), total ? bar : null),
      el("div.kpi" + (o.approvals.pending ? ".alert" : ""), el("div.n", o.approvals.pending), el("div.l", "waiting for your approval")),
      el("div.kpi", el("div.n", blocks.length), el("div.l", "addresses blocked")),
      eventsKpi(o.events.counts || {}),
      el("div.kpi", el("div.n", g.automatic_last_hour ?? "—"), el("div.l", "automatic actions this hour (of " + (g.limit_per_hour ?? "—") + ")")),
    ),
    el("div.grid",
      el("section.card.wide", el("h2", "Latest findings"),
        findingRows(o.findings.latest || [], "No open findings.")),
      el("section.card", el("h2", "Automation"), guardCard(g)),
      el("section.card", el("h2", "Log sources"), sourcesCard(o.sources || {})),
      el("section.card", el("h2", "Detection"), detectionCard(o)),
      el("section.card", el("h2", "Waiting for you"),
        (o.approvals.latest || []).length
          ? el("div", (o.approvals.latest || []).map((a) => el("p", el("a", { href: "#approvals" }, a.summary || a.kind))))
          : el("div.empty", "Nothing waits for approval.")),
    ),
  );
}
const fmtNum = (n) => (typeof n === "number") ? n.toLocaleString() : "—";
function eventsKpi(c) {
  const lost = (c.lost || 0) + (c.busy || 0);
  return el("div.kpi" + (lost ? ".alert" : ""), el("div.n", fmtNum(c.stored)),
    el("div.l", "events stored since start" + (lost ? "; " + fmtNum(lost) + " could not be stored" : "")));
}

function guardCard(g) {
  if (g.running === false) return el("div.empty", "The response stage is not running.");
  const on = !!g.kill_switch;
  const wrap = el("div",
    el("p", dot(on ? "bad" : g.paused ? "warn" : "ok"),
      on ? "Kill switch on: nothing runs automatically; actions wait for your approval."
         : g.paused ? "Paused: " + (g.paused_reason || "") : "Automatic actions allowed where a component's policy says so."),
    g.kill_switch_at ? el("p.muted", (on ? "Turned on " : "Turned off ") + ago(g.kill_switch_at) + (g.kill_switch_by ? " by " + g.kill_switch_by : "")) : null);
  const row = el("div.row");
  if (on) {
    row.append(el("button.primary", { onclick: (e) => act(e.target, () => post("/guard/kill_switch_off"), "Kill switch off") }, "Turn kill switch off"));
  } else {
    row.append(
      el("button.danger", { onclick: (e) => act(e.target, () => post("/guard/kill_switch_on"), "Kill switch on") }, "Kill switch"),
      el("button", { title: "Also remove every active block",
                     onclick: (e) => { if (confirm("Stop all automatic actions and remove every active block?"))
                                         act(e.target, () => post("/guard/kill_switch_on", { rollback: true }), "Kill switch on, blocks removed"); } },
         "Kill switch + remove blocks"));
    if (g.paused) row.append(el("button.primary", { onclick: (e) => act(e.target, () => post("/guard/resume"), "Automation resumed") }, "Resume automation"));
  }
  wrap.append(row);
  return wrap;
}

function sourcesCard(src) {
  const names = { journald: "System journal (logins, sudo, accounts)", proc: "Processes", sockets: "Network sockets", packages: "Packages" };
  const rows = Object.entries(src).map(([k, v]) => el("tr",
    el("td", dot(v.state === "ok" ? "ok" : v.state === "down" ? "bad" : "warn"), names[k] || k),
    el("td.muted", v.state === "ok" ? (v.last_ms || v.last_event_ms ? ago(v.last_ms || v.last_event_ms) : "ok") : (v.reason || v.state))));
  return table(["Source", "Last seen"], rows, "No sources configured.");
}

function detectionCard(o) {
  const r = o.detection.rules || {}, i = o.detection.indicators || {};
  const m = o.model || {};
  return el("div.detail", el("dl",
    el("dt", "Rules"), el("dd", (r.rules ?? "—") + " rules, " + (r.correlations ?? "—") + " correlations" +
                       ((r.refused || []).length ? ", " + r.refused.length + " refused" : "")),
    el("dt", "Threat lists"), el("dd", (i.indicators ?? "—") + " indicators from " + ((i.sources || []).length) + " list(s)"),
    el("dt", "Model"), el("dd", m.configured ? (m.model + " at " + m.base_url) : "None: prepared explanations are used"),
    el("dt", "Audit log"), el("dd", o.audit && o.audit.records !== undefined ? o.audit.records + " records" : "off"),
    el("dt", "Components"), el("dd", (o.components || []).map((c) => c.id).join(", ") || "none yet"),
  ));
}

function findingRows(fs, empty) {
  return table(["Severity", "Finding", ["Component", "hide-sm"], "About", ["Seen", "hide-sm"], ["Last", "hide-sm"]],
    fs.map((f) => el("tr.click", { onclick: () => { location.hash = "#finding/" + encodeURIComponent(f.id); } },
      el("td", sev(f.severity_id)),
      el("td", f.title || f.key, f.verdict ? el("span.chip", f.verdict.replace("_", " ")) : null),
      el("td.muted.hide-sm", f.instance),
      el("td.mono.nowrap", about(f.entity)),
      el("td.hide-sm", (f.occurrences || 1) + "×"),
      el("td.muted.hide-sm", ago(f.last_seen || f.opened_at)))), empty);
}

async function findings(main) {
  const p = new URLSearchParams(location.hash.split("?")[1] || "");
  const status = p.get("status") || "open", min = p.get("min") || "1";
  const r = await get("/findings?status=" + status + "&min_severity=" + min);
  const setq = (k, v) => { p.set(k, v); location.hash = "#findings?" + p.toString(); };
  main.append(el("section.card",
    el("div.filters",
      el("label", "Show", el("select", { onchange: (e) => setq("status", e.target.value) },
        el("option", { value: "open", selected: status === "open" }, "Open"),
        el("option", { value: "all", selected: status === "all" }, "All, including resolved"))),
      el("label", "At least", el("select", { onchange: (e) => setq("min", e.target.value) },
        [1, 2, 3, 4, 5].map((s) => el("option", { value: s, selected: String(s) === min }, SEV[s]))))),
    findingRows(r.findings, status === "open" ? "No open findings." : "No findings.")));
}

async function finding(main, id) {
  const { finding: f } = await get("/findings/" + encodeURIComponent(id));
  const ip = ipOf(f);
  const att = f.attack || {};
  const note = el("input", { placeholder: "Note (optional)", maxlength: 500, size: 30 });
  const verdict = (v, label, ok) => el("button" + (v === "true_positive" ? ".danger" : ""), {
    onclick: (e) => act(e.target, () => post("/findings/" + encodeURIComponent(f.id) + "/" + v, { note: note.value || undefined }), ok) }, label);
  const hours = el("select", [1, 24, 168, 720].map((h) => el("option", { value: h, selected: h === 24 }, h === 1 ? "1 hour" : h === 24 ? "24 hours" : h === 168 ? "7 days" : "30 days")));
  main.append(
    el("a.back", { href: "#findings" }, "← Findings"),
    el("section.card.detail",
      el("div.row", sev(f.severity_id), el("h2", { style: "margin:0" }, f.title || f.key)),
      f.description ? el("p", f.description) : null,
      f.analysis ? el("div", el("h3", "Explanation"), el("p", { style: "white-space:pre-wrap" }, f.analysis)) : null,
      el("dl",
        el("dt", "Component"), el("dd", f.instance),
        el("dt", "About"), el("dd.mono", about(f.entity) || "—"),
        el("dt", "Status"), el("dd", f.status + (f.verdict ? " — " + f.verdict.replace("_", " ") + (f.verdict_by ? " (" + f.verdict_by + ")" : "") : "")),
        el("dt", "Raised"), el("dd", (f.occurrences || 1) + " time(s); first " + when(f.opened_at) + ", last " + when(f.last_seen || f.opened_at)),
        el("dt", "Confidence"), el("dd", (f.confidence ?? "—") + " %"),
        el("dt", "ATT&CK"), el("dd", (att.techniques || []).map((t) => el("a.chip", { href: "https://attack.mitre.org/techniques/" + t.replace(".", "/") + "/", target: "_blank", rel: "noopener" }, t)),
                                    (att.tactics || []).map((t) => el("span.chip", t.replace(/_/g, " "))),
                                    !(att.techniques || []).length && !(att.tactics || []).length ? "—" : null),
        el("dt", "Detection"), el("dd.mono", f.detection ? (f.detection.id + " (" + f.detection.kind + ")") : "—"),
      ),
      el("h3", "Act"),
      f.status !== "resolved" ? el("div.row",
        ip ? el("span.row", el("button.primary", { onclick: (e) => act(e.target, () => post("/firewall/block", { ip, hours: Number(hours.value), reason: f.title, component: f.instance }), "Blocked " + ip) }, "Block " + ip), "for", hours) : null,
        verdict("true_positive", "Real attack", "Marked as a real attack"),
        verdict("false_positive", "False alarm", "Marked as a false alarm"),
        verdict("resolved", "Resolved", "Resolved"),
        note) : el("p.muted", "Resolved " + when(f.resolved_at) + (f.verdict_note ? ": " + f.verdict_note : "")),
      el("h3", "Evidence (newest first)"),
      table(["Time", "Message", "Source", "User"], (f.evidence || []).map((e) => el("tr",
        el("td.muted", when(e.time)), el("td.mono", e.message || ""), el("td.mono", e.src_ip || ""), el("td", e.user || ""))), "No evidence kept."),
      el("p", el("a", { href: "#events?ip=" + encodeURIComponent(ip || "") + "&minutes=1440" }, ip ? "All events from " + ip + " in the last day →" : "")),
    ));
}

async function approvals(main) {
  const [pend, all] = await Promise.all([get("/approvals?status=pending"), get("/approvals?status=all")]);
  const decide = (a, d) => (e) => act(e.target, () => post("/approvals/" + encodeURIComponent(a.id) + "/" + d, {}), d === "approve" ? "Approved" : "Rejected");
  // an action's details: in its action since eAgent 0.6.0 (before: on the approval)
  const det = (a) => a.details || (a.action && a.action.details) || null;
  const card = (a) => el("section.card.detail",
    el("h2", a.summary || a.kind),
    el("dl",
      el("dt", "Component"), el("dd", a.instance),
      det(a) ? [el("dt", "Target"), el("dd.mono", det(a).target),
                   el("dt", "Effect"), el("dd", det(a).effect),
                   el("dt", "Undo"), el("dd", det(a).rollback),
                   el("dt", "Tier"), el("dd", String(det(a).tier || "").toUpperCase()),
                   el("dt", "Why"), el("dd", det(a).reason || det(a).policy || "—")] : null,
      el("dt", "Asked"), el("dd", when(a.requested_at)),
      el("dt", "Expires"), el("dd", a.expires_at ? when(a.expires_at) + " (" + ago(a.expires_at) + "); not decided by then, it never runs" : "—")),
    el("div.row", { style: "margin-top:10px" },
      el("button.primary", { onclick: decide(a, "approve") }, "Approve"),
      el("button", { onclick: decide(a, "reject") }, "Reject")));
  const decided = all.approvals.filter((a) => a.status !== "pending").slice(0, 30);
  main.append(
    el("h2", "Waiting for you"),
    pend.approvals.length ? el("div.grid", pend.approvals.map(card)) : el("div.card.empty", "Nothing waits for approval."),
    el("h2", { style: "margin-top:18px" }, "Decided"),
    el("section.card", table(["Decided", "Request", "Component", "Outcome", "By"], decided.map((a) => el("tr",
      el("td.muted", when(a.decided_at)), el("td", a.summary || a.kind), el("td.muted", a.instance),
      el("td", a.status), el("td", a.decided_by || "—"))), "Nothing decided yet.")));
}

async function firewall(main) {
  const [fw, na] = await Promise.all([get("/firewall"), get("/netaudit").catch((e) => ({ error: e.message }))]);
  const ip = el("input", { placeholder: "IP address", required: true, size: 22 });
  const hours = el("input", { type: "number", min: 1, max: 720, value: 24, style: "width:80px" });
  const reason = el("input", { placeholder: "Reason", size: 30 });
  const verified = {};
  (fw.verifications || []).forEach((v) => { if (!verified[v.ip]) verified[v.ip] = v; });
  main.append(
    el("section.card",
      el("h2", "Block an address"),
      el("form.filters", { onsubmit: (e) => { e.preventDefault(); act(e.submitter || e.target, () => post("/firewall/block", { ip: ip.value.trim(), hours: Number(hours.value), reason: reason.value || undefined }), "Blocked " + ip.value); } },
        el("label", "Address", ip), el("label", "Hours", hours), el("label", "Reason", reason), el("button.primary", { type: "submit" }, "Block")),
      el("p.muted", "Your own requests run at once. The helper refuses addresses of your own live sessions, loopback and the never-block list.")),
    el("section.card", { style: "margin-top:12px" },
      el("h2", "Blocked now ", el("span.muted", fw.helper === "ok" ? "" : "(helper: " + fw.helper + ")")),
      table(["Address", "Direction", "Since", "Ends", "Reason", "Effect", ""], (fw.blocks || []).map((b) => {
        const v = verified[b.ip];
        return el("tr",
          el("td.mono", b.ip), el("td", b.direction), el("td.muted", ago(b.created_at * 1000)),
          el("td.muted", ago(b.expires_at * 1000)), el("td", b.reason || ""),
          el("td", v ? [dot(v.outcome === "effective" ? "ok" : v.outcome === "not_effective" ? "bad" : "warn"),
                        v.outcome.replace("_", " ") + (v.failed_attempts_after ? " (" + v.failed_attempts_after + " failures after)" : "")] : el("span.muted", "not checked yet")),
          el("td", el("button", { onclick: (e) => act(e.target, () => post("/firewall/unblock", { ip: b.ip }), "Unblocked " + b.ip) }, "Unblock")));
      }), "No address is blocked.")),
    netaudit(na));
}

// -- the firewall and routing audit (netaudit) ------------------------------------
const REACH = { internet: "reachable from the internet", probably_internet: "probably reachable from the internet",
                blocked_in_forward: "blocked in FORWARD", local_only: "local only", no_dnat: "no DNAT rule",
                no_public_ipv4: "no public IPv4", no_container_address: "no address" };
const step = (d) => d ? d.chain + " " + (d.rule === "policy" ? "policy" : "#" + d.rule) + " " + (d.target || "") : "";
function netaudit(r) {
  const run = el("button.primary", { onclick: (e) => act(e.target, () => post("/netaudit/run", {}), "Audit done") }, "Audit now");
  const head = el("h2", "Firewall and routing audit ", el("span.muted", r.at ? when(r.at) + (r.took_ms ? " (" + r.took_ms + " ms)" : "") : "not run yet"));
  const wrap = (...kids) => el("section.card", { style: "margin-top:12px" }, el("div.filters", head, run), ...kids);
  if (r.error) return wrap(el("p", el("span.dot.bad"), "The network could not be read: " + r.error));
  if (!r.at) return wrap(el("p.muted", "Every chain (IPv4, IPv6, nftables), the routes, the listening ports and each Docker container's published ports, checked for holes. It runs every 15 minutes."));
  const pub = r.public || {};
  const errs = Object.entries(r.errors || {});
  const ch = r.chains || {};
  const chainRows = [];
  for (const [fam, k] of [["IPv4", "v4"], ["IPv6", "v6"]]) {
    for (const [t, cs] of Object.entries(ch[k] || {}).sort()) {
      for (const c of cs) {
        chainRows.push(el("details", el("summary", el("span.mono", fam + " " + t + "/" + c.chain), " ",
            el("span.muted", (c.policy ? "policy " + c.policy + ", " : "") + c.count + " rule" + (c.count === 1 ? "" : "s"))),
          c.rules.length ? el("pre.mono", c.rules.map((x) => "#" + x.n + "  " + x.raw).join("\n")) : null));
      }
    }
  }
  return wrap(
    el("p.muted", "Public side: " + ((pub.interfaces || []).join(", ") || "no default route") + "  " + [...(pub.v4 || []), ...(pub.v6 || [])].join(" ")),
    errs.length ? el("p", el("span.dot.warn"), "Not read: " + errs.map(([k, v]) => k + " (" + v + ")").join("; ")) : null,
    el("h3", "Holes and risks"),
    table(["Severity", "What", ["What to do", "hide-sm"]], (r.findings || []).map((f) =>
      el("tr", el("td", sev(f.severity)), el("td", f.title, el("div.muted", f.detail)), el("td.hide-sm", f.recommendation))),
      "No hole found."),
    el("h3", "Listening on public addresses"),
    table(["Port", "Address", "From the internet", ["Decided by", "hide-sm"]], (r.exposures || []).map((x) =>
      el("tr", el("td.mono", x.proto + "/" + x.port + " ", el("span.muted", x.class)), el("td.mono", x.address),
         el("td", dot(x.status === "exposed" ? "bad" : x.status === "unsure" ? "warn" : "ok"), x.status),
         el("td.mono.hide-sm", step(x.decided_by)))), "Nothing listens on a public address."),
    el("h3", "Docker"),
    (r.docker || {}).available ? table(["Container", "Networks (route from the host)", "Published"], (r.containers || []).map((c) =>
      el("tr",
        el("td", c.name, el("div.muted", (c.image || "") + " · " + (c.state || "") + " · " + c.network_mode),
           c.privileged ? el("span.chip", "privileged") : null),
        el("td.mono", (c.networks || []).filter((n) => n.address).map((n) =>
          el("div", n.name + " " + n.address + " " + (n.route ? "via " + n.route.dev : "(no route)")))),
        el("td", (c.ports || []).map((p) => el("div",
          el("span.mono", (p.host_ip || "") + ":" + p.host_port + " → " + p.container_port + "/" + p.proto + " "),
          dot(p.reach === "internet" ? "bad" : p.reach === "probably_internet" ? "warn" : "ok"), REACH[p.reach] || p.reach,
          p.host_input_would && p.host_input_would !== "accept" ? el("span.muted", " (past the host firewall)") : null)),
          (c.rules || []).length ? el("details", el("summary.muted", c.rules.length + " rule(s) name it"),
            el("pre.mono", c.rules.map((x) => x.table + "/" + x.chain + " #" + x.rule + "  " + x.raw).join("\n"))) : null))),
      "No containers.") : el("p.muted", "Not read: " + ((r.docker || {}).reason || "no Docker")),
    el("h3", "Routes (main table)"),
    table(["Destination", "Gateway", "Device"], [...((r.routes || {}).v4 || []), ...((r.routes || {}).v6 || [])].map((x) =>
      el("tr", el("td.mono", x.dst), el("td.mono", x.gateway || ""), el("td.mono", x.dev || ""))), "No routes read."),
    el("h3", "Every chain"),
    chainRows.length ? el("div", chainRows) : el("p.muted", "No iptables rules read."),
    (ch.nft_other || []).length ? el("p.muted", "nftables' own tables: " + ch.nft_other.map((n) =>
      n.family + " " + n.table + "/" + n.chain + " (hook " + n.hook + ", policy " + (n.policy || "—") + ")").join("; ")) : null);
}

async function events(main) {
  const p = new URLSearchParams(location.hash.split("?")[1] || "");
  const f = {};
  const field = (k, ph, size) => (f[k] = el("input", { value: p.get(k) || "", placeholder: ph, size: size || 14 }));
  const sel = (k, opts) => (f[k] = el("select", opts.map(([v, l]) => el("option", { value: v, selected: (p.get(k) || "") === v }, l))));
  const form = el("form.filters", { onsubmit: (e) => {
      e.preventDefault();
      const q = new URLSearchParams();
      for (const [k, n] of Object.entries(f)) if (n.value) q.set(k, n.value);
      location.hash = "#events?" + q.toString();
    } },
    el("label", "Address", field("ip", "203.0.113.5")),
    el("label", "User", field("user", "root", 10)),
    el("label", "Words", field("text", "Failed password", 18)),
    el("label", "Kind", sel("class", [["", "Any"], ["authentication", "Logins"], ["account_change", "Accounts"], ["group_management", "Groups"], ["process", "Processes"], ["network", "Network"], ["package", "Packages"], ["finding", "Findings"]])),
    el("label", "Outcome", sel("outcome", [["", "Any"], ["failure", "Failed"], ["success", "Succeeded"]])),
    el("label", "Last", sel("minutes", [["60", "hour"], ["1440", "day"], ["10080", "7 days"], ["43200", "30 days"]])),
    el("button.primary", { type: "submit" }, "Search"));
  const q = new URLSearchParams(p);
  if (!q.get("minutes")) q.set("minutes", "60");
  q.set("limit", "200");
  const out = el("div");
  main.append(el("section.card", form, out));
  const r = await get("/events?" + q.toString());
  const cls = { 3002: "Login", 3001: "Account", 3006: "Group", 1007: "Process", 4001: "Network", 6002: "Package", 2004: "Finding" };
  out.append(
    el("p.muted", r.events.length + " event(s)" + (r.more ? ", more match: narrow the search" : "") + ", newest first. Click one for all its fields."),
    table(["Time", "Kind", "Outcome", "Message", "Address", "User", "Component"], r.events.map((e) => {
      const tr = el("tr.click",
        el("td.muted", when(e.time)), el("td", cls[e.class_uid] || e.class_uid),
        el("td", e.status_id === 2 ? el("span", dot("bad"), "failed") : e.status_id === 1 ? "ok" : ""),
        el("td.mono", e.message || ""), el("td.mono", (e.src_endpoint && e.src_endpoint.ip) || ""),
        el("td", (e.user && e.user.name) || ""), el("td.muted", (e.unmapped && e.unmapped.antodon && e.unmapped.antodon.component) || ""));
      tr.addEventListener("click", () => {
        if (tr.nextSibling && tr.nextSibling.classList.contains("json")) { tr.nextSibling.remove(); return; }
        tr.after(el("tr.json", el("td", { colspan: 7 }, el("pre", JSON.stringify(e, null, 2)))));
      });
      return tr;
    }), "No events match."));
}

async function audit(main) {
  const r = await get("/audit?limit=200");
  const result = el("span.muted");
  const verify = el("button.primary", { onclick: async (e) => {
      e.target.disabled = true;
      try {
        const v = await post("/audit/verify");
        result.replaceChildren(v.ok ? [dot("ok"), "Chain intact: " + v.records + " records, head " + v.head.hash.slice(0, 16) + "…"]
                                    : [dot("bad"), "Broken at record " + v.problem.seq + ": " + v.problem.reason]);
      } catch (err) { toast(err.message, true); }
      e.target.disabled = false;
    } }, "Verify the chain");
  main.append(el("section.card",
    el("div.row", el("h2", { style: "margin:0" }, "Audit log"), verify, result),
    el("p.muted", "Every approval, action, kill-switch change, profile change and content load, hash-chained: an edited, removed or reordered record breaks the chain."),
    table(["#", "Time", "Who", "What", "On", "Details"], r.records.slice().reverse().map((a) => el("tr",
      el("td.muted", a.seq), el("td.muted", when(a.ts)), el("td", a.actor || "—"), el("td.mono", a.action),
      el("td.mono", a.object || ""), el("td.mono", summary(a.data)))), "No records yet.")));
}
function summary(d) {
  if (!d || typeof d !== "object") return "";
  const s = JSON.stringify(d);
  return s.length > 160 ? s.slice(0, 160) + "…" : s;
}

// -- routing -------------------------------------------------------------------
const PAGES = { overview, findings, approvals, firewall, events, audit };
let timer = null;
async function route() {
  const h = location.hash.replace(/^#/, "") || "overview";
  const [path] = h.split("?");
  const [name, arg] = path.split("/");
  document.querySelectorAll(".tabs a[data-tab]").forEach((a) =>
    a.classList.toggle("on", a.dataset.tab === (name === "finding" ? "findings" : name)));
  const main = el("main", { id: "main", tabindex: "-1" });
  try {
    if (name === "finding" && arg) await finding(main, decodeURIComponent(arg));
    else await (PAGES[name] || overview)(main);
  } catch (e) {
    main.append(el("div.card", el("h2", "Cannot load this page"), el("p", e.message)));
  }
  $("main").replaceWith(main);
  clearTimeout(timer);
  if ((PAGES[name] || overview) === overview) timer = setTimeout(route, 15000);
  else get("/overview").then(headerState).catch(() => {});
}
$("signout").addEventListener("click", async () => {
  try { await post("/owner/logout", {}, "/auth"); } catch (e) { /* signed out anyway */ }
  location.replace("/auth/owner/login");
});
window.addEventListener("hashchange", route);
route();
