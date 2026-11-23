-- secrets-module/media-storage-consumes-secrets (ADR-033 section 7.3), AC9.1 and AC5.
--
-- AC9.1: credentials stay bound to their target. The storage credentials now live in the Secrets module
-- (media.storage.access_key_id / media.storage.secret_access_key), not in this row, so the row records WHEN the
-- target (endpoint or Use SSL) last changed: `Nebu.Media.StorageConfig.upsert/2` writes the time with the change,
-- and a credential that comes from a database version applies to the stored target only if that version was created
-- at or after it. NULL = no change was ever recorded (every existing row stays NULL: no default, nullable).
ALTER TABLE media_storage_config
    ADD COLUMN IF NOT EXISTS target_changed_at TIMESTAMPTZ;

-- AC5: the two credential columns are no longer read or written by the application. The values were copied into the
-- Secrets store by Nebu.Secrets.Migration.StorageCredentials (supervised boot task). The columns are kept for one
-- release and dropped in a follow-up.
COMMENT ON COLUMN media_storage_config.access_key_encrypted IS
    'deprecated: replaced by the secret media.storage.access_key_id (Nebu.Secrets); no longer read or written, dropped in a follow-up release';
COMMENT ON COLUMN media_storage_config.secret_key_encrypted IS
    'deprecated: replaced by the secret media.storage.secret_access_key (Nebu.Secrets); no longer read or written, dropped in a follow-up release';

-- No new GRANT needed: ALTER TABLE on media_storage_config, which 000024_media_storage_config.up.sql already granted to
-- nebu_app at table level (the new column is covered). The RLS policies are row-scoped (id = 1), not column-scoped.
