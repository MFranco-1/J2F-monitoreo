BEGIN;
SET LOCAL search_path TO public;

ALTER TABLE clients ADD COLUMN IF NOT EXISTS origin text;
-- Una actualización de COOLBOX no cambia el origen de una ficha local.
UPDATE clients c SET origin = 'COOLBOX'
WHERE c.origin IS NULL AND EXISTS (
    SELECT 1 FROM coolbox_client_staging s
    JOIN coolbox_import_batches b ON b.id = s.batch_id
    WHERE b.status = 'completed' AND s.outcome = 'created'
      AND c.document_type = upper(btrim(s.fields->>'tipo_documento'))
      AND upper(btrim(c.document_number)) = upper(btrim(s.fields->>'numero_documento'))
      AND (c.created_at IS NULL OR c.created_at BETWEEN
          timezone('UTC', b.started_at) AND timezone('UTC', b.finished_at))
);
UPDATE clients SET origin = 'J2F' WHERE origin IS NULL;
ALTER TABLE clients ALTER COLUMN origin SET DEFAULT 'J2F';
ALTER TABLE clients ALTER COLUMN origin SET NOT NULL;
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT
      1
    FROM
      pg_constraint
    WHERE
      conrelid = 'clients'::regclass
      AND conname = 'clients_origin_check') THEN
    ALTER TABLE clients
      ADD CONSTRAINT clients_origin_check CHECK (origin IN ('J2F', 'COOLBOX'));
  END IF;
END
$$;

-- El índice debe usar la misma normalización que el login.
CREATE UNIQUE INDEX IF NOT EXISTS ix_users_normalized_email ON users (lower(btrim(email)));

CREATE OR REPLACE FUNCTION j2f_client_ruc_exists (p_user integer, p_profile integer, p_ruc text)
  RETURNS boolean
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
  RETURN EXISTS (
    SELECT
      1
    FROM
      clients
    WHERE
      document_number = p_ruc);
END
$$;

CREATE OR REPLACE FUNCTION j2f_coolbox_client_data (p_row coolbox_client_staging)
  RETURNS jsonb
  LANGUAGE plpgsql
  AS $$
DECLARE
  doc_type text := upper(btrim(p_row.fields ->> 'tipo_documento'));
  doc text := upper(btrim(p_row.fields ->> 'numero_documento'));
  name text := btrim(p_row.fields ->> 'nombre_completo');
  email text := nullif (btrim(p_row.fields ->> 'email'), '');
  address text := nullif (btrim(p_row.fields ->> 'direccion'), '');
  ruc_sum integer;
BEGIN
  IF doc_type IS NULL OR doc_type NOT IN ('DNI', 'RUC', 'CE', 'PASAPORTE') THEN
    RAISE EXCEPTION 'Tipo de documento no admitido';
  END IF;
  IF NOT EXISTS (
    SELECT
      1
    FROM
      document_types
    WHERE
      code = doc_type
      AND doc ~ pattern) THEN
    RAISE EXCEPTION 'Número de documento inválido para %', doc_type;
  END IF;
  IF doc_type = 'RUC' THEN
    IF
      LEFT (doc,
      2)
    NOT IN ('10', '15', '17', '20') THEN
      RAISE EXCEPTION 'Prefijo de RUC no admitido por COOLBOX';
    END IF;
    SELECT
      sum(weight * substr(doc, pos::integer, 1)::integer)
    INTO
      ruc_sum
    FROM
      unnest(ARRAY[5, 4, 3, 2, 7, 6, 5, 4, 3, 2])
  WITH ORDINALITY AS weights (weight, pos);
    IF (11 - ruc_sum % 11) % 10 <>
    RIGHT (doc,
    1)::integer THEN
      RAISE EXCEPTION 'Dígito verificador del RUC inválido';
    END IF;
  END IF;
  IF name IS NULL OR length(name)
    NOT BETWEEN 3 AND 180 OR name COLLATE pg_catalog."und-x-icu" !~ '[[:alpha:]].*[[:alpha:]]' THEN
    RAISE EXCEPTION 'Nombre o razón social inválido (entre 3 y 180 caracteres)';
  END IF;
  IF email IS NOT NULL AND (length(email) > 150 OR email !~ '^[^[:space:]@]+@[^[:space:]@]+[.][^[:space:]@]+$') THEN
    RAISE EXCEPTION 'Correo electrónico inválido';
  END IF;
  IF address IS NOT NULL AND (length(address)
    NOT BETWEEN 5 AND 255 OR address COLLATE pg_catalog."und-x-icu" ~ '[^[:alpha:]0-9 .,/#-]') THEN
    RAISE EXCEPTION 'Dirección inválida (entre 5 y 255 caracteres; letras, números, espacios y . , / # -)';
  END IF;
  IF nullif (btrim(p_row.fields ->> 'telefono'), '') IS NOT NULL AND p_row.phone_e164 IS NULL THEN
    RAISE EXCEPTION 'Teléfono peruano inválido';
  END IF;
  RETURN jsonb_build_object(
    'document_type', doc_type,
    'document_number', doc,
    'business_name', name,
    'phone', p_row.phone_e164,
    'email', email,
    'address', address
  );
