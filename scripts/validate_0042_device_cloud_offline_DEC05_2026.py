"""Offline validation of migration 0042 (device cloud tenancy) against a throwaway PostgreSQL.

Never connects to a shared database: it starts a private server with `pgserver` in a fresh temp
directory and deletes it afterwards. Requires `pip install pglast pgserver psycopg2-binary` in a
scratch virtualenv.

Checks: grammar parse of both files, apply, re-apply (idempotency), constraint behaviour, rollback,
re-rollback and re-apply after rollback.
"""

from __future__ import annotations

import shutil
import sys
import tempfile
from pathlib import Path

import pglast
import pgserver
import psycopg2

ROOT = Path(__file__).resolve().parents[1]
UP = ROOT / "migrations" / "0042_device_cloud_tenancy_DEC05_2026.sql"
DOWN = ROOT / "migrations" / "rollback" / "0042_device_cloud_tenancy_DEC05_2026_down.sql"

TEST_TENANT = "00000000-0000-4000-8000-0000000000a1"
CUSTOMER_TENANT = "00000000-0000-4000-8000-0000000000c1"
UINT64_MAX = "18446744073709551615"

results: list[tuple[str, bool]] = []


def check(name: str, ok: bool) -> None:
    results.append((name, ok))
    print(f"{'PASS' if ok else 'FAIL'}  {name}")


def run_file(conn, path: Path) -> None:
    with conn.cursor() as cur:
        cur.execute(path.read_text("utf-8"))


def accepts(conn, sql: str, params: tuple = ()) -> bool:
    with conn.cursor() as cur:
        cur.execute("SAVEPOINT probe")
        try:
            cur.execute(sql, params)
        except psycopg2.Error as exc:
            cur.execute("ROLLBACK TO SAVEPOINT probe")
            # Only data and integrity violations count as the constraint doing its job; anything
            # else (undefined column, syntax) means the probe itself is wrong.
            if (exc.pgcode or "")[:2] not in ("22", "23"):
                raise
            return False
        cur.execute("RELEASE SAVEPOINT probe")
        return True


def schema_objects(conn) -> int:
    with conn.cursor() as cur:
        cur.execute(
            "SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace "
            "WHERE n.nspname = 'device_cloud'"
        )
        return cur.fetchone()[0]


def schema_exists(conn) -> bool:
    with conn.cursor() as cur:
        cur.execute("SELECT 1 FROM pg_namespace WHERE nspname = 'device_cloud'")
        return cur.fetchone() is not None


