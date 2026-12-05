-- 0042_device_cloud_tenancy_DEC05_2026.sql
-- Device cloud G1: tenancy, claims, enrolment, revocation, rollups and liveness.
--
-- DRAFT for review. Do not apply to any shared or production database without Morgan's approval.
-- Contract: MAS docs/device_cloud_g1_dec05 (bundle f645c63d / f581085a), spec sections (b), (e.2),
-- (f)(i), (f)(ii) and (g).1/(g).9.
-- Numbering: 0042 because 0041 is used twice on unmerged branches.
-- Reverse with migrations/rollback/0042_device_cloud_tenancy_DEC05_2026_down.sql. The rollback
-- lives in a subdirectory because docker-compose.yml mounts migrations/ as
-- docker-entrypoint-initdb.d, which runs every top-level .sql file on a fresh volume.
--
-- Idempotent: every object is created only when absent, so re-running is a no-op.
-- Requires PostgreSQL 13+ (core gen_random_uuid()).
--
-- The schema is `device_cloud`, not `devices`, because MAS migration 007 already owns `devices`.
-- Nothing here alters existing MINDEX schemas. telemetry.* keeps its signed bigint envelope_seq;
-- values above 2^63 - 1 live only here (spec (e.2)).

BEGIN;

CREATE SCHEMA IF NOT EXISTS device_cloud;

COMMENT ON SCHEMA device_cloud IS
    'Device cloud G1 (contract v0.1.1). Tenancy, claims, enrolment, revocation, rollups, liveness.';

-- ---------------------------------------------------------------------------------------------
-- Domains
-- ---------------------------------------------------------------------------------------------

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_type t JOIN pg_namespace n ON n.oid = t.typnamespace
        WHERE n.nspname = 'device_cloud' AND t.typname = 'uint64'
    ) THEN
        CREATE DOMAIN device_cloud.uint64 AS numeric(20, 0)
            CHECK (VALUE >= 0 AND VALUE <= 18446744073709551615);
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_type t JOIN pg_namespace n ON n.oid = t.typnamespace
        WHERE n.nspname = 'device_cloud' AND t.typname = 'device_id'
    ) THEN
        -- Route words are reserved case-insensitively (v0.1.1-CL6, spec (g).9).
        CREATE DOMAIN device_cloud.device_id AS text
            CHECK (
                VALUE ~ '^[A-Za-z0-9._-]{1,128}$'
                AND lower(VALUE) NOT IN (
                    'claim', 'provision', 'bridge', 'ingest', 'alerts',
                    'fleet', 'map', 'stream', 'mesh', 'ota'
                )
            );
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_type t JOIN pg_namespace n ON n.oid = t.typnamespace
        WHERE n.nspname = 'device_cloud' AND t.typname = 'sha256'
    ) THEN
        CREATE DOMAIN device_cloud.sha256 AS bytea CHECK (octet_length(VALUE) = 32);
    END IF;
END
$$;

COMMENT ON DOMAIN device_cloud.uint64 IS
    'Full uint64 0..18446744073709551615. APIs emit it as an exact decimal string.';
COMMENT ON DOMAIN device_cloud.device_id IS
    'Contract DeviceIdString; reserved route words rejected case-insensitively (v0.1.1-CL6).';
COMMENT ON DOMAIN device_cloud.sha256 IS 'A SHA-256 digest. Secrets are stored only as digests.';

-- ---------------------------------------------------------------------------------------------
-- Tenancy
-- ---------------------------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS device_cloud.tenants (
    tenant_id    uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    kind         text NOT NULL CHECK (kind IN ('customer', 'internal', 'test')),
    display_name text NOT NULL CHECK (length(display_name) BETWEEN 1 AND 128),
    created_at   timestamptz NOT NULL DEFAULT now(),
    disabled_at  timestamptz,
    -- Target of the composite foreign keys that confine synthetic devices to test tenants.
    UNIQUE (tenant_id, kind)
);

COMMENT ON TABLE device_cloud.tenants IS
    'Device-service tenants. kind=test is the only kind allowed to own synthetic devices.';

-- No membership table. The website (Supabase) is the only membership authority; every request
-- carries the signed act_tenant and act_role, and the device service and this registry never
-- hold user memberships. Roles beyond act_role owner|member are clarification G1-CP-01.

