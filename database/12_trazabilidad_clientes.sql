BEGIN;
SET LOCAL search_path TO public;

CREATE TABLE IF NOT EXISTS client_api_calls (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    actor_id integer REFERENCES users(id) ON DELETE SET NULL,
    provider text NOT NULL CHECK (provider IN ('COOLBOX', 'Decolecta')),
    operation text NOT NULL CHECK (operation IN ('import_page', 'RUC', 'DNI')),
    batch_id integer REFERENCES coolbox_import_batches(id),
    page integer,
    attempt integer NOT NULL CHECK (attempt > 0),
    started_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    duration_ms bigint CHECK (duration_ms >= 0),
    http_status integer CHECK (http_status BETWEEN 100 AND 599),
    outcome text NOT NULL DEFAULT 'running' CHECK (outcome IN ('running', 'success', 'failed'))
);

CREATE OR REPLACE FUNCTION j2f_client_api_start (p_user integer, p_profile integer, p_provider text, p_operation text, p_batch integer, p_page integer, p_attempt integer)
  RETURNS bigint
  LANGUAGE plpgsql
  AS $$
DECLARE
  call_id bigint;
BEGIN
  PERFORM
    j2f_require (p_user, p_profile, (
        SELECT
          write_permission
        FROM app_resources
        WHERE
          code = 'clients'));
  INSERT INTO client_api_calls (actor_id, provider, operation, batch_id, page, attempt)
    VALUES (p_user, p_provider, p_operation, p_batch, p_page, p_attempt)
  RETURNING
    id
  INTO
    call_id;
  RETURN call_id;
END
$$;

CREATE OR REPLACE FUNCTION j2f_client_api_finish (p_id bigint, p_user integer, p_duration bigint, p_status integer, p_success boolean)
  RETURNS boolean
  LANGUAGE plpgsql
  AS $$
BEGIN
  UPDATE
    client_api_calls
  SET
    duration_ms = p_duration,
    http_status = p_status,
    outcome = CASE WHEN p_success THEN
      'success'
    ELSE
      'failed'
    END
  WHERE
    id = p_id
    AND actor_id = p_user
    AND outcome = 'running';
  RETURN FOUND;
END
$$;

CREATE OR REPLACE FUNCTION j2f_client_api_history (p_user integer, p_profile integer)
  RETURNS jsonb
  LANGUAGE plpgsql
  STABLE
  AS $$
BEGIN
  PERFORM
    j2f_require (p_user, p_profile, (
        SELECT
          write_permission
        FROM app_resources
        WHERE
          code = 'clients'));
  RETURN jsonb_build_object(
    'calls', coalesce((
      SELECT
        jsonb_agg(to_jsonb (entry)
      ORDER BY id DESC)
      FROM (
        SELECT
          id, provider, operation, batch_id, page, attempt, started_at, duration_ms, http_status, outcome
        FROM client_api_calls
        ORDER BY
          id DESC
        LIMIT 30) entry), '[]'::jsonb)
  );
END
$$;

CREATE OR REPLACE FUNCTION j2f_coolbox_validate_row (p_row coolbox_client_staging)
  RETURNS jsonb
  LANGUAGE plpgsql
  AS $$
BEGIN
  IF p_row.reason IS NOT NULL THEN
    RETURN jsonb_build_object(
      'error', p_row.reason
    );
  END IF;
  RETURN j2f_coolbox_client_data (p_row);
EXCEPTION
  WHEN raise_exception THEN
    RETURN jsonb_build_object(
      'error', SQLERRM
    );
END
$$;

