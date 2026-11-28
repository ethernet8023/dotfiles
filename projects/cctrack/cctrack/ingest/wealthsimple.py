"""Wealthsimple balances, read from the web app.

Why the page and not an API or an export:

  * ``/graphql`` answers 401 without the app's own headers, and the accounts
    page makes no fetch/XHR calls at all -- it is server-rendered, so the
    figures arrive inside the document.
  * their CSV export is *transactions*. It cannot answer "what is this account
    worth today", and the investing accounts have no useful transaction feed
    anyway.

What the document does give is one row per account, keyed by a stable id and
carrying the label and the figure:

    data-testid="account-row-ca-cash-msb-..." -> "Chequing $721.24"
    data-testid="account-row-tfsa-..."        -> "TFSA Managed ... $82,432.65"

So this reads those rows. Anything the app renders differently is a change we
want to notice, not paper over -- a missing row is an error, never a zero.

Headed under camoufox, for the same reason as the CIBC scraper: Cloudflare sits
in front of the login form and drops headless Chromium. The browser profile is
persistent, so the device stays trusted between runs.
"""

from __future__ import annotations

import asyncio
import re
from contextlib import asynccontextmanager
from dataclasses import dataclass, field
from datetime import UTC, datetime, timedelta
from typing import Any

from camoufox.async_api import AsyncCamoufox
from playwright.async_api import Error as PlaywrightError

from cctrack.config import data_dir
from cctrack.secrets.beeper import BeeperClient
from cctrack.secrets.credentials import WEALTHSIMPLE_LOGIN_FILE, get_login

LOGIN_URL = "https://my.wealthsimple.com/app/login"
APP_URL = "https://my.wealthsimple.com/app"

PROFILE_DIR = data_dir() / "wealthsimple-profile"
"""Persistent camoufox profile: cookies, the trusted-device marker, and the
session snapshot the app keeps in localStorage."""

ROW_SELECTOR = '[data-testid^="account-row-"]'

OTP_PATTERN = re.compile(r"2FA code:\s*(\d{6})\b", re.I)
"""Wealthsimple's SMS wording. The sender shortcode varies (28849, 21710 seen),
so the text is the reliable part."""

MONEY = re.compile(r"\$([\d,]+\.\d{2})")

# account-id prefix -> (kind, display name). Longest prefixes first: the crypto
# account is a non-registered account and would otherwise match the shorter one.
KINDS: tuple[tuple[str, str, str], ...] = (
    ("ca-credit-card", "credit", "Wealthsimple Credit Card"),
    ("ca-cash", "debit", "Wealthsimple Chequing"),
    ("non-registered-crypto", "investment", "Wealthsimple Crypto"),
    ("non-registered", "investment", "Wealthsimple Non-registered"),
    ("tfsa", "investment", "Wealthsimple TFSA"),
    ("fhsa", "investment", "Wealthsimple FHSA"),
    ("rrsp", "investment", "Wealthsimple RRSP"),
)


class WealthsimpleError(RuntimeError):
    pass


@dataclass(frozen=True)
class Balance:
    external_id: str
    name: str
    kind: str
    amount_cents: int
    """Signed: positive is money held for her, negative is money owed. The app
    shows a card balance as a positive figure owed, so it is flipped here."""
    detail: dict[str, Any] = field(default_factory=dict)


def classify(external_id: str) -> tuple[str, str] | None:
    for prefix, kind, name in KINDS:
        if external_id.startswith(prefix):
            return kind, name
    return None


@asynccontextmanager
async def browser(headless: bool = False):
    PROFILE_DIR.mkdir(parents=True, exist_ok=True)
    async with AsyncCamoufox(
        headless=headless,
        persistent_context=True,
        user_data_dir=str(PROFILE_DIR),
        os="linux",
        locale="en-CA",
        geoip=True,
        humanize=True,
    ) as ctx:
        page = ctx.pages[0] if ctx.pages else await ctx.new_page()
        yield page


async def _type(page, locator, text: str) -> None:
    await locator.click()
    await page.keyboard.type(text, delay=90)


async def _wait_for_code(since: datetime, timeout_s: int = 150) -> str | None:
    """Poll Beeper for the sign-on code newer than `since`."""
    deadline = datetime.now(UTC) + timedelta(seconds=timeout_s)
    with BeeperClient() as bc:
        while datetime.now(UTC) < deadline:
            try:
                msgs = bc.search_messages(date_after=since.isoformat(), limit=20)
            except Exception:  # noqa: BLE001 - the bridge may be restarting
                await asyncio.sleep(4)
                continue
            for msg in msgs:
                found = OTP_PATTERN.search(msg.text or "")
                if found:
                    return found.group(1)
            await asyncio.sleep(4)
    return None


