"""cctrack command line.

    cctrack sync                 download what is new and import it
    cctrack import <csv>...      import CSVs already on disk
    cctrack status               what is in the database
"""

from __future__ import annotations

import asyncio
import os
import sqlite3
import sys
from datetime import UTC, date, datetime
from pathlib import Path

import typer

from cctrack.config import ACCOUNTS, db_path, downloads_dir
from cctrack.db import connect
from cctrack.sync import SyncResult, import_files, sync_window

app = typer.Typer(
    add_completion=False,
    help="Track CIBC card spending.",
    no_args_is_help=True,
)


def _echo(message: str) -> None:
    typer.echo(f"  {message}")


@app.command("import")
def import_cmd(
    paths: list[Path] = typer.Argument(None, help="CSV files (default: all downloads)"),
    db: Path = typer.Option(None, "--db", help="database path"),
) -> None:
    """Import CIBC CSVs that are already downloaded."""
    files = list(paths) if paths else sorted(downloads_dir().glob("*.csv"))
    if not files:
        typer.echo("no CSVs to import")
        raise typer.Exit(1)

    con = connect(db or db_path())
    added, errors = import_files(con, files)

    for name in sorted(added):
        typer.echo(f"  {name:12} {added[name]:>6} new")
    typer.echo(f"\n{sum(added.values())} transaction(s) added from {len(files)} file(s)")

    if errors:
        typer.echo(f"\n{len(errors)} file(s) failed:")
        for error in errors:
            typer.echo(f"  {error}")
        raise typer.Exit(1)


@app.command()
def sync(
    since: datetime = typer.Option(
        None, "--since", formats=["%Y-%m-%d"],
        help="start date (default: a few days before the newest stored transaction)",
    ),
    until: datetime = typer.Option(None, "--until", formats=["%Y-%m-%d"]),
    account: list[str] = typer.Option(
        None, "--account", help="account name substring; repeatable"
    ),
    db: Path = typer.Option(None, "--db", help="database path"),
    keep_csv: bool = typer.Option(
        True, "--keep-csv/--no-keep-csv", help="leave downloaded CSVs on disk"
    ),
) -> None:
    """Download new transactions from CIBC and import them."""
    con = connect(db or db_path())
    result = asyncio.run(_run_sync(
        con,
        since=since.date() if since else None,
        until=until.date() if until else None,
        wanted=account or None,
        keep_csv=keep_csv,
    ))

    typer.echo("")
    for name in sorted(result.imported):
        typer.echo(f"  {name:12} {result.imported[name]:>6} new")
    typer.echo(f"\nimported {result.total_imported} new transaction(s)")
    if result.empty:
        typer.echo(f"({result.empty} window(s) had no transactions)")
    if result.failed:
        typer.echo(f"\n{len(result.failed)} problem(s):")
        for problem in result.failed:
            typer.echo(f"  {problem}")
        raise typer.Exit(1)


async def _run_sync(
    con,
    *,
    since: date | None,
    until: date | None,
    wanted: list[str] | None,
    keep_csv: bool,
) -> SyncResult:
    # Imported here so `cctrack import` and `status` do not pay for playwright.
    from cctrack.ingest.cibc_web import (
        LoginError,
        download_range,
        list_accounts,
        mask,
        session,
    )

    result = SyncResult()
    dest = downloads_dir()
    today = until or datetime.now(UTC).date()

    try:
        async with session(on_step=_echo) as page:
            available = await list_accounts(page)
            typer.echo(f"\naccounts: {[mask(a) for a in available]}")

            targets = wanted or [name for name, _ in ACCOUNTS.values()]
            for target in targets:
                if not any(target.lower() in a.lower() for a in available):
                    result.failed.append(f"no account matching {target!r}")
                    continue

                start = since or sync_window(con, target, today=today)[0]
                typer.echo(f"\n=== {target}: {start} to {today} ===")
                saved, failed = await download_range(
                    page, target, dest, since=start, until=today, on_step=_echo,
                )
                result.downloaded.extend(saved)
                result.failed.extend(
                    f"{target} {s}..{e}: {why}" for s, e, why in failed
                )
    except LoginError as exc:
        result.failed.append(str(exc))
        return result

    added, errors = import_files(con, result.downloaded)
    result.imported = added
    result.failed.extend(errors)

    if not keep_csv:
        for path in result.downloaded:
            path.unlink(missing_ok=True)

    return result


@app.command()
def categorize(db: Path = typer.Option(None, "--db", help="database path")) -> None:
    """Apply rules to uncategorized transactions."""
    from cctrack.categorize import categorize as run

    con = connect(db or db_path())
    result = run(con)
    typer.echo(f"categorized {result.categorized}, {result.remaining} unknown remaining")


@app.command()
def serve(
    port: int = typer.Option(5001, "--port"),
    host: str = typer.Option("127.0.0.1", "--host"),
    db: Path = typer.Option(None, "--db", help="database path"),
    auto_sync: bool = typer.Option(
        False, "--auto-sync", help="sync on a timer while the server runs"
    ),
    every: int = typer.Option(60, "--every", help="minutes between auto-syncs"),
) -> None:
    """Start the web UI -- the primary interface for review and reporting."""
    from cctrack.web.app import main

    # The web app resolves the database itself through db_path(), which reads
    # CCTRACK_DB; setting it here keeps `serve --db` behaving like every other
    # command instead of threading a path through fasthtml.
    if db is not None:
        os.environ["CCTRACK_DB"] = str(db)

    main(host=host, port=port, auto_sync=auto_sync, interval_minutes=every)


