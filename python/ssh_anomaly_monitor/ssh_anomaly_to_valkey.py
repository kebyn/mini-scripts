#!/usr/bin/env python3
"""Analyze SSH logs from journald and store anomalous events in Valkey.

Reads the Valkey connection URI from the environment variable VALKEY_URI
(`rediss://user:password@host:port[/db]` for TLS, `valkey://` or `redis://` for plain).

Zero dependencies: only the Python standard library is used, including a
minimal RESP client so no client library needs to be installed.

Usage:
    ./ssh_anomaly_to_valkey.py [--dry-run] [--since SPEC] [--until SPEC]
                               [--unit ssh] [--limit N] [--timeout SEC]
"""

from __future__ import annotations

import argparse
import datetime
import hashlib
import json
import os
import re
import socket
import ssl
import subprocess
import sys
from typing import Any, BinaryIO, Iterable, Iterator
from urllib.parse import unquote, urlparse

LIST_KEY = "ssh:anomalies"
IP_STATS_KEY = "ssh:anomaly:stats:by_ip"
SEEN_KEY = "ssh:anomalies:seen"
LAST_RUN_KEY = "ssh:anomalies:last_run"

TLS_SCHEMES = ("rediss", "valkeys")
PLAIN_SCHEMES = ("valkey", "redis")


# --- sshd log patterns -------------------------------------------------------
# Each entry: (type, compiled regex). A line gets the type of the first matching
# pattern. Capture groups must be ordered as (user, ip, port); groups that a
# pattern does not have are mapped to None in PATTERN_FIELDS.
ANOMALY_PATTERNS: list[tuple[str, re.Pattern[str]]] = [
    (
        "accepted_login",
        re.compile(
            r"^Accepted \S+ for (?:invalid user )?(\S+) from (\S+) port (\d+)"
        ),
    ),
    (
        "failed_password",
        re.compile(
            r"^Failed (?:password|keyboard-interactive/pam|none) for "
            r"(?:invalid user )?(\S+) from (\S+) port (\d+)"
        ),
    ),
    # \S* also catches the "Invalid user  from" form with an empty username
    (
        "invalid_user",
        re.compile(r"^Invalid user (\S*) from (\S+) port (\d+)"),
    ),
    # covers "invalid user X", "authenticating user X", empty-username, and
    # bare (scanner probe) forms of Connection closed/reset by/Disconnected from
    (
        "preauth_closed",
        re.compile(
            r"^(?:Connection closed by|Disconnected from|Connection reset by) "
            r"(?:invalid user |authenticating user )?(?:(\S*) )?(\S+) port (\d+)"
        ),
    ),
    (
        "negotiation_failure",
        re.compile(r"^Unable to negotiate with (\S+) port (\d+)"),
    ),
    (
        "banner_exchange",
        re.compile(r"^banner exchange: Connection from (\S+) port (\d+)"),
    ),
    (
        "not_allowed_user",
        re.compile(r"^User (\S+) not allowed because not listed in AllowUsers"),
    ),
    ("max_auth_exceeded", re.compile(r"maximum authentication attempts exceeded")),
    (
        "no_ident_string",
        re.compile(r"^Did not receive identification string from (\S+) port (\d+)"),
    ),
    (
        "kex_error",
        re.compile(r"kex_exchange_identification"),
    ),
    (
        "possible_breakin",
        re.compile(r"POSSIBLE BREAK-IN ATTEMPT"),
    ),
]

# Field layout each pattern captures, aligned with the capture groups above:
# entry i describes capture group i+1.
PATTERN_FIELDS: dict[str, tuple[str, ...]] = {
    "accepted_login": ("user", "ip", "port"),
    "failed_password": ("user", "ip", "port"),
    "invalid_user": ("user", "ip", "port"),
    "preauth_closed": ("user", "ip", "port"),
    "not_allowed_user": ("user",),
    "max_auth_exceeded": (),
    "no_ident_string": ("ip", "port"),
    "banner_exchange": ("ip", "port"),
    "negotiation_failure": ("ip", "port"),
    "kex_error": (),
    "possible_breakin": (),
}