END
$$;

CREATE OR REPLACE PROCEDURE j2f_coolbox_apply (p_user integer, p_profile integer, p_batch integer)
LANGUAGE plpgsql
AS $$
DECLARE
  input_row coolbox_client_staging;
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
  -- La temporal prepara el lote; staging conserva el resultado para auditoría.
  CREATE TEMP TABLE IF NOT EXISTS j2f_coolbox_work (
    page integer NOT NULL,
    position integer NOT NULL,
    data jsonb,
    outcome text NOT NULL,
    reason text,
    PRIMARY KEY (page, position)
  ) ON COMMIT DROP;
  DELETE FROM pg_temp.j2f_coolbox_work;
  FOR input_row IN
  SELECT
    batch_id,
    page,
    position,
    fields,
    phone_e164,
    outcome,
    reason
  FROM
    coolbox_client_staging
  WHERE
    batch_id = p_batch
  ORDER BY
    page,
    position LOOP
      BEGIN
        INSERT INTO pg_temp.j2f_coolbox_work (page, position, data, outcome, reason)
          VALUES (input_row.page, input_row.position, CASE WHEN input_row.reason IS NULL THEN
              j2f_coolbox_client_data (input_row)
            END, CASE WHEN input_row.reason IS NULL THEN
              'pending'
            ELSE
              'rejected'
            END, input_row.reason);
      EXCEPTION
        WHEN raise_exception THEN
          INSERT INTO pg_temp.j2f_coolbox_work (page, position, outcome, reason)
            VALUES (input_row.page, input_row.position, 'rejected', SQLERRM);
      END;
  END LOOP;
  -- Protege la comparación y la escritura frente a otras importaciones y altas.
  LOCK TABLE clients IN SHARE ROW EXCLUSIVE MODE;
  UPDATE
    pg_temp.j2f_coolbox_work w
  SET
    outcome = 'conflict',
    reason = CASE WHEN matches.total > 1 THEN
      'Más de una ficha local coincide con el número de documento'
    ELSE
      'El número ya existe con otro tipo de documento'
    END
  FROM (
    SELECT
      w.page,
      w.position,
      count(1) AS total,
      bool_or(c.document_type <> w.data ->> 'document_type') AS other_type
    FROM
      pg_temp.j2f_coolbox_work w
      JOIN clients c ON upper(btrim(c.document_number)) = w.data ->> 'document_number'
    WHERE
      w.outcome = 'pending'
    GROUP BY
      w.page,
      w.position) matches
WHERE (w.page, w.position) = (matches.page, matches.position)
  AND (matches.total > 1
    OR matches.other_type);
  -- Una sola fila de origen puede modificar cada documento en MERGE.
  WITH ranked AS (
    SELECT
      page,
      position,
      data,
      first_value(data) OVER (PARTITION BY data ->> 'document_number' ORDER BY page,
        position) AS first_data,
      row_number() OVER (PARTITION BY data ->> 'document_number' ORDER BY page,
        position) AS ordinal
    FROM
      pg_temp.j2f_coolbox_work
    WHERE
      outcome = 'pending'
  )
  UPDATE
    pg_temp.j2f_coolbox_work w
  SET
    outcome = CASE WHEN ranked.data = ranked.first_data THEN
      'unchanged'
    ELSE
      'conflict'
    END,
    reason = CASE WHEN ranked.data <> ranked.first_data THEN
      'El lote contiene datos distintos para el mismo número'
    END
  FROM
    ranked
  WHERE (w.page, w.position) = (ranked.page, ranked.position)
  AND ranked.ordinal > 1;
  UPDATE
    pg_temp.j2f_coolbox_work w
  SET
    outcome = CASE WHEN to_jsonb (c) @> jsonb_strip_nulls (w.data - 'document_type' - 'document_number') THEN
      'unchanged'
    ELSE
      'updated'
    END
  FROM
    clients c
  WHERE
    w.outcome = 'pending'
    AND upper(btrim(c.document_number)) = w.data ->> 'document_number'
    AND c.document_type = w.data ->> 'document_type';
    UPDATE
      pg_temp.j2f_coolbox_work
    SET
      outcome = 'created'
    WHERE
      outcome = 'pending';
      MERGE INTO clients AS c
        USING (
          SELECT
            data ->> 'document_type' AS document_type, data ->> 'document_number' AS document_number, data ->> 'business_name' AS business_name, data ->> 'phone' AS phone, data ->> 'email' AS email, data ->> 'address' AS address FROM
            pg_temp.j2f_coolbox_work WHERE
            outcome IN ('created', 'updated')) AS incoming ON upper(btrim(c.document_number)) = incoming.document_number AND c.document_type = incoming.document_type
          WHEN MATCHED THEN
            UPDATE SET business_name = incoming.business_name, phone = coalesce(incoming.phone, c.phone), email = coalesce(incoming.email, c.email), address = coalesce(incoming.address, c.address)
          WHEN NOT MATCHED THEN
            INSERT (document_type, document_number, business_name, phone, email, address, state_id, origin) VALUES (incoming.document_type, incoming.document_number, incoming.business_name, incoming.phone, incoming.email, incoming.address, j2f_state ('default_state_code'), 'COOLBOX');
          UPDATE
            coolbox_client_staging staged
          SET
            outcome = w.outcome,
            reason = w.reason
          FROM
            pg_temp.j2f_coolbox_work w
          WHERE
            staged.batch_id = p_batch
            AND (staged.page,
              staged.position) = (w.page,
              w.position);
          END
