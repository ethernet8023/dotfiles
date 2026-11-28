"""Where logins come from.

Two sources, checked in order:

  * a ``KEY=value`` file named by an environment variable. On bellona those
    paths are agenix's: systemd reads them, and the password never enters the
    nix store, the process argv, or a log line. ``CCTRACK_LOGIN_FILE`` carries
    the CIBC card number and password, ``CCTRACK_WS_LOGIN_FILE`` the
    Wealthsimple email and password.
  * the Bitwarden CLI, which is what a laptop dev run uses.

The file wins when it is set, so a host pins its source instead of inheriting
whatever ``bw`` happens to be unlocked as.
"""

from __future__ import annotations

import os
from pathlib import Path

from cctrack.secrets.bitwarden import Credential, get_login as _from_bitwarden

CIBC_LOGIN_FILE = "CCTRACK_LOGIN_FILE"
"""Env var naming the file with the CIBC card number and password."""

WEALTHSIMPLE_LOGIN_FILE = "CCTRACK_WS_LOGIN_FILE"
"""Env var naming the file with the Wealthsimple email and password."""


class LoginFileError(RuntimeError):
    pass


def login_file(var: str = CIBC_LOGIN_FILE) -> Path | None:
    raw = os.environ.get(var)
    return Path(raw) if raw else None


def _read(path: Path) -> Credential:
    try:
        text = path.read_text()
    except OSError as exc:
        raise LoginFileError(f"cannot read {path}: {exc}") from exc

    fields: dict[str, str] = {}
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        key, sep, value = line.partition("=")
        if not sep:
            raise LoginFileError(f"{path}: line without '=': {key!r}")
        fields[key.strip().lower()] = value.strip()

    username, password = fields.get("username"), fields.get("password")
    if not username or not password:
        # Name the keys, never the values: a half-empty file is the usual
        # mistake and the password must not end up in a traceback.
        raise LoginFileError(
            f"{path}: needs username= and password= "
            f"(saw {sorted(fields)})"
        )
    return Credential(username=username, password=password)


def get_login(name: str | None = None, var: str = CIBC_LOGIN_FILE) -> Credential:
    """One login, from whichever source is configured.

    `name` picks the Bitwarden item; `var` picks the env var naming a secret
    file. A configured file wins, so a host pins its source instead of
    inheriting whatever `bw` happens to be unlocked as.
    """
    path = login_file(var)
    if path is not None:
        return _read(path)
    return _from_bitwarden(name)