class ValkeyError(Exception):
    """Raised on Valkey URI validation, protocol, or server errors."""


class ValkeyClient:
    """Minimal RESP client over TCP or TLS, standard library only."""

    def __init__(self, uri: str, timeout: float = 10.0) -> None:
        self.sock: socket.socket | None = None
        self.fp: BinaryIO | None = None

        parsed = urlparse(uri)
        scheme = (parsed.scheme or "").lower()
        if scheme in TLS_SCHEMES:
            tls = True
        elif scheme in PLAIN_SCHEMES:
            tls = False
        else:
            raise ValkeyError(
                f"Unsupported scheme {parsed.scheme!r} in VALKEY_URI "
                f"(expected one of: {', '.join(TLS_SCHEMES + PLAIN_SCHEMES)})"
            )

        host = parsed.hostname
        if not host:
            raise ValkeyError("VALKEY_URI is missing a host")

        try:
            port = parsed.port or 6379
        except ValueError as exc:
            raise ValkeyError(f"Invalid port in VALKEY_URI: {exc}") from exc

        db_index: int | None = None
        raw_db = parsed.path.lstrip("/")
        if raw_db:
            try:
                db_index = int(raw_db)
            except ValueError as exc:
                raise ValkeyError(f"Invalid database index in VALKEY_URI: {raw_db!r}") from exc
            if db_index < 0:
                raise ValkeyError(f"Database index in VALKEY_URI must be >= 0, got {db_index}")

        raw_sock = socket.create_connection((host, port), timeout=timeout)
        try:
            if tls:
                ctx = ssl.create_default_context()
                self.sock = ctx.wrap_socket(raw_sock, server_hostname=host)
            else:
                self.sock = raw_sock
            self.fp = self.sock.makefile("rb")

            password = unquote(parsed.password) if parsed.password else None
            username = unquote(parsed.username) if parsed.username else None
            if password:
                if username:
                    reply = self.command("AUTH", username, password)
                else:
                    reply = self.command("AUTH", password)
                if str(reply).upper() != "OK":
                    raise ValkeyError(f"AUTH failed: {reply}")

            if db_index is not None:
                reply = self.command("SELECT", db_index)
                if str(reply).upper() != "OK":
                    raise ValkeyError(f"SELECT failed: {reply}")

            pong = self.command("PING")
            if str(pong).upper() != "PONG":
                raise ValkeyError(f"PING failed: {pong}")
        except Exception:
            if self.sock is None:
                try:
                    raw_sock.close()
                except OSError:
                    pass
            self.close()
            raise

    def __enter__(self) -> ValkeyClient:
        return self

    def __exit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
        self.close()

    def close(self) -> None:
        """Close the underlying buffered stream and socket."""
        if self.fp is not None:
            try:
                self.fp.close()
            except OSError:
                pass
            self.fp = None
        if self.sock is not None:
            try:
                self.sock.close()
            except OSError:
                pass
            self.sock = None

    def command(self, *args: Any) -> Any:
        """Send one RESP command and return its decoded reply."""
        if self.sock is None or self.fp is None:
            raise ValkeyError("Connection is closed")
        encoded: list[bytes] = []
        for arg in args:
            if isinstance(arg, bytes):
                encoded.append(arg)
            elif isinstance(arg, str):
                encoded.append(arg.encode("utf-8"))
            else:
                encoded.append(str(arg).encode("utf-8"))
        payload = b"".join(
            b"$%d\r\n%s\r\n" % (len(part), part) for part in encoded
        )
        self.sock.sendall(b"*%d\r\n%s" % (len(encoded), payload))
        return self._read_reply()

    def _read_line(self) -> bytes:
        assert self.fp is not None
        line = self.fp.readline()
        if not line:
            raise ValkeyError("Connection closed by server")
        if not line.endswith(b"\r\n"):
            raise ValkeyError(f"Malformed reply: {line!r}")
        return line[:-2]

    def _read_n(self, n: int) -> bytes:
        assert self.fp is not None
        target = n + 2
        data = bytearray()
        while len(data) < target:
            chunk = self.fp.read(target - len(data))
            if not chunk:
                raise ValkeyError("Connection closed mid-reply")
            data.extend(chunk)
        if not data.endswith(b"\r\n"):
            raise ValkeyError("Malformed bulk reply: missing CRLF terminator")
        return bytes(data[:-2])

    def _read_reply(self) -> Any:
        line = self._read_line()
        rtype, rest = line[:1], line[1:]
        if rtype == b"+":
            return rest.decode("utf-8", "replace")
        if rtype == b"-":
            raise ValkeyError(rest.decode("utf-8", "replace"))
        if rtype == b":":
            return int(rest)
        if rtype == b"$":
            n = int(rest)
            if n < -1:
                raise ValkeyError(f"Invalid bulk string length: {n}")
            if n == -1:
                return None
            return self._read_n(n).decode("utf-8", "replace")
        if rtype == b"*":
            n = int(rest)
            if n < -1:
                raise ValkeyError(f"Invalid array length: {n}")
            if n == -1:
                return None
            return [self._read_reply() for _ in range(n)]
        raise ValkeyError(f"Unknown reply type: {line!r}")


