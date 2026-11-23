CREATE TABLE diag_matrix_sessions_log (
  id bigserial PRIMARY KEY, ts timestamptz NOT NULL DEFAULT clock_timestamp(), op text,
  hash12 text, new_hash12 text, user_id text, device_id text, created_at timestamptz, expires_at timestamptz,
  revoked_at timestamptz, valid_at_op boolean, app text, pid int, query text);
GRANT ALL ON diag_matrix_sessions_log TO PUBLIC;
GRANT ALL ON SEQUENCE diag_matrix_sessions_log_id_seq TO PUBLIC;
CREATE FUNCTION diag_ms_row() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER AS $f$
BEGIN
  IF TG_OP = 'DELETE' THEN
    INSERT INTO diag_matrix_sessions_log(op,hash12,user_id,device_id,created_at,expires_at,revoked_at,valid_at_op,app,pid,query)
    VALUES ('DELETE', left(OLD.access_token_hash,12), OLD.user_id, OLD.device_id, OLD.created_at, OLD.expires_at, OLD.revoked_at,
            (OLD.revoked_at IS NULL AND OLD.expires_at > now()), current_setting('application_name'), pg_backend_pid(), left(current_query(),400));
    RETURN OLD;
  ELSE
    IF OLD.access_token_hash IS DISTINCT FROM NEW.access_token_hash OR NEW.revoked_at IS DISTINCT FROM OLD.revoked_at OR NEW.expires_at IS DISTINCT FROM OLD.expires_at THEN
      INSERT INTO diag_matrix_sessions_log(op,hash12,new_hash12,user_id,device_id,created_at,expires_at,revoked_at,valid_at_op,app,pid,query)
      VALUES ('UPDATE', left(OLD.access_token_hash,12), left(NEW.access_token_hash,12), OLD.user_id, OLD.device_id, NEW.created_at, NEW.expires_at, NEW.revoked_at,
              (NEW.revoked_at IS NULL AND NEW.expires_at > now()), current_setting('application_name'), pg_backend_pid(), left(current_query(),400));
    END IF;
    RETURN NEW;
  END IF;
END $f$;
CREATE FUNCTION diag_ms_trunc() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER AS $f$
BEGIN
  INSERT INTO diag_matrix_sessions_log(op,app,pid,query) VALUES ('TRUNCATE', current_setting('application_name'), pg_backend_pid(), left(current_query(),400));
  RETURN NULL;
END $f$;
CREATE TRIGGER diag_ms_row AFTER DELETE OR UPDATE ON matrix_sessions FOR EACH ROW EXECUTE FUNCTION diag_ms_row();
CREATE TRIGGER diag_ms_trunc BEFORE TRUNCATE ON matrix_sessions FOR EACH STATEMENT EXECUTE FUNCTION diag_ms_trunc();
