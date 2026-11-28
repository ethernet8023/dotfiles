"""Balance snapshots: writing them, and reading the latest.

Money is integer cents. Sign is the convention the rest of this database uses:
positive is money held for her, negative is money owed. A card balance is
therefore negative and a sum across accounts is a net position.

A snapshot is dated (`as_of`) rather than stamped with the clock: "what did this
account hold on this day" is the question the chart answers, and re-reading the
same day must update that day, not add a second row. `captured_at` keeps when it
was actually read, which differs when a run is replayed.
"""

from __future__ import annotations

import sqlite3
from dataclasses import dataclass
from datetime import UTC, datetime
from typing import Any


@dataclass(frozen=True)
class Snapshot:
    name: str
    institution: str | None
    kind: str
    as_of: str
    amount_cents: int


def account_id(
    con: sqlite3.Connection,
    *,
    name: str,
    kind: str,
    institution: str,
    external_id: str,
) -> int:
    """The account row for one source's account, created on first sight.

    Matching is on (institution, external_id), never on the display name: the
    institution can rename an account without forking a second one here.
    """
    row = con.execute(
        "SELECT id FROM accounts WHERE institution = ? AND external_id = ?",
        (institution, external_id),
    ).fetchone()
    if row:
        return row["id"]

    with con:
        cur = con.execute(
            "INSERT INTO accounts (name, kind, institution, external_id) "
            "VALUES (?, ?, ?, ?)",
            (name, kind, institution, external_id),
        )
    if cur.lastrowid is None:  # pragma: no cover - sqlite always sets this
        raise RuntimeError(f"insert of account {name!r} returned no rowid")
    return cur.lastrowid


def record(
    con: sqlite3.Connection,
    *,
    account_id: int,
    amount_cents: int,
    as_of: str,
    source: str,
    detail: dict[str, Any] | None = None,
    captured_at: str | None = None,
) -> None:
    """Write one balance for one day, replacing an earlier reading of it."""
    import json

    with con:
        con.execute(
        "INSERT INTO balances "
        "  (account_id, as_of, amount_cents, source, detail, captured_at) "
        "VALUES (?, ?, ?, ?, ?, ?) "
        "ON CONFLICT(account_id, as_of, source) DO UPDATE SET "
        "  amount_cents = excluded.amount_cents, "
        "  detail = excluded.detail, "
        "  captured_at = excluded.captured_at",
        (
            account_id,
            as_of,
            amount_cents,
            source,
            json.dumps(detail, sort_keys=True) if detail is not None else None,
            captured_at or datetime.now(UTC).isoformat(),
        ),
    )


def latest(con: sqlite3.Connection) -> list[Snapshot]:
    """The newest balance per account, from any source."""
    return [
        Snapshot(r["name"], r["institution"], r["kind"], r["as_of"], r["amount_cents"])
        for r in con.execute(
            "SELECT name, institution, kind, as_of, amount_cents FROM ("
            "  SELECT a.name AS name, a.institution AS institution, a.kind AS kind,"
            "         b.as_of AS as_of, b.amount_cents AS amount_cents,"
            "         ROW_NUMBER() OVER ("
            "           PARTITION BY b.account_id "
            "           ORDER BY b.as_of DESC, b.captured_at DESC"
            "         ) AS rn "
            "  FROM balances b JOIN accounts a ON a.id = b.account_id"
            ") WHERE rn = 1 ORDER BY institution, name"
        )
    ]
