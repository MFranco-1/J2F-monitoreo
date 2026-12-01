BEGIN;
SET LOCAL search_path TO public;

CREATE TABLE IF NOT EXISTS login_attempts (
    bucket text PRIMARY KEY,
    expires_at timestamptz NOT NULL,
    attempts integer NOT NULL CHECK (attempts > 0),
    last_attempt uuid NOT NULL
);
CREATE INDEX IF NOT EXISTS ix_login_attempts_expiry ON login_attempts (expires_at);

CREATE OR REPLACE FUNCTION j2f_reserve_login (p_bucket text, p_limit integer, p_window_seconds integer)
  RETURNS jsonb
  LANGUAGE plpgsql
  AS $$
DECLARE
  attempt_time timestamptz := clock_timestamp();
  ticket uuid := gen_random_uuid ();
  reserved uuid;
  deadline timestamptz;
BEGIN
  -- El índice único serializa las reservas de la misma cuenta entre workers.
  INSERT INTO login_attempts AS current_attempt (bucket, expires_at, attempts, last_attempt)
    VALUES (p_bucket, attempt_time + make_interval(secs => p_window_seconds), 1, ticket)
  ON CONFLICT (bucket)
    DO UPDATE SET
      expires_at = CASE WHEN current_attempt.expires_at <= attempt_time THEN
        excluded.expires_at
      ELSE
        current_attempt.expires_at
      END,
      attempts = CASE WHEN current_attempt.expires_at <= attempt_time THEN
        1
      ELSE
        current_attempt.attempts + 1
      END,
      last_attempt = ticket
    WHERE
      current_attempt.expires_at <= attempt_time
      OR current_attempt.attempts < p_limit
    RETURNING
      last_attempt
    INTO
      reserved;
  IF reserved IS NULL THEN
    SELECT
      expires_at
    INTO
      STRICT deadline
    FROM
      login_attempts
    WHERE
      bucket = p_bucket;
    RETURN jsonb_build_object(
      'retry_after', greatest (1, ceil(extract(epoch FROM deadline - clock_timestamp()))::integer)
    );
  END IF;
  DELETE FROM login_attempts
  WHERE bucket IN (
      SELECT
        bucket
      FROM
        login_attempts
      WHERE
        expires_at < attempt_time - interval '1 day'
      ORDER BY
        expires_at
      LIMIT 32
      FOR UPDATE
        SKIP LOCKED);
  RETURN jsonb_build_object(
    'ticket', reserved
  );
END
$$;

CREATE OR REPLACE FUNCTION j2f_clear_login (p_bucket text, p_ticket text)
  RETURNS boolean
  LANGUAGE plpgsql
  AS $$
BEGIN
  -- Un login correcto solo limpia su intento si no llegó otro después.
  DELETE FROM login_attempts
  WHERE bucket = p_bucket
    AND last_attempt = p_ticket::uuid;
  RETURN FOUND;
END
$$;
COMMIT;
