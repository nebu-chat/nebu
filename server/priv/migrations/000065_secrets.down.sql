-- Reverses 000065_secrets.up.sql.
--
-- CASCADE drops the circular foreign key between the two tables (secrets.active_version ->
-- secret_versions); dropping secret_versions also drops its triggers.
DROP TABLE IF EXISTS secrets CASCADE;
DROP TABLE IF EXISTS secret_versions CASCADE;
DROP FUNCTION IF EXISTS secret_versions_immutable();
