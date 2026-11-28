"""One look at Wealthsimple's web app: sign in if needed, then dump the accounts.

Nothing is stored. The point is to learn the GraphQL operations behind the
balances page -- with the requests AND the responses -- before writing the
ingest module.

Run it on a display, under cage, like the CIBC scraper:

    cage -- python scripts/explore_wealthsimple.py

Credentials come from CCTRACK_WS_LOGIN_FILE (agenix on bellona) or Bitwarden.
The browser profile is persistent, so once this browser is a trusted device the
sign-on steps are skipped.
"""

from __future__ import annotations

import asyncio
import json
import re
from datetime import UTC, datetime, timedelta

from camoufox.async_api import AsyncCamoufox
from playwright.async_api import Error as PlaywrightError

from cctrack.config import data_dir
from cctrack.secrets.beeper import BeeperClient
from cctrack.secrets.credentials import WEALTHSIMPLE_LOGIN_FILE, get_login

LOGIN_URL = "https://my.wealthsimple.com/app/login"
APP_URL = "https://my.wealthsimple.com/app"
PROFILE_DIR = data_dir() / "wealthsimple-profile"

RECORD_SCRIPT = """
(() => {
  window.__wsNet = [];
  window.__wsReplies = [];
  const interesting = (url) => /graphql|api\\.|\\/api\\/|accounts|balances|wealthsimple\\.com\\/v/i.test(String(url));
  const record = (url, method, body) => {
    try {
      if (!interesting(url)) return;
      window.__wsNet.push({
        url: String(url).slice(0, 200),
        method: String(method || ''),
        body: body ? String(body).slice(0, 3000) : null,
      });
    } catch (e) {}
  };
  const recordReply = (url, text) => {
    try {
      window.__wsReplies.push({url: String(url).slice(0, 200), text: String(text).slice(0, 6000)});
    } catch (e) {}
  };
  const origFetch = window.fetch;
  window.fetch = async function (...args) {
    let url = '';
    let method = 'GET';
    try {
      url = typeof args[0] === 'string' ? args[0] : (args[0] && args[0].url);
      method = (args[1] && args[1].method) || (args[0] && args[0].method) || 'GET';
      record(url, method, args[1] && args[1].body);
    } catch (e) {}
    const resp = await origFetch.apply(this, args);
    try {
      if (interesting(url)) {
        const copy = resp.clone();
        copy.text().then(t => recordReply(url, t)).catch(() => {});
      }
    } catch (e) {}
    return resp;
  };
  const origOpen = XMLHttpRequest.prototype.open;
  const origSend = XMLHttpRequest.prototype.send;
  XMLHttpRequest.prototype.open = function (method, url) {
    this.__wsUrl = url;
    this.__wsMethod = method;
    return origOpen.apply(this, arguments);
  };
  XMLHttpRequest.prototype.send = function (body) {
    record(this.__wsUrl, this.__wsMethod, body);
    return origSend.apply(this, arguments);
  };
})();
"""


async def body_text(page) -> str:
    try:
        return await page.evaluate("() => (document.body.innerText || '').trim()")
    except PlaywrightError:
        return ""


async def dump(page, label: str) -> None:
    """Print what is on screen: URL, text, and the controls it offers."""
    print(f"\n===== {label} =====")
    try:
        print("url:", page.url)
        print("text:", (await body_text(page))[:1500].replace("\n", " | "))
        controls = await page.evaluate(
            """() => [...document.querySelectorAll('input,button,a[role=button]')]
                 .slice(0, 30)
                 .map(e => ({
                   tag: e.tagName,
                   type: e.type || '',
                   name: e.name || '',
                   id: e.id || '',
                   ac: e.autocomplete || '',
                   label: (e.innerText || e.value || e.getAttribute('aria-label') || '').trim().slice(0, 40),
                 }))"""
        )
        print("controls:", json.dumps(controls))
    except PlaywrightError as exc:
        print("dump failed:", exc)