CREATE OR REPLACE PROCEDURE j2f_coolbox_apply (p_user integer, p_profile integer, p_batch integer)
LANGUAGE plpgsql
AS $$
BEGIN
  PERFORM
    j2f_require (p_user, p_profile, (
        SELECT
          write_permission
        FROM app_resources
        WHERE
          code = 'clients'));
  PERFORM
    1
  FROM
    coolbox_import_batches
  WHERE
    id = p_batch
    AND requested_by = p_user
    AND status = 'receiving'
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE NO_DATA_FOUND
    USING MESSAGE = 'Lote no disponible';
  END IF;
  -- La misma transacción clasifica el lote y aplica los cambios al maestro.
  LOCK TABLE clients IN SHARE ROW EXCLUSIVE MODE;
  WITH checked AS MATERIALIZED (
    SELECT
      s.page,
      s.position,
      j2f_coolbox_validate_row (
        s
      ) AS data
    FROM
      coolbox_client_staging s
    WHERE
      s.batch_id = p_batch
  ),
  matched AS (
    SELECT
      w.page,
      w.position,
      w.data,
      CASE WHEN local.total > 1 THEN
        'Más de una ficha local coincide con el número de documento'
      WHEN local.other_type THEN
        'El número ya existe con otro tipo de documento'
      END AS conflict,
      local.total,
      local.same_data
    FROM
      checked w
    CROSS JOIN LATERAL (
      SELECT
        count(1) AS total,
        bool_or(c.document_type <> w.data ->> 'document_type') AS other_type,
        bool_or(to_jsonb (c) @> jsonb_strip_nulls (w.data - 'document_type' - 'document_number')) AS same_data
      FROM
        clients c
      WHERE
        upper(btrim(c.document_number)) = w.data ->> 'document_number') local
  ),
  ranked AS (
    SELECT
      page,
      position,
      data,
      total,
      same_data,
      first_value(data) OVER by_document AS first_data,
        row_number() OVER by_document AS ordinal
        FROM
          matched
        WHERE
          NOT data ? 'error'
          AND CONFLICT IS NULL
  WINDOW by_document AS (PARTITION BY data ->> 'document_number' ORDER BY page,
    position)
  ),
  outcomes AS (
    SELECT
      page,
      position,
      CASE WHEN data ? 'error' THEN
        'rejected'
      ELSE
        'conflict'
      END AS outcome,
      coalesce(data ->> 'error', CONFLICT) AS reason
    FROM
      matched
    WHERE
      data ? 'error'
      OR CONFLICT IS NOT NULL
    UNION ALL
    SELECT
      page,
      position,
      CASE WHEN ordinal > 1 THEN
        CASE WHEN data = first_data THEN
          'unchanged'
        ELSE
          'conflict'
      END
      WHEN total = 0 THEN
        'created'
      WHEN same_data THEN
        'unchanged'
      ELSE
        'updated'
      END,
      CASE WHEN ordinal > 1
        AND data <> first_data THEN
        'El lote contiene datos distintos para el mismo número'
      END
    FROM
      ranked
  )
  UPDATE
    coolbox_client_staging s
  SET
    outcome = o.outcome,
    reason = o.reason
  FROM
    outcomes o
  WHERE
    s.batch_id = p_batch
    AND (s.page,
      s.position) = (o.page,
      o.position);
  MERGE INTO clients AS c
    USING (
      SELECT
        upper(btrim(fields ->> 'tipo_documento')) AS document_type, upper(btrim(fields ->> 'numero_documento')) AS document_number, btrim(fields ->> 'nombre_completo') AS business_name, phone_e164 AS phone, nullif (btrim(fields ->> 'email'), '') AS email, nullif (btrim(fields ->> 'direccion'), '') AS address FROM
        coolbox_client_staging WHERE
        batch_id = p_batch AND outcome IN ('created', 'updated')) AS incoming ON upper(btrim(c.document_number)) = incoming.document_number AND c.document_type = incoming.document_type
  WHEN MATCHED THEN
    UPDATE SET business_name = incoming.business_name, phone = coalesce(incoming.phone, c.phone), email = coalesce(incoming.email, c.email), address = coalesce(incoming.address, c.address)
  WHEN NOT MATCHED THEN
    INSERT (document_type, document_number, business_name, phone, email, address, state_id, origin) VALUES (incoming.document_type, incoming.document_number, incoming.business_name, incoming.phone, incoming.email, incoming.address, j2f_state ('default_state_code'), 'COOLBOX');
END
$$;
COMMIT;