-- ---------------------------------------------------------------------------------------------
-- Device ownership (claim / release history)
-- ---------------------------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS device_cloud.device_ownership (
    ownership_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    device_id    device_cloud.device_id NOT NULL,
    tenant_id    uuid NOT NULL,
    tenant_kind  text NOT NULL,
    is_synthetic boolean NOT NULL DEFAULT false,
    display_name text CHECK (display_name IS NULL OR length(display_name) <= 128),
    claimed_at   timestamptz NOT NULL DEFAULT now(),
    claimed_by   uuid,
    claim_method text NOT NULL CHECK (claim_method IN ('claim_code', 'device_code', 'staff')),
    released_at  timestamptz,
    released_by  uuid,
    FOREIGN KEY (tenant_id, tenant_kind)
        REFERENCES device_cloud.tenants (tenant_id, kind) ON UPDATE CASCADE,
    -- Synthetic devices exist only in test tenants. Changing a tenant's kind away from test
    -- while it owns synthetic devices fails through the cascaded check.
    CHECK (NOT is_synthetic OR tenant_kind = 'test'),
    CHECK (released_at IS NULL OR released_at >= claimed_at)
);

COMMENT ON TABLE device_cloud.device_ownership IS
    'Ownership history. One active row (released_at IS NULL) per device, case-insensitively.';

CREATE UNIQUE INDEX IF NOT EXISTS device_ownership_one_active_idx
    ON device_cloud.device_ownership (lower(device_id)) WHERE released_at IS NULL;

CREATE INDEX IF NOT EXISTS device_ownership_tenant_active_idx
    ON device_cloud.device_ownership (tenant_id, device_id) WHERE released_at IS NULL;

-- ---------------------------------------------------------------------------------------------
-- Claim codes (printed on boards; stored only as SHA-256 digests)
-- ---------------------------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS device_cloud.claim_codes (
    claim_code_sha256  device_cloud.sha256 PRIMARY KEY,
    device_id          device_cloud.device_id NOT NULL,
    is_synthetic       boolean NOT NULL DEFAULT false,
    created_at         timestamptz NOT NULL DEFAULT now(),
    expires_at         timestamptz,
    consumed_at        timestamptz,
    consumed_by_tenant uuid REFERENCES device_cloud.tenants (tenant_id),
    revoked_at         timestamptz,
    CHECK ((consumed_at IS NULL) = (consumed_by_tenant IS NULL)),
    CHECK (expires_at IS NULL OR expires_at > created_at)
);

COMMENT ON TABLE device_cloud.claim_codes IS
    'Board claim codes (ClaimRequest.claim_code, 8..128 chars). Only the SHA-256 digest is '
    'stored. An unknown, consumed, expired or revoked code returns 404 without saying which.';

CREATE INDEX IF NOT EXISTS claim_codes_device_idx
    ON device_cloud.claim_codes (lower(device_id));

-- ---------------------------------------------------------------------------------------------
-- Device-code enrolment (RFC 8628, spec (b)) for bridge, Jetson and droid agents
-- ---------------------------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS device_cloud.device_code_grants (
    device_code_sha256 device_cloud.sha256 PRIMARY KEY,
    -- Normalised: upper case, hyphen removed. Contract UserCode alphabet has no vowels.
    user_code          char(8) NOT NULL CHECK (user_code ~ '^[BCDFGHJKLMNPQRSTVWXZ]{8}$'),
    client_id          text NOT NULL CHECK (
        client_id IN ('mycosoft-bridge-agent', 'mycosoft-jetson-agent', 'mycosoft-droid-agent')
    ),
    device_type        text NOT NULL CHECK (device_type IN ('bridge', 'jetson-gateway', 'droid')),
    agent_version      text NOT NULL CHECK (length(agent_version) BETWEEN 1 AND 32),
    platform           text NOT NULL CHECK (platform IN ('windows', 'macos', 'linux')),
    hostname_hint      text CHECK (hostname_hint IS NULL OR length(hostname_hint) <= 64),
    status             text NOT NULL DEFAULT 'pending'
        CHECK (status IN ('pending', 'approved', 'denied', 'expired', 'consumed')),
    requested_at       timestamptz NOT NULL DEFAULT now(),
    expires_at         timestamptz NOT NULL,
    poll_interval_s    integer NOT NULL DEFAULT 5 CHECK (poll_interval_s BETWEEN 1 AND 60),
    last_polled_at     timestamptz,
    decided_at         timestamptz,
    decided_by         uuid,
    approved_tenant    uuid REFERENCES device_cloud.tenants (tenant_id),
    display_name       text CHECK (display_name IS NULL OR length(display_name) <= 128),
    device_id          device_cloud.device_id,
    consumed_at        timestamptz,
    request_id         uuid NOT NULL,
    CHECK (expires_at > requested_at),
    CHECK (status <> 'approved' OR (approved_tenant IS NOT NULL AND decided_at IS NOT NULL)),
    CHECK (status <> 'consumed' OR (approved_tenant IS NOT NULL AND consumed_at IS NOT NULL
                                    AND device_id IS NOT NULL)),
    CHECK (status <> 'denied' OR decided_at IS NOT NULL)
);

COMMENT ON TABLE device_cloud.device_code_grants IS
    'RFC 8628 device authorization grants. The device_code is stored only as a digest; a '
    'user_code is unique among pending grants.';