async def sign_in(page, cred=None, on_step=None) -> None:
    """Get `page` onto the signed-in app, from whatever screen it is on.

    The flow is adaptive: a trusted profile can skip straight to the app, a
    passkey prompt replaces the password step when one is enrolled, and a new
    place adds a trusted-device push. Each stage is raced rather than assumed.
    """
    say = on_step or (lambda _msg: None)
    cred = cred or get_login(var=WEALTHSIMPLE_LOGIN_FILE)

    say("loading the app")
    await page.goto(APP_URL, wait_until="domcontentloaded", timeout=60_000)
    await page.wait_for_timeout(4000)
    if "login" not in page.url:
        say("already signed in")
        return

    email = page.locator('input[name="email"]').first
    try:
        await email.wait_for(state="visible", timeout=20_000)
    except PlaywrightError:
        # No login form and no app: the shell is somewhere unexpected.
        raise WealthsimpleError(f"neither the login form nor the app at {page.url[:90]}") from None

    say("entering the email and password")
    await _type(page, email, cred.username)
    password = page.locator('input[name="password"]').first
    await password.wait_for(state="visible", timeout=10_000)
    await _type(page, password, cred.password)

    requested_at = datetime.now(UTC)
    await page.get_by_role("button", name="Log in", exact=True).first.click()
    await page.wait_for_timeout(6000)

    # A passkey prompt is the default when one is enrolled; it needs a human
    # gesture, so the code route sits behind "Try another way".
    another = page.get_by_role("button", name=re.compile(r"try another way", re.I))
    if await another.count() and await another.first.is_visible():
        say("passkey prompt: trying another way")
        await another.first.click()
        await page.wait_for_timeout(3000)

    code_field = page.locator('input[name="one-time-code"]').first
    if await code_field.count() and await code_field.is_visible():
        say("waiting for the sign-on code")
        code = await _wait_for_code(requested_at)
        if not code:
            raise WealthsimpleError("no sign-on code arrived within the timeout")

        # The OTP field sits under a Base UI portal whose inert overlay
        # intercepts pointer events, so a click never lands. fill() sets the
        # value and fires the input event the component listens for.
        await code_field.fill(code)

        # "Don't ask me for a code for the next 30 days" is a real checkbox, but
        # the portal blocks pointer clicks; toggle it through the DOM.
        await page.evaluate(
            """() => {
                 const box = document.querySelector('input[type=checkbox]');
                 if (box && !box.checked) box.click();
               }"""
        )
        submit = page.get_by_role("button", name=re.compile(r"^submit$", re.I)).first
        try:
            await submit.click(force=True, timeout=10_000)
        except PlaywrightError:
            await code_field.press("Enter")
        await page.wait_for_timeout(10_000)

    # A login from a new place also asks the trusted device to confirm; it
    # clears itself when she taps Yes in the app.
    push = page.get_by_text("Check your trusted device", exact=False)
    if await push.count():
        say("waiting for the trusted-device approval")
        for _ in range(60):
            if "login" not in page.url:
                break
            await page.wait_for_timeout(2000)


async def read_balances(page, on_step=None) -> list[Balance]:
    """Every account row on the dashboard, as balances."""
    say = on_step or (lambda _msg: None)
    say("reading the accounts page")

    def read_rows(page):
        return page.evaluate(
            """(selector) => [...document.querySelectorAll(selector)].map(a => {
                 const li = a.closest('li') || a;
                 return {
                   testid: a.getAttribute('data-testid') || '',
                   href: a.getAttribute('href') || '',
                   text: (li.textContent || '').replace(/\\s+/g, ' ').trim(),
                   parent: li.parentElement
                     ? (li.parentElement.textContent || '').replace(/\\s+/g, ' ').trim().slice(0, 400)
                     : '',
                 };
               })""",
            ROW_SELECTOR,
        )

    # The rows render with their labels before the figures hydrate, so wait for
    # every row to carry a figure rather than reading the first paint.
    rows: list[dict[str, Any]] = []
    for _ in range(60):
        rows = await read_rows(page)
        if rows and all(MONEY.search(row["text"]) for row in rows):
            break
        await page.wait_for_timeout(1000)

    if not rows:
        raise WealthsimpleError(
            "no account rows on the page -- the app changed or never rendered"
        )

    balances: list[Balance] = []
    for row in rows:
        external_id = row["testid"].removeprefix("account-row-")
        known = classify(external_id)
        if known is None:
            # Say so rather than skip: a new account type would otherwise
            # vanish from net worth with no trace.
            say(f"unknown account {external_id!r} ({row['text'][:40]})")
            continue
        kind, name = known
        found = MONEY.search(row["text"])
        if not found:
            raise WealthsimpleError(
                f"{name}: no balance in the row text {row['text'][:60]!r} "
                f"(parent {row.get('parent', '')[:200]!r})"
            )
        cents = int(round(float(found.group(1).replace(",", "")) * 100))
        if kind == "credit":
            cents = -cents
        balances.append(
            Balance(
                external_id=external_id,
                name=name,
                kind=kind,
                amount_cents=cents,
                detail={"row": row["text"][:200], "href": row["href"]},
            )
        )
    return balances


async def snapshot(cred=None, on_step=None) -> list[Balance]:
    """Sign in and return every account's balance, in one browser session."""
    say = on_step or (lambda _msg: None)
    async with browser() as page:
        await sign_in(page, cred=cred, on_step=say)
        # Sign-on lands on /app/post-signin ("Loading"); the dashboard only
        # renders after a fresh load of the app route.
        await page.goto(APP_URL, wait_until="domcontentloaded", timeout=60_000)
        rows = page.locator(ROW_SELECTOR)
        try:
            await rows.first.wait_for(state="attached", timeout=60_000)
        except PlaywrightError:
            raise WealthsimpleError(
                "the dashboard never rendered its account rows"
            ) from None
        return await read_balances(page, on_step=say)