def fetch_journal_entries(
    unit: str, since: str | None, until: str | None
) -> Iterator[dict[str, Any]]:
    """Run journalctl and stream one dict per journal entry."""
    cmd = ["journalctl", "-u", unit, "-o", "json", "--no-pager"]
    if since:
        cmd += ["--since", since]
    if until:
        cmd += ["--until", until]

    try:
        proc = subprocess.Popen(
            cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True
        )
    except FileNotFoundError as exc:
        raise SystemExit("Error: 'journalctl' command not found.") from exc

    completed = False
    try:
        assert proc.stdout is not None
        for raw_line in proc.stdout:
            line = raw_line.strip()
            if not line:
                continue
            try:
                entry = json.loads(line)
            except json.JSONDecodeError:
                continue
            if isinstance(entry, dict):
                yield entry
        completed = True
    finally:
        if not completed:
            proc.terminate()
            proc.wait()
        else:
            stderr_output = proc.stderr.read() if proc.stderr is not None else ""
            proc.wait()
            if proc.returncode != 0:
                if stderr_output:
                    sys.stderr.write(stderr_output)
                raise SystemExit(f"journalctl failed with exit code {proc.returncode}")


def message_text(entry: dict[str, Any]) -> str | None:
    """Extract MESSAGE text, handling journald byte arrays and multi-line lists."""
    msg = entry.get("MESSAGE")
    if msg is None:
        return None
    if isinstance(msg, list):
        if msg and all(isinstance(x, int) and 0 <= x <= 255 for x in msg):
            return bytes(msg).decode("utf-8", errors="replace")
        return "\n".join(str(part) for part in msg)
    return str(msg)


def entry_timestamp(entry: dict[str, Any]) -> str | None:
    """Convert __REALTIME_TIMESTAMP microseconds to a UTC ISO 8601 string."""
    raw = entry.get("__REALTIME_TIMESTAMP")
    if raw is None:
        return None
    try:
        micros = int(raw)
    except (TypeError, ValueError):
        return None
    dt = datetime.datetime.fromtimestamp(micros / 1_000_000, tz=datetime.timezone.utc)
    return dt.isoformat(timespec="microseconds")


def classify(message: str) -> tuple[str, str | None, str | None, int | None] | None:
    """Return (type, user, ip, port) for a message, or None if not anomalous."""
    for anomaly_type, pattern in ANOMALY_PATTERNS:
        match = pattern.search(message)
        if not match:
            continue
        fields = PATTERN_FIELDS[anomaly_type]
        groups = match.groups()
        user: str | None = None
        ip: str | None = None
        port: int | str | None = None
        for value, field in zip(groups, fields):
            if field == "user":
                user = value
            elif field == "ip":
                ip = value
            elif field == "port":
                port = value
        parsed_port: int | None = None
        if port is not None:
            try:
                parsed_port = int(port)
            except ValueError:
                parsed_port = None
        user = user or None
        ip = ip or None
        return anomaly_type, user, ip, parsed_port
    return None


