"""One look at Wealthsimple's web sign-on: log in, then dump what the app asks.

Nothing is stored. The point is to learn the login flow and the GraphQL
operations behind the balances page before writing the ingest module.

Run it on a display, under cage, like the CIBC scraper:

    cage -- python scripts/explore_wealthsimple.py

Credentials come from CCTRACK_WS_LOGIN_FILE (agenix on bellona) or Bitwarden.
"""

from __future__ import annotations

import asyncio
import json
import re
from datetime import UTC, datetime, timedelta

from camoufox.async_api import AsyncCamoufox
from playwright.async_api import Error as PlaywrightError

from cctrack.config import data_dir
from cctrack.secrets.beeper import BeeperClient, BeeperError
from cctrack.secrets.credentials import WEALTHSIMPLE_LOGIN_FILE, get_login

LOGIN_URL = "https://my.wealthsimple.com/app/login"
PROFILE_DIR = data_dir() / "wealthsimple-profile"

RECORD_SCRIPT = """
(() => {
  window.__wsCalls = [];
  const record = (url, body) => {
    try {
      if (!String(url).includes('graphql')) return;
      window.__wsCalls.push({
        url: String(url),
        body: body ? String(body).slice(0, 3000) : null,
      });
    } catch (e) {}
  };
  const origFetch = window.fetch;
  window.fetch = function (...args) {
    try {
      const url = typeof args[0] === 'string' ? args[0] : (args[0] && args[0].url);
      record(url, args[1] && args[1].body);
    } catch (e) {}
    return origFetch.apply(this, args);
  };
  const origOpen = XMLHttpRequest.prototype.open;
  const origSend = XMLHttpRequest.prototype.send;
  XMLHttpRequest.prototype.open = function (method, url) {
    this.__wsUrl = url;
    return origOpen.apply(this, arguments);
  };
  XMLHttpRequest.prototype.send = function (body) {
    record(this.__wsUrl, body);
    return origSend.apply(this, arguments);
  };
})();
"""


async def dump(page, label: str) -> None:
    """Print what is on screen: URL, text, and the controls it offers."""
    print(f"\n===== {label} =====")
    try:
        print("url:", page.url)
        text = await page.evaluate("() => (document.body.innerText || '').trim()")
        print("text:", text[:1500].replace("\n", " | "))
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


async def submit_button(page):
    """The primary button on the current step."""
    return page.get_by_role(
        "button", name=re.compile(r"continue|next|sign in|log in|submit", re.I)
    ).first


async def type_into(page, locator, text: str) -> None:
    await locator.click()
    await page.keyboard.type(text, delay=90)


async def wait_for_code(since: datetime, timeout_s: int = 120) -> str | None:
    """Newest 6-digit code in any Beeper message newer than `since`.

    Wealthsimple's sender and wording are not known yet, so this probe takes the
    first message that looks like a code and prints who sent it.
    """
    deadline = datetime.now(UTC) + timedelta(seconds=timeout_s)
    with BeeperClient() as bc:
        while datetime.now(UTC) < deadline:
            try:
                msgs = bc.search_messages(date_after=since.isoformat(), limit=20)
            except (BeeperError, Exception):  # noqa: BLE001 - probe: keep polling
                await asyncio.sleep(4)
                continue
            for msg in msgs:
                text = msg.text or ""
                found = re.search(r"\b(\d{6})\b", text)
                if found:
                    print(f"code from {msg.sender_name!r}: {text[:120]!r}")
                    return found.group(1)
            await asyncio.sleep(4)
    return None


async def sign_in(page, cred) -> None:
    await page.goto(LOGIN_URL, wait_until="domcontentloaded", timeout=60_000)
    await page.wait_for_timeout(3000)
    await dump(page, "login page")

    email = page.locator(
        'input[type="email"], input[name="email"], input[autocomplete="username"]'
    ).first
    try:
        await email.wait_for(state="visible", timeout=20_000)
    except PlaywrightError:
        print("\nno email field found")
        return

    if not cred.username:
        print("\nusername is empty in the login file -- stopping before submit")
        return

    await type_into(page, email, cred.username)
    button = await submit_button(page)
    if await button.count():
        await button.click()
    await page.wait_for_timeout(4000)
    await dump(page, "after email")

    password = page.locator('input[type="password"]').first
    try:
        await password.wait_for(state="visible", timeout=20_000)
    except PlaywrightError:
        print("\nno password field -- maybe a passkey prompt")
        return

    if not cred.password:
        print("\npassword is empty in the login file -- stopping before submit")
        return

    requested_at = datetime.now(UTC)
    await type_into(page, password, cred.password)
    button = await submit_button(page)
    if await button.count():
        await button.click()
    await page.wait_for_timeout(5000)
    await dump(page, "after password")

    code_field = page.locator(
        'input[autocomplete="one-time-code"], input[name*="code" i], input[inputmode="numeric"]'
    ).first
    try:
        await code_field.wait_for(state="visible", timeout=15_000)
    except PlaywrightError:
        print("\nno code field")
        return

    print("\nwaiting for a 2FA code in Beeper")
    code = await wait_for_code(requested_at)
    if not code:
        print("no code arrived")
        return
    await type_into(page, code_field, code)
    button = await submit_button(page)
    if await button.count():
        await button.click()
    await page.wait_for_timeout(6000)
    await dump(page, "after 2FA")


async def main() -> None:
    cred = get_login(var=WEALTHSIMPLE_LOGIN_FILE)
    print(f"login file: {WEALTHSIMPLE_LOGIN_FILE} -> username set: {bool(cred.username)}")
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
        await sign_in(page, cred)

        await page.screenshot(path="/tmp/ws.png")
        print("\nscreenshot: /tmp/ws.png")

        calls = await page.evaluate("() => window.__wsCalls || []")
        print(f"\n===== {len(calls)} graphql call(s) =====")
        for call in calls[-12:]:
            print("-", call.get("url"), "|", (call.get("body") or "")[:400])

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
