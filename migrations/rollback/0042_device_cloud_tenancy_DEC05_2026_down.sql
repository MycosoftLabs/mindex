-- Reverses 0042_device_cloud_tenancy_DEC05_2026.sql.
--
-- DRAFT for review. Destroys every row in schema device_cloud; take a snapshot first and run only
-- with Morgan's approval. Idempotent: safe to run when 0042 was never applied or already reversed.
-- The schema is dropped without CASCADE, so anything else created inside it stops the rollback
-- instead of being removed silently.

BEGIN;

DROP TABLE IF EXISTS device_cloud.device_freshness;
DROP TABLE IF EXISTS device_cloud.device_liveness;
DROP TABLE IF EXISTS device_cloud.presence_receipts;
DROP TABLE IF EXISTS device_cloud.telemetry_rollup_1h;
DROP TABLE IF EXISTS device_cloud.telemetry_rollup_5m;
DROP TABLE IF EXISTS device_cloud.telemetry_rollup_1m;
DROP TABLE IF EXISTS device_cloud.revocations;
DROP TABLE IF EXISTS device_cloud.device_code_grants;
DROP TABLE IF EXISTS device_cloud.claim_codes;
DROP TABLE IF EXISTS device_cloud.device_ownership;
DROP TABLE IF EXISTS device_cloud.tenants;

DROP DOMAIN IF EXISTS device_cloud.sha256;
DROP DOMAIN IF EXISTS device_cloud.device_id;
DROP DOMAIN IF EXISTS device_cloud.uint64;

DROP SCHEMA IF EXISTS device_cloud;

COMMIT;