@app.command()
def status(db: Path = typer.Option(None, "--db", help="database path")) -> None:
    """Show what is in the database."""
    con = connect(db or db_path())
    rows = con.execute(
        "SELECT a.name, count(*) n, min(t.posted_on) lo, max(t.posted_on) hi, "
        "       sum(t.amount_cents) net "
        "FROM transactions t JOIN accounts a ON a.id = t.account_id "
        "GROUP BY a.name ORDER BY a.name"
    ).fetchall()

    if not rows:
        typer.echo("no transactions yet -- run `cctrack sync`")
        return

    typer.echo(f"{'account':12} {'rows':>6}  {'range':<26} {'net':>12}")
    for r in rows:
        typer.echo(
            f"{r['name']:12} {r['n']:>6}  {r['lo']} .. {r['hi']}  "
            f"{r['net'] / 100:>12,.2f}"
        )

    uncategorized = con.execute(
        "SELECT count(*) n FROM transactions WHERE category_id IS NULL"
    ).fetchone()["n"]
    if uncategorized:
        typer.echo(f"\n{uncategorized} uncategorized")


@app.command("ws-sync")
def ws_sync(db: Path = typer.Option(None, "--db", help="database path")) -> None:
    """Snapshot Wealthsimple balances into the database."""
    from cctrack.balances import account_id, record
    from cctrack.ingest.wealthsimple import WealthsimpleError
    from cctrack.ingest.wealthsimple import snapshot as ws_snapshot

    con = connect(db or db_path())
    today = datetime.now(UTC).date()
    try:
        balances = asyncio.run(ws_snapshot(on_step=_echo))
    except WealthsimpleError as exc:
        typer.echo(f"  failed: {exc}")
        raise typer.Exit(1) from None

    total = 0
    for b in balances:
        aid = account_id(
            con,
            name=b.name,
            kind=b.kind,
            institution="wealthsimple",
            external_id=b.external_id,
        )
        record(
            con,
            account_id=aid,
            amount_cents=b.amount_cents,
            as_of=today.isoformat(),
            source="wealthsimple",
            detail=b.detail,
        )
        total += b.amount_cents
        typer.echo(f"  {b.name:28} {b.amount_cents / 100:>14,.2f}")
    typer.echo(f"\n{len(balances)} account(s) recorded for {today}; net {total / 100:,.2f}")


@app.command()
def balances(db: Path = typer.Option(None, "--db", help="database path")) -> None:
    """Show the newest balance per account."""
    from cctrack.balances import latest

    con = connect(db or db_path())
    rows = latest(con)
    if not rows:
        typer.echo("no balances yet -- run `cctrack ws-sync`")
        return

    typer.echo(f"{'account':30} {'as of':10} {'balance':>14}")
    total = 0
    for r in rows:
        total += r.amount_cents
        typer.echo(f"{r.name:30} {r.as_of:10} {r.amount_cents / 100:>14,.2f}")
    typer.echo(f"{'net':30} {'':10} {total / 100:>14,.2f}")


@app.command()
def snapshot(
    dest: Path = typer.Argument(..., help="path to write the copy to"),
    db: Path = typer.Option(None, "--db", help="database path"),
) -> None:
    """Write a consistent copy of the database -- for development.

    sqlite's backup API rather than a file copy: the server has the database
    open, so `cp` can catch a half-written page or miss the WAL entirely. Safe
    to run while `cctrack serve` is up, which is the point -- the dev loop
    snapshots production rather than editing it.
    """
    src = db or db_path()
    if not src.exists():
        typer.echo(f"no database at {src}")
        raise typer.Exit(1)

    dest.parent.mkdir(parents=True, exist_ok=True)
    dest.unlink(missing_ok=True)

    source = connect(src)
    target = sqlite3.connect(dest)
    try:
        source.backup(target)
    finally:
        target.close()
        source.close()

    size = dest.stat().st_size
    typer.echo(f"  {dest}  ({size / 1024 / 1024:.1f} MiB)")


beeper_app = typer.Typer(
    help="Beeper Desktop's local API -- where CIBC's sign-on code arrives.",
    no_args_is_help=True,
)
app.add_typer(beeper_app, name="beeper")


@beeper_app.command("auth")
def beeper_auth(
    timeout: int = typer.Option(
        180, "--timeout", help="seconds to wait for the approval click"
    ),
) -> None:
    """Authorise cctrack against Beeper Desktop and save the token.

    Beeper Desktop shows an in-app approval prompt and the token lasts a day, so
    this is the thing to rerun when a sync reports "token rejected". On a
    headless box the prompt is invisible: run this on the machine you can see,
    or forward 23373 and 8765 to it and open the printed URL in your own browser.
    """
    from cctrack.secrets.beeper import authorize, token_path

    token = authorize(timeout_s=timeout)
    typer.echo(f"  token saved to {token_path()} ({len(token)} chars)")


if __name__ == "__main__":
    sys.exit(app())
