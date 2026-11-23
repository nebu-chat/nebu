-- Reverses 000066_media_storage_target_changed_at.up.sql.
ALTER TABLE media_storage_config
    DROP COLUMN IF EXISTS target_changed_at;

COMMENT ON COLUMN media_storage_config.access_key_encrypted IS NULL;
COMMENT ON COLUMN media_storage_config.secret_key_encrypted IS NULL;
