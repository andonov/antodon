// The admin pages in a real browser (Chromium): signing in and out, the instances directory,
// every page without a script error, a phone's width. Run by ci/browser/test.sh against a fresh node.
//   BASE   eagent's address (default http://127.0.0.1:8080)
//   TOKEN  the operator's token (never printed)
const { chromium } = require("playwright");
const BASE = process.env.BASE || "http://127.0.0.1:8080";
const TOKEN = process.env.TOKEN;
let failed = 0;
const ok = (cond, what) => { console.log((cond ? "ok   " : "FAIL ") + what); if (!cond) failed++; };

async function page(ctx, errors) {
  const p = await ctx.newPage();
  p.on("pageerror", e => errors.push(p.url().replace(BASE, "") + ": " + e.message));
  p.on("console", m => { if (m.type() === "error" && !/status of 40[134]/.test(m.text())) errors.push(p.url().replace(BASE, "") + ": " + m.text()); });
  return p;
}
const path = p => p.url().replace(BASE, "");
const overflow = p => p.evaluate(() => document.documentElement.scrollWidth > window.innerWidth + 1);

(async () => {
  const b = await chromium.launch();
  const errors = [];
  try {
    // 1 not signed in: a page leads to the sign-in page, and back after it
    let ctx = await b.newContext({ viewport: { width: 1280, height: 860 } });
    let p = await page(ctx, errors);
    await p.goto(BASE + "/eagents/instances.html", { waitUntil: "networkidle" });
    ok(path(p).startsWith("/login?return=%2Feagents%2Finstances.html"), "a page without signing in opens the sign-in page (" + path(p) + ")");
    ok(await p.locator("#gitea").isHidden(), "no Gitea button when Gitea sign-in is not set up");
    await p.fill("#token", "not-the-token-0123456789abcdef");
    await p.click("#go");
    await p.waitForSelector("#error:not([hidden])");
    ok(/not one eagent knows/.test(await p.textContent("#error")), "a wrong token is refused, on the page");
    await p.fill("#token", TOKEN);
    await Promise.all([p.waitForURL(BASE + "/eagents/instances.html"), p.click("#go")]);
    ok(true, "the right token signs in and goes back to the page asked for");
    ok(!p.url().includes("token="), "the token is in no URL");
    const cookie = (await ctx.cookies()).find(c => c.name === "agents_token");
    ok(cookie && cookie.httpOnly && cookie.sameSite === "Strict", "the cookie is HttpOnly and SameSite=Strict");

    // 2 the instances directory
    await p.waitForSelector("#list table");
    const rows = await p.locator("#list tbody tr").count();
    ok(rows >= 4, "the directory lists the instances (" + rows + ")");
    ok(/the operator/.test(await p.textContent("nav.topnav .whoami")), "the nav says who is signed in");
    await p.fill("#q", "browser-pump");
    ok(await p.locator("#list tbody tr").count() === 1, "searching finds one instance");
    ok(/\(1 of \d+\)/.test(await p.textContent("#count")), "the count says how many are shown");
    await p.fill("#q", "");
    await p.selectOption("#kind", "software");
    const sw = await p.locator("#list tbody tr").count();
    ok(sw >= 2 && sw < rows, "the kind filter narrows the list (" + sw + ")");
    await p.selectOption("#kind", "");
    await p.click("th.sortable:first-child"); await p.click("th.sortable:first-child");
    const names = await p.locator("#list tbody tr td:first-child div:first-child").allTextContents();
    ok(names.join() === names.slice().sort((x, y) => y.localeCompare(x, undefined, { sensitivity: "base" })).join() || names.length < 2,
       "sorting by name, descending");
    await p.reload({ waitUntil: "networkidle" });
    ok(await p.locator("#q").inputValue() === "" && await p.locator("#list tbody tr").count() === rows, "the filters are kept, and the list again");
    await Promise.all([p.waitForURL(/\/eagents\/instance\.html\?id=browser-pump/), p.click("text=Browser pump")]);
    await p.waitForFunction(() => document.getElementById("title").textContent !== "Instance", null, { timeout: 15000 });
    ok(/Browser pump/.test(await p.textContent("#title")), "an instance opens from the directory");

    // 3 every admin page, without a script error, on a desktop and on a phone
    const pages = ["/eagents", "/eagents/instances.html", "/eagents/instance.html?id=browser-pump", "/eagents/edit.html",
                   "/eagents/edit.html?id=browser-pump", "/public/chat/assistant", "/login"];
    for (const vw of [{ width: 1280, height: 860 }, { width: 390, height: 844 }]) {
      await p.setViewportSize(vw);
      for (const u of pages) {
        const before = errors.length;
        await p.goto(BASE + u, { waitUntil: "networkidle" });
        await p.waitForTimeout(400);
        ok(errors.length === before, u + " at " + vw.width + " px: no script errors");
        if (vw.width < 500) ok(!(await overflow(p)), u + " at " + vw.width + " px: no sideways scrolling");
      }
    }
    await p.setViewportSize({ width: 1280, height: 860 });
    await p.goto(BASE + "/public/chat/assistant", { waitUntil: "networkidle" });
    ok(await p.locator(".examples button").count() >= 1, "the chat page shows its examples");

    // 4 signing out
    await p.goto(BASE + "/eagents", { waitUntil: "networkidle" });
    await Promise.all([p.waitForURL(/\/login\?signed_out=1/), p.click("nav.topnav .whoami a")]);
    ok(await p.locator("#note").isVisible(), "signing out says so");
    await p.goto(BASE + "/eagents", { waitUntil: "networkidle" });
    ok(path(p).startsWith("/login"), "after signing out, the dashboard asks to sign in again");
    await ctx.close();

    // 5 the older way in: /?token= once, then the cookie (#27)
    ctx = await b.newContext();
    p = await page(ctx, errors);
    await p.goto(BASE + "/?token=" + encodeURIComponent(TOKEN), { waitUntil: "networkidle" });
    ok(!p.url().includes("token=") && (await ctx.cookies()).some(c => c.name === "agents_token"), "/?token= sets the cookie and drops the token from the URL");
    await p.goto(BASE + "/eagents", { waitUntil: "networkidle" });
    ok(path(p) === "/eagents", "and the dashboard opens with it");
    await ctx.close();
  } catch (e) {
    ok(false, "the run stopped: " + e.message.split("\n")[0]);
  }
  errors.forEach(e => console.log("     script error: " + e));
  await b.close();
  console.log(failed ? "browser: " + failed + " FAILED" : "browser: ok");
  process.exit(failed ? 1 : 0);
})();