async def wait_for_app(page, timeout_s: int = 90) -> str:
    """Wait until the app is past its loading screen."""
    for _ in range(max(1, timeout_s // 2)):
        text = await body_text(page)
        if text and text.lower() != "loading" and len(text) > 40:
            return text
        await page.wait_for_timeout(2000)
    return await body_text(page)


async def type_into(page, locator, text: str) -> None:
    await locator.click()
    await page.keyboard.type(text, delay=90)


async def wait_for_code(since: datetime, timeout_s: int = 120) -> str | None:
    """Newest sign-on code in any Beeper message newer than `since`.

    Wealthsimple's sender shortcode varies (28849, 21710 seen), so match the
    wording -- "Your 2FA code: NNNNNN" -- not the number.
    """
    deadline = datetime.now(UTC) + timedelta(seconds=timeout_s)
    with BeeperClient() as bc:
        while datetime.now(UTC) < deadline:
            try:
                msgs = bc.search_messages(date_after=since.isoformat(), limit=20)
            except Exception:  # noqa: BLE001 - probe: keep polling
                await asyncio.sleep(4)
                continue
            for msg in msgs:
                text = msg.text or ""
                found = re.search(r"2FA code:\s*(\d{6})\b", text, re.I)
                if found:
                    print(f"code from {msg.sender_name!r}: {text[:100]!r}")
                    return found.group(1)
            await asyncio.sleep(4)
    return None


async def sign_in(page, cred) -> bool:
    """Sign in from the login page. False when it stopped before finishing."""
    await page.goto(LOGIN_URL, wait_until="domcontentloaded", timeout=60_000)
    await page.wait_for_timeout(3000)
    await dump(page, "login page")

    email = page.locator('input[name="email"]').first
    try:
        await email.wait_for(state="visible", timeout=20_000)
    except PlaywrightError:
        print("\nno email field -- already signed in")
        return True

    if not cred.username or not cred.password:
        print("\nlogin file is incomplete -- stopping before submit")
        return False

    # Email and password share one screen, so both are filled before the single
    # submit. Submitting after the email alone reads as a wrong password.
    await type_into(page, email, cred.username)
    password = page.locator('input[name="password"]').first
    await password.wait_for(state="visible", timeout=10_000)
    await type_into(page, password, cred.password)
    print(
        "\nform before submit:",
        json.dumps({"email": cred.username, "passwordLen": len(cred.password)}),
    )

    requested_at = datetime.now(UTC)
    await page.get_by_role("button", name="Log in", exact=True).first.click()
    await page.wait_for_timeout(6000)
    await dump(page, "after log in")

    # A passkey prompt is the default when one is enrolled: it needs a human
    # gesture, so the code route is behind "Try another way".
    another = page.get_by_role("button", name=re.compile(r"try another way", re.I))
    if await another.count() and await another.first.is_visible():
        await another.first.click()
        await page.wait_for_timeout(3000)
        await dump(page, "after try another way")

    code_field = page.locator('input[name="one-time-code"]').first
    try:
        await code_field.wait_for(state="visible", timeout=15_000)
    except PlaywrightError:
        print("\nno code field -- maybe the passkey prompt was answered")
        return True

    print("\nwaiting for a 2FA code in Beeper")
    code = await wait_for_code(requested_at)
    if not code:
        print("no code arrived")
        return False

    # The OTP field sits under a Base UI portal whose inert overlay intercepts
    # pointer events, so a click never lands. fill() sets the value and fires
    # the input event the component listens for.
    await code_field.fill(code)

    # "Don't ask me for a code for the next 30 days" is a real checkbox, but the
    # Base UI portal blocks pointer clicks, so toggle it through the DOM and
    # read back the state.
    trust = await page.evaluate(
        """() => {
             const box = document.querySelector('input[type=checkbox]');
             if (!box) return 'no checkbox';
             if (!box.checked) box.click();
             return box.checked ? 'checked' : 'still unchecked';
           }"""
    )
    print("30-day trust:", trust)

    submit = page.get_by_role("button", name=re.compile(r"^submit$", re.I)).first
    try:
        await submit.click(force=True, timeout=10_000)
    except PlaywrightError:
        print("submit click intercepted; pressing Enter in the code field")
        await code_field.press("Enter")
    await page.wait_for_timeout(10_000)
    await dump(page, "after code")

    # A login from a new place also asks her trusted device to confirm. That
    # clears itself when she taps Yes in the app, so wait it out instead of
    # failing -- the persistent profile means it should be a one-time step.
    push = page.get_by_text("Check your trusted device", exact=False)
    if await push.count():
        print("\nwaiting up to 120s for the trusted-device approval in her app")
        for _ in range(60):
            if "login" not in page.url:
                break
            await page.wait_for_timeout(2000)
    return True


async def main() -> None:
    cred = get_login(var=WEALTHSIMPLE_LOGIN_FILE)
    print(
        f"login file: {WEALTHSIMPLE_LOGIN_FILE} -> username set: {bool(cred.username)}, "
        f"password chars: {len(cred.password)}"
    )
    PROFILE_DIR.mkdir(parents=True, exist_ok=True)

    async with AsyncCamoufox(
        headless=False,
        persistent_context=True,
        user_data_dir=str(PROFILE_DIR),
        os="linux",
        locale="en-CA",
        geoip=True,
        humanize=True,
    ) as ctx:
        await ctx.add_init_script(RECORD_SCRIPT)
        page = ctx.pages[0] if ctx.pages else await ctx.new_page()

        await page.goto(APP_URL, wait_until="domcontentloaded", timeout=60_000)
        await page.wait_for_timeout(4000)
        if "login" in page.url:
            if not await sign_in(page, cred):
                print("\nstopping: sign-in did not finish")
                return

        # Sign-on leaves the tab on /app/post-signin ("Loading"); the dashboard
        # only renders after a fresh load of the app route.
        await page.goto(APP_URL, wait_until="domcontentloaded", timeout=60_000)
        await wait_for_app(page)
        await dump(page, "app")
        await page.screenshot(path="/tmp/ws.png")
        print("\nscreenshot: /tmp/ws.png")

        net = await page.evaluate("() => window.__wsNet || []")
        replies = await page.evaluate("() => window.__wsReplies || []")
        print(f"\n===== {len(net)} call(s), {len(replies)} reply(ies) =====")
        seen: set[tuple[str, str]] = set()
        for call in net:
            key = (str(call.get("method")), str(call.get("url")))
            if key in seen:
                continue
            seen.add(key)
            print("-", call.get("method"), call.get("url"), "|", (call.get("body") or "")[:200])
        for reply in replies[-8:]:
            print("= reply", reply.get("url"), "|", (reply.get("text") or "")[:600])

        # The dashboard renders without any fetch/XHR we can see, so the data is
        # either server-rendered or comes from embedded JSON. Look at both before
        # deciding whether to parse the DOM or an API.
        structure = await page.evaluate(
            """() => ({
                 testids: [...new Set([...document.querySelectorAll('[data-testid]')]
                     .map(e => e.getAttribute('data-testid')))].slice(0, 60),
                 localKeys: Object.keys(localStorage).slice(0, 20),
                 sessionKeys: Object.keys(sessionStorage).slice(0, 20),
                 jsonScripts: [...document.querySelectorAll('script[type="application/json"]')]
                     .map(s => (s.id || s.getAttribute('data-name') || '') + ':' + s.textContent.slice(0, 120)),
                 card: (() => {
                   const el = [...document.querySelectorAll('*')]
                     .find(e => /Wealthsimple credit card/i.test(e.textContent || '')
                                && e.children.length && (e.textContent || '').length < 400);
                   return el ? el.outerHTML.slice(0, 1500) : null;
                 })(),
               })"""
        )
        print("\n===== dom =====")
        print(json.dumps(structure, indent=1)[:6000])
        html = await page.content()
        with open("/tmp/ws.html", "w") as fh:
            fh.write(html)
        print("\nhtml: /tmp/ws.html", len(html), "bytes")

        try:
            resp = await ctx.request.post(
                "https://my.wealthsimple.com/graphql",
                data={"query": "{ __typename }"},
                headers={"content-type": "application/json"},
            )
            print("\napi probe:", resp.status, (await resp.text())[:200])
        except Exception as exc:  # noqa: BLE001 - probe
            print("\napi probe failed:", exc)


asyncio.run(main())