CREATE UNIQUE INDEX IF NOT EXISTS device_code_grants_pending_user_code_idx
    ON device_cloud.device_code_grants (user_code) WHERE status = 'pending';

CREATE INDEX IF NOT EXISTS device_code_grants_expiry_idx
    ON device_cloud.device_code_grants (expires_at) WHERE status IN ('pending', 'approved');

-- ---------------------------------------------------------------------------------------------
-- Revocations
-- ---------------------------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS device_cloud.revocations (
    revocation_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    subject_kind  text NOT NULL CHECK (subject_kind IN (
        'device_token', 'device_credential', 'bootstrap_credential', 'ingest_session',
        'claims_kid', 'claim_code', 'device_code'
    )),
    -- An identifier, digest or kid. Never a secret value.
    subject_ref   text NOT NULL CHECK (length(subject_ref) BETWEEN 1 AND 256),
    tenant_id     uuid REFERENCES device_cloud.tenants (tenant_id),
    device_id     device_cloud.device_id,
    reason        text NOT NULL CHECK (length(reason) BETWEEN 1 AND 256),
    revoked_at    timestamptz NOT NULL DEFAULT now(),
    revoked_by    text NOT NULL CHECK (length(revoked_by) BETWEEN 1 AND 128),
    -- When the revoked artifact would have expired anyway; the row may be pruned after this.
    not_after     timestamptz,
    UNIQUE (subject_kind, subject_ref)
);

COMMENT ON TABLE device_cloud.revocations IS
    'Revocation records. subject_ref holds an id, digest or kid, never a secret.';

CREATE INDEX IF NOT EXISTS revocations_device_idx
    ON device_cloud.revocations (device_id) WHERE device_id IS NOT NULL;

-- ---------------------------------------------------------------------------------------------
-- Telemetry rollups (v0.1.1-CL1: agg=raw|1m|5m|1h|auto; raw stays in S3 Parquet)
-- tenant_id is part of the key so history stays with the tenant that owned the device when the
-- reading arrived. Retention windows are D4 proposals and are not enforced here.
-- ---------------------------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS device_cloud.telemetry_rollup_1m (
    tenant_id    uuid NOT NULL REFERENCES device_cloud.tenants (tenant_id),
    device_id    device_cloud.device_id NOT NULL,
    metric       text NOT NULL CHECK (metric ~ '^[a-z0-9_.]{1,64}$'),
    bucket_start timestamptz NOT NULL CHECK (extract(epoch FROM bucket_start)::numeric % 60 = 0),
    sample_count bigint NOT NULL CHECK (sample_count > 0),
    min_value    double precision NOT NULL,
    max_value    double precision NOT NULL,
    sum_value    double precision NOT NULL,
    last_value   double precision NOT NULL,
    last_ts      timestamptz NOT NULL,
    max_seq      device_cloud.uint64,
    updated_at   timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (tenant_id, device_id, metric, bucket_start),
    CHECK (min_value <= max_value)
);

CREATE TABLE IF NOT EXISTS device_cloud.telemetry_rollup_5m (
    tenant_id    uuid NOT NULL REFERENCES device_cloud.tenants (tenant_id),
    device_id    device_cloud.device_id NOT NULL,
    metric       text NOT NULL CHECK (metric ~ '^[a-z0-9_.]{1,64}$'),
    bucket_start timestamptz NOT NULL CHECK (extract(epoch FROM bucket_start)::numeric % 300 = 0),
    sample_count bigint NOT NULL CHECK (sample_count > 0),
    min_value    double precision NOT NULL,
    max_value    double precision NOT NULL,
    sum_value    double precision NOT NULL,
    last_value   double precision NOT NULL,
    last_ts      timestamptz NOT NULL,
    max_seq      device_cloud.uint64,
    updated_at   timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (tenant_id, device_id, metric, bucket_start),
    CHECK (min_value <= max_value)
);

CREATE TABLE IF NOT EXISTS device_cloud.telemetry_rollup_1h (
    tenant_id    uuid NOT NULL REFERENCES device_cloud.tenants (tenant_id),
    device_id    device_cloud.device_id NOT NULL,
    metric       text NOT NULL CHECK (metric ~ '^[a-z0-9_.]{1,64}$'),
    bucket_start timestamptz NOT NULL
        CHECK (extract(epoch FROM bucket_start)::numeric % 3600 = 0),
    sample_count bigint NOT NULL CHECK (sample_count > 0),
    min_value    double precision NOT NULL,
    max_value    double precision NOT NULL,
    sum_value    double precision NOT NULL,
    last_value   double precision NOT NULL,
    last_ts      timestamptz NOT NULL,
    max_seq      device_cloud.uint64,
    updated_at   timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (tenant_id, device_id, metric, bucket_start),
    CHECK (min_value <= max_value)
);