def build_records(entries: Iterable[dict[str, Any]]) -> list[dict[str, Any]]:
    """Turn journal entries into deduplicable anomaly records."""
    records: list[dict[str, Any]] = []
    for entry in entries:
        message = message_text(entry)
        if not message:
            continue
        result = classify(message)
        if result is None:
            continue
        anomaly_type, user, ip, port = result
        cursor = entry.get("__CURSOR") or ""
        stamp = entry_timestamp(entry)
        if cursor:
            event_id = hashlib.sha1(str(cursor).encode("utf-8")).hexdigest()
        else:
            fallback = f"{stamp}|{entry.get('_PID')}|{message}"
            event_id = hashlib.sha1(fallback.encode("utf-8")).hexdigest()
        records.append(
            {
                "id": event_id,
                "ts": stamp,
                "host": entry.get("_HOSTNAME"),
                "pid": entry.get("_PID"),
                "type": anomaly_type,
                "user": user,
                "ip": ip,
                "port": port,
                "message": message,
            }
        )
    return records


def store_records(
    client: ValkeyClient, records: Iterable[dict[str, Any]]
) -> tuple[int, int]:
    """Write records to Valkey, deduplicating on the event id.

    Returns (written, skipped).
    """
    written = skipped = 0
    for rec in records:
        added = client.command("SADD", SEEN_KEY, rec["id"])
        if added != 1:
            skipped += 1
            continue
        client.command("RPUSH", LIST_KEY, json.dumps(rec, ensure_ascii=False))
        if rec["ip"]:
            client.command("HINCRBY", IP_STATS_KEY, rec["ip"], 1)
        written += 1
    now = datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds")
    client.command("SET", LAST_RUN_KEY, now)
    return written, skipped


def main() -> None:
    parser = argparse.ArgumentParser(
        description="Analyze SSH logs and store anomalous events in Valkey."
    )
    parser.add_argument(
        "--unit", default="ssh", help="systemd unit to read (default: ssh)"
    )
    parser.add_argument(
        "--since",
        default=None,
        help="journalctl --since spec, e.g. '2026-12-01' or '-1h'",
    )
    parser.add_argument("--until", default=None, help="journalctl --until spec")
    parser.add_argument(
        "--limit", type=int, default=None, help="store at most N anomalies"
    )
    parser.add_argument(
        "--timeout",
        type=float,
        default=10.0,
        help="Valkey connection timeout in seconds (default: 10.0)",
    )
    parser.add_argument(
        "--dry-run", action="store_true", help="print what would be stored and exit"
    )
    args = parser.parse_args()

    if args.limit is not None and args.limit < 0:
        parser.error("--limit must be >= 0")
    if args.timeout <= 0:
        parser.error("--timeout must be > 0")

    uri = os.environ.get("VALKEY_URI")
    if not args.dry_run and not uri:
        raise SystemExit("Error: VALKEY_URI environment variable is not set.")

    entries = fetch_journal_entries(args.unit, args.since, args.until)
    records = build_records(entries)
    if args.limit is not None:
        records = records[: args.limit]

    if not records:
        print("No anomalous SSH log entries found.")
        return

    by_type: dict[str, int] = {}
    for rec in records:
        by_type[rec["type"]] = by_type.get(rec["type"], 0) + 1
    print(f"Found {len(records)} anomalous entries:")
    for anomaly_type, count in sorted(by_type.items(), key=lambda kv: -kv[1]):
        print(f"  {anomaly_type:<18} {count}")

    if args.dry_run:
        print("\nDry run: no data written. Records that would be stored:")
        for rec in records:
            print(json.dumps(rec, ensure_ascii=False))
        return

    assert uri is not None
    try:
        with ValkeyClient(uri, timeout=args.timeout) as client:
            written, skipped = store_records(client, records)
    except (ValkeyError, OSError) as exc:
        raise SystemExit(f"Error: Valkey operation failed: {exc}") from exc

    print(
        f"\nStored {written} new records in '{LIST_KEY}' "
        f"({skipped} duplicates skipped)."
    )
    print(f"Per-IP counters updated in '{IP_STATS_KEY}'.")


if __name__ == "__main__":
    main()