def behaviour(conn) -> None:
    ownership = (
        "INSERT INTO device_cloud.device_ownership "
        "(device_id, tenant_id, tenant_kind, is_synthetic, claim_method) "
        "VALUES (%s, %s, %s, %s, 'claim_code')"
    )
    rollup = (
        "INSERT INTO device_cloud.telemetry_rollup_5m (tenant_id, device_id, metric, bucket_start, "
        "sample_count, min_value, max_value, sum_value, last_value, last_ts, max_seq) "
        "VALUES (%s, 'mycobrain-syn0001', 'temperature_c', %s, 1, 1, 1, 1, 1, %s, %s)"
    )
    grant = (
        "INSERT INTO device_cloud.device_code_grants (device_code_sha256, user_code, client_id, "
        "device_type, agent_version, platform, expires_at, request_id) VALUES "
        "(%s, %s, 'mycosoft-bridge-agent', 'bridge', '0.0.0', 'linux', now() + interval '10 min', "
        "gen_random_uuid())"
    )
    receipt = (
        "INSERT INTO device_cloud.presence_receipts "
        "(tenant_id, device_id, kind, received_at, is_backfill, boot_id, seq) "
        "VALUES (%s, 'mycobrain-syn0001', %s, now(), %s, %s, %s)"
    )
    with conn.cursor() as cur:
        cur.execute("BEGIN")
        cur.execute(
            "INSERT INTO device_cloud.tenants (tenant_id, kind, display_name) VALUES "
            "(%s, 'test', 'SYNTHETIC test tenant'), (%s, 'customer', 'SYNTHETIC customer')",
            (TEST_TENANT, CUSTOMER_TENANT),
        )
    t, c = TEST_TENANT, CUSTOMER_TENANT
    check(
        "synthetic device in test tenant accepted",
        accepts(conn, ownership, ("mycobrain-syn0001", t, "test", True)),
    )
    check(
        "synthetic device in customer tenant rejected",
        not accepts(conn, ownership, ("mycobrain-syn0002", c, "customer", True)),
    )
    check(
        "tenant_kind must match tenant",
        not accepts(conn, ownership, ("mycobrain-syn0003", c, "test", True)),
    )
    check(
        "second active owner rejected (case-insensitive)",
        not accepts(conn, ownership, ("MYCOBRAIN-SYN0001", c, "customer", False)),
    )
    check(
        "test tenant owning synthetic cannot become customer",
        not accepts(
            conn, "UPDATE device_cloud.tenants SET kind = 'customer' WHERE tenant_id = %s", (t,)
        ),
    )
    for word in ("fleet", "FLEET", "Stream", "ota"):
        check(
            f"reserved device id {word!r} rejected",
            not accepts(conn, ownership, (word, c, "customer", False)),
        )
    check(
        "device id with slash rejected", not accepts(conn, ownership, ("a/b", c, "customer", False))
    )
    check(
        "device id of 129 chars rejected",
        not accepts(conn, ownership, ("a" * 129, c, "customer", False)),
    )
    aligned, late = "2026-12-05T08:05:00Z", "2026-12-05T08:05:30Z"
    check("uint64 max accepted", accepts(conn, rollup, (t, aligned, aligned, UINT64_MAX)))
    check(
        "uint64 max + 1 rejected",
        not accepts(conn, rollup, (t, "2026-12-05T08:10:00Z", aligned, "18446744073709551616")),
    )
    check(
        "negative uint64 rejected",
        not accepts(conn, rollup, (t, "2026-12-05T08:10:00Z", aligned, "-1")),
    )
    check("misaligned 5m bucket rejected", not accepts(conn, rollup, (t, late, aligned, "1")))
    with conn.cursor() as cur:
        cur.execute("SELECT max_seq::text FROM device_cloud.telemetry_rollup_5m")
        check("uint64 max round-trips exactly", cur.fetchone()[0] == UINT64_MAX)
    digest_a, digest_b, digest_c = b"\x01" * 32, b"\x02" * 32, b"\x03" * 31
    check("pending user code accepted", accepts(conn, grant, (digest_a, "BCDFGHJK")))
    check("duplicate pending user code rejected", not accepts(conn, grant, (digest_b, "BCDFGHJK")))
    check("user code with vowel rejected", not accepts(conn, grant, (digest_b, "BCDFGHJA")))
    check("short digest rejected", not accepts(conn, grant, (digest_c, "BCDFGHJL")))
    check(
        "approved grant without tenant rejected",
        not accepts(conn, "UPDATE device_cloud.device_code_grants SET status = 'approved'"),
    )
    check("live receipt accepted", accepts(conn, receipt, (t, "telemetry", False, "boot-1", "1")))
    check(
        "duplicate (device, boot, seq) rejected",
        not accepts(conn, receipt, (t, "presence_online", False, "boot-1", "1")),
    )
    check(
        "backfill lifecycle event rejected",
        not accepts(conn, receipt, (t, "lifecycle_connected", True, None, None)),
    )
    check(
        "claim code consumed without tenant rejected",
        not accepts(
            conn,
            "INSERT INTO device_cloud.claim_codes (claim_code_sha256, device_id, consumed_at) VALUES (%s, 'mycobrain-syn0001', now())",
            (digest_b,),
        ),
    )
    check(
        "revocation of a membership rejected (website owns memberships)",
        not accepts(
            conn,
            "INSERT INTO device_cloud.revocations (subject_kind, subject_ref, reason, revoked_by) "
            "VALUES ('membership', 'x', 'test', 'SYNTHETIC')",
        ),
    )
    with conn.cursor() as cur:
        cur.execute(
            "SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace "
            "WHERE n.nspname = 'device_cloud' AND c.relname ILIKE '%%member%%'"
        )
        check("registry holds no membership table", cur.fetchone()[0] == 0)
        cur.execute("ROLLBACK")


def main() -> int:
    for path in (UP, DOWN):
        try:
            pglast.parse_sql(path.read_text("utf-8"))
            check(f"grammar parse {path.name}", True)
        except pglast.parser.ParseError as exc:
            check(f"grammar parse {path.name}: {exc}", False)
    workdir = Path(tempfile.mkdtemp(prefix="g1_pg_"))
    server = pgserver.get_server(workdir / "data", cleanup_mode="stop")
    try:
        conn = psycopg2.connect(server.get_uri())
        conn.autocommit = True
        with conn.cursor() as cur:
            cur.execute("SHOW server_version")
            print("throwaway server", cur.fetchone()[0], "at", workdir)
        run_file(conn, UP)
        created = schema_objects(conn)
        check(f"apply creates objects ({created})", created > 0)
        run_file(conn, UP)
        check("re-apply is a no-op", schema_objects(conn) == created)
        behaviour(conn)
        run_file(conn, DOWN)
        check("rollback removes schema", not schema_exists(conn))
        run_file(conn, DOWN)
        check("re-rollback is a no-op", not schema_exists(conn))
        run_file(conn, UP)
        check("re-apply after rollback", schema_objects(conn) == created)
        conn.close()
    finally:
        server.cleanup()
        shutil.rmtree(workdir, ignore_errors=True)
    failed = [name for name, ok in results if not ok]
    print(f"{len(results) - len(failed)} passed, {len(failed)} failed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