COMMENT ON TABLE device_cloud.telemetry_rollup_1m IS
    '1-minute rollups (agg=1m). Hot window only; retention is a D4 proposal (14 days).';
COMMENT ON TABLE device_cloud.telemetry_rollup_5m IS
    '5-minute rollups (agg=5m, UI default above 6 h). Retention is a D4 proposal (13 months).';
COMMENT ON TABLE device_cloud.telemetry_rollup_1h IS
    'Hourly rollups (agg=1h). Retention is a D4 proposal (5 years).';

-- ---------------------------------------------------------------------------------------------
-- Liveness (v0.1.1-CL2 rev 2). Connection liveness is measured in cloud receipt time and is
-- kept apart from observation freshness, which lives in its own table and never sets status.
-- ---------------------------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS device_cloud.presence_receipts (
    receipt_id      bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    tenant_id       uuid NOT NULL REFERENCES device_cloud.tenants (tenant_id),
    device_id       device_cloud.device_id NOT NULL,
    kind            text NOT NULL CHECK (kind IN (
        'presence_online', 'presence_offline', 'heartbeat', 'telemetry', 'event', 'ack',
        'ota_status', 'ingest_frame', 'ingest_heartbeat', 'ingest_closed',
        'lifecycle_connected', 'lifecycle_disconnected', 'lwt'
    )),
    -- Cloud receipt time (IoT rule timestamp() or the ingest API clock). Liveness uses only this.
    received_at     timestamptz NOT NULL,
    -- Device measurement time, when the message carries one. Never used for liveness.
    measured_at     timestamptz,
    -- buffered:true, a buffer/replay source, or receipt > max(2 x report interval, 300 s) late.
    is_backfill     boolean NOT NULL DEFAULT false,
    -- IoT Core lifecycle versionNumber, for newest-first ordering of lifecycle events.
    session_version bigint,
    boot_id         text CHECK (boot_id IS NULL OR length(boot_id) <= 64),
    seq             device_cloud.uint64,
    CHECK (NOT is_backfill OR kind NOT LIKE 'lifecycle_%')
);

COMMENT ON TABLE device_cloud.presence_receipts IS
    'Append-only liveness receipts. Backfill rows are kept but never advance last_seen.';

CREATE INDEX IF NOT EXISTS presence_receipts_device_time_idx
    ON device_cloud.presence_receipts (device_id, received_at DESC);

-- Frame dedupe key (device_id, boot_id, seq) from contract C4.
CREATE UNIQUE INDEX IF NOT EXISTS presence_receipts_dedupe_idx
    ON device_cloud.presence_receipts (device_id, boot_id, seq)
    WHERE boot_id IS NOT NULL AND seq IS NOT NULL;

CREATE TABLE IF NOT EXISTS device_cloud.device_liveness (
    device_id                 device_cloud.device_id PRIMARY KEY,
    tenant_id                 uuid NOT NULL REFERENCES device_cloud.tenants (tenant_id),
    liveness_profile          text NOT NULL DEFAULT 'v0.1-fallback'
        CHECK (liveness_profile IN ('v0.1-fallback', 'heartbeat-v1')),
    -- Newest received_at of a live uplink or of a lifecycle connect for the current session.
    last_seen                 timestamptz,
    last_connected_at         timestamptz,
    last_disconnected_at      timestamptz,
    disconnect_reason         text CHECK (disconnect_reason IS NULL OR length(disconnect_reason) <= 64),
    lifecycle_session_version bigint,
    lifecycle_event_at        timestamptz,
    last_backfill_received_at timestamptz,
    boot_id                   text CHECK (boot_id IS NULL OR length(boot_id) <= 64),
    last_seq                  device_cloud.uint64,
    updated_at                timestamptz NOT NULL DEFAULT now()
);

COMMENT ON TABLE device_cloud.device_liveness IS
    'Current connection liveness per device (v0.1.1-CL2 rev 2). status is derived from these '
    'receipt-time fields with profile v0.1-fallback (online <= 120 s, offline > 900 s) until D4.';

CREATE TABLE IF NOT EXISTS device_cloud.device_freshness (
    device_id         device_cloud.device_id PRIMARY KEY,
    tenant_id         uuid NOT NULL REFERENCES device_cloud.tenants (tenant_id),
    -- Measurement ts of the newest reading. Never used for status.
    last_telemetry_at timestamptz,
    report_interval_s integer CHECK (report_interval_s IS NULL OR report_interval_s > 0),
    updated_at        timestamptz NOT NULL DEFAULT now()
);

COMMENT ON TABLE device_cloud.device_freshness IS
    'Observation freshness (last_telemetry_at, data_freshness inputs). Never changes status.';

COMMIT;
