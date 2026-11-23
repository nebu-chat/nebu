-- 000067_config_compliance_claim_mutable.up.sql
-- Story compliance-admin-login (epic secrets-module, ADR-033 section 4).
--
-- Re-creates the server_config `config_update_mutable` RLS policy (the allowlist of keys the runtime role nebu_app may UPDATE; every other
-- key is write-once) with the list of 000056 VERBATIM plus TWO keys:
--
--   * compliance_group_claim:      the value the compliance login check looks for (empty = compliance login disabled)
--   * compliance_group_claim_path: the dot-path the value is looked up at (e.g. "groups" or "realm_access.roles")
--
-- Saved through Nebu.Admin.DB.save_config_audited (INSERT ... ON CONFLICT DO UPDATE): the FIRST save inserts the row, every later save updates
-- the EXISTING row, which fails the UPDATE USING check (an RLS error) unless the key is listed. No values are inserted: absent = disabled.
-- Rolling-deploy safe: old nodes only gain the ability to update the keys and never read them. Transaction-safe (no BEGIN / COMMIT, no CONCURRENTLY).

DROP POLICY IF EXISTS config_update_mutable ON server_config;
CREATE POLICY config_update_mutable ON server_config
    FOR UPDATE
    USING (
        key IN (
            'max_users', 'registration_enabled', 'default_room_visibility',
            'default_max_members', 'bootstrap_completed',
            'oidc_user_id_claim', 'oidc_displayname_claim', 'oidc_email_claim',
            'oidc_directory_enabled', 'oidc_directory_endpoint',
            'gdpr_retention_days', 'signing_key_id', 'compliance_mode_enabled',
            'scim_token_hash',
            'matrix_oidc_refresh_mode', 'admin_oidc_refresh_mode',
            'matrix_oidc_extra_scopes', 'admin_oidc_extra_scopes',
            'admin_group_claim', 'admin_group_claim_path',
            'log_collect_info', 'log_retention_info_days',
            'log_collect_debug', 'log_retention_debug_days',
            'log_retention_debug_max_count',
            'log_retention_info_max_count',
            'oauth_enabled', 'oauth_issuer_url',
            'oauth_pending_ttl_days', 'oauth_pending_cap', 'oauth_pending_host_cap',
            'oauth_access_token_ttl_seconds', 'oauth_idp_revalidation',
            'sso_extra_redirect_schemes', 'sso_redirect_allowed_origins',
            'matrix_session_ttl_seconds',
            'compliance_group_claim', 'compliance_group_claim_path'
        )
        OR key LIKE 'log\_min\_level\_%'
        OR key LIKE 'log\_retention\_days\_%'
    );
