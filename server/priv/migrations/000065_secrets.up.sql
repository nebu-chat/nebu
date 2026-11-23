-- 000065_secrets.up.sql
-- secrets-module/secrets-foundation (ADR-033 §2, ADR-031 pattern).
--
-- Versioned, append-only store for purpose-bound secrets (`module.function.name`).
--
--   secrets          one row per registered secret name; `active_version` is the pointer
--                    to the version that `Nebu.Secrets.fetch/1` serves (NULL = none).
--   secret_versions  the immutable version ledger. `ciphertext` is a SecretBox v2 blob bound
--                    to (name, version) by a structured AAD (Nebu.Secrets.aad/2); the
--                    fingerprint is a truncated keyed HMAC-SHA256 of the cleartext
--                    (key derived from the SecretBox keyring) (AC12).
--
-- NOTE on numbering: renumbered 000040 -> 000065 after the rebase onto main (000040-000064 were
-- taken by the oauth and e2ee branches). If another renumber is needed, rename this pair and
-- update Nebu.Secrets.MigrationTest and Nebu.Matrix.MigrationsGrantTest.

CREATE TABLE secrets (
    name           TEXT        PRIMARY KEY,
    type           TEXT        NOT NULL CHECK (type IN ('string', 'pem')),
    active_version INTEGER,
    created_at     TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE secret_versions (
    name        TEXT        NOT NULL REFERENCES secrets(name),
    version     INTEGER     NOT NULL CHECK (version > 0),
    ciphertext  TEXT        NOT NULL,
    fingerprint TEXT        NOT NULL,
    created_by  TEXT        NOT NULL,
    created_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
    revoked_at  TIMESTAMPTZ,
    revoked_by  TEXT,
    not_after   TIMESTAMPTZ,
    PRIMARY KEY (name, version),
    CHECK ((revoked_at IS NULL) = (revoked_by IS NULL))
);

-- The active pointer references an existing version. DEFERRABLE INITIALLY DEFERRED because
-- the secrets row is created before its first version and the pointer is set in the same
-- transaction as the version insert.
ALTER TABLE secrets
    ADD FOREIGN KEY (name, active_version) REFERENCES secret_versions (name, version)
    DEFERRABLE INITIALLY DEFERRED;

-- ─── Immutability guarantee (ADR-031 pattern) ───────────────────────────────
-- Fires for every role, including the table owner, and raises SQLSTATE 23001
-- (restrict_violation). The ONLY permitted change to a secret_versions row is stamping
-- revoked_at/revoked_by once (NULL -> non-NULL) with every other column unchanged.
-- Rows are never removed: row deletion and TRUNCATE are always rejected.
CREATE OR REPLACE FUNCTION secret_versions_immutable()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = pg_catalog, public
AS $$
BEGIN
    IF TG_OP = 'UPDATE' THEN
        IF OLD.revoked_at IS NULL
           AND OLD.revoked_by IS NULL
           AND NEW.revoked_at IS NOT NULL
           AND NEW.revoked_by IS NOT NULL
           AND NEW.name = OLD.name
           AND NEW.version = OLD.version
           AND NEW.ciphertext = OLD.ciphertext
           AND NEW.fingerprint = OLD.fingerprint
           AND NEW.created_by = OLD.created_by
           AND NEW.created_at = OLD.created_at
           AND NEW.not_after IS NOT DISTINCT FROM OLD.not_after
        THEN
            RETURN NEW;
        END IF;
    END IF;

    RAISE EXCEPTION
        'secret_versions is an append-only ledger: % is not permitted', TG_OP
        USING ERRCODE = 'restrict_violation';   -- SQLSTATE 23001
END;
$$;

CREATE TRIGGER secret_versions_no_update
    BEFORE UPDATE ON secret_versions
    FOR EACH ROW EXECUTE FUNCTION secret_versions_immutable();

CREATE TRIGGER secret_versions_no_remove
    BEFORE DELETE ON secret_versions
    FOR EACH ROW EXECUTE FUNCTION secret_versions_immutable();

CREATE TRIGGER secret_versions_no_truncate
    BEFORE TRUNCATE ON secret_versions
    EXECUTE FUNCTION secret_versions_immutable();

-- ─── Grants (post-squash migration convention, MigrationsGrantTest) ─────────
-- UPDATE on secret_versions exists only for the revoke transition (constrained by the
-- trigger above); UPDATE on secrets moves the active_version pointer. Nothing is ever
-- removed, so there is deliberately no further privilege and no sequence grant (neither
-- table has an auto-increment column).
GRANT SELECT, INSERT, UPDATE ON secrets TO nebu_app;
GRANT SELECT, INSERT, UPDATE ON secret_versions TO nebu_app;

-- The deployment's default privileges (dev/postgres/init/01-roles.sql) also hand the app
-- role the row-removal privilege on every NEW table. Withdraw it again: nothing in this
-- domain is ever removed. The REVOKE also applies when nebu_app owns the tables, but an owner
-- can re-grant itself; the trigger above is the authoritative guarantee in every case.
REVOKE DELETE ON secrets FROM nebu_app;
REVOKE DELETE ON secret_versions FROM nebu_app;