$$;

CREATE OR REPLACE FUNCTION j2f_coolbox_page (p_user integer, p_profile integer, p_batch integer, p_page integer, p_data jsonb)
  RETURNS jsonb
  LANGUAGE plpgsql
  AS $$
DECLARE
  batch coolbox_import_batches;
BEGIN
  PERFORM
    j2f_require (p_user, p_profile, (
        SELECT
          write_permission
        FROM app_resources
        WHERE
          code = 'clients'));
  SELECT
    status,
    next_page
  INTO
    STRICT batch.status,
    batch.next_page
  FROM
    coolbox_import_batches
  WHERE
    id = p_batch
    AND requested_by = p_user
  FOR UPDATE;
  IF batch.status <> 'receiving' OR batch.next_page <> p_page THEN
    RAISE EXCEPTION 'Esta página ya fue procesada';
  END IF;
  IF p_data ? 'error' THEN
    UPDATE
      coolbox_import_batches
    SET
      status = 'failed',
      finished_at = now(),
      error = p_data ->> 'error'
    WHERE
      id = p_batch;
    RETURN jsonb_build_object(
      'batch_id', p_batch,
      'error', p_data ->> 'error'
    );
  END IF;
  INSERT INTO coolbox_client_staging (batch_id, page, position, fields, phone_e164, reason)
  SELECT
    p_batch,
    p_page,
    pos,
    item -> 'fields',
    item ->> 'phone',
    item ->> 'error'
  FROM
    jsonb_array_elements(p_data -> 'rows')
  WITH ORDINALITY AS rows (item, pos);
  IF NOT (p_data ->> 'last')::boolean THEN
    UPDATE
      coolbox_import_batches
    SET
      next_page = p_page + 1
    WHERE
      id = p_batch;
    RETURN jsonb_build_object(
      'batch_id', p_batch,
      'next_page', p_page + 1
    );
  END IF;
  CALL j2f_coolbox_apply (p_user, p_profile, p_batch);
  UPDATE
    coolbox_import_batches
  SET
    status = 'completed',
    finished_at = now()
  WHERE
    id = p_batch;
  RETURN (
    SELECT
      jsonb_build_object(
        'batch_id', p_batch,
        'total', count(1),
        'created', count(1) FILTER (WHERE outcome = 'created'),
        'updated', count(1) FILTER (WHERE outcome = 'updated'),
        'unchanged', count(1) FILTER (WHERE outcome = 'unchanged'),
        'rejected', count(1) FILTER (WHERE outcome IN ('conflict', 'rejected')),
        'rejections', coalesce(
          jsonb_agg(
            jsonb_build_object(
              'page', page,
              'position', position,
              'document_type', fields ->> 'tipo_documento',
              'document_number', fields ->> 'numero_documento',
              'reason', reason
            )
            ORDER BY page,
            position
          ) FILTER (WHERE reason IS NOT NULL),
          '[]'::jsonb
        )
      )
    FROM
      coolbox_client_staging
    WHERE
      batch_id = p_batch);
END
$$;
DROP FUNCTION IF EXISTS j2f_coolbox_merge(coolbox_client_staging, integer, integer);
COMMIT;
