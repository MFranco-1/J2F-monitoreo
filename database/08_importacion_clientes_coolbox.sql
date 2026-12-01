BEGIN;

-- El maestro y el formulario comparten el catálogo de formatos.
UPDATE document_types SET pattern = '^[A-Za-z0-9]{9,12}$'
WHERE code = 'CE' AND pattern IS DISTINCT FROM '^[A-Za-z0-9]{9,12}$';

-- También localizar documentos alfanuméricos heredados que se guardaron en minúsculas.
CREATE INDEX IF NOT EXISTS ix_clients_import_document ON clients (upper(btrim(document_number)));

CREATE TABLE IF NOT EXISTS coolbox_import_batches (
    id serial PRIMARY KEY,
    requested_by integer REFERENCES users(id) ON DELETE SET NULL,
    started_at timestamptz NOT NULL DEFAULT now(),
    finished_at timestamptz,
    status text NOT NULL DEFAULT 'receiving' CHECK (status IN ('receiving', 'completed', 'failed')),
    next_page integer NOT NULL DEFAULT 1,
    error text
);

CREATE TABLE IF NOT EXISTS coolbox_client_staging (
    batch_id integer NOT NULL REFERENCES coolbox_import_batches(id),
    page integer NOT NULL,
    position integer NOT NULL,
    fields jsonb NOT NULL,
    phone_e164 text,
    outcome text NOT NULL DEFAULT 'pending'
        CHECK (outcome IN ('pending', 'created', 'updated', 'unchanged', 'conflict', 'rejected')),
    reason text,
    PRIMARY KEY (batch_id, page, position)
);

CREATE OR REPLACE FUNCTION j2f_coolbox_batch (p_user integer, p_profile integer, p_batch integer)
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
  IF p_batch IS NULL THEN
    INSERT INTO coolbox_import_batches (requested_by)
      VALUES (p_user)
    RETURNING
      id, next_page
    INTO
      batch.id, batch.next_page;
  ELSE
    SELECT
      id,
      next_page,
      status
    INTO
      STRICT batch.id,
      batch.next_page,
      batch.status
    FROM
      coolbox_import_batches
    WHERE
      id = p_batch
      AND requested_by = p_user;
    IF batch.status <> 'receiving' THEN
      RAISE EXCEPTION 'El lote ya finalizó';
    END IF;
  END IF;
  RETURN jsonb_build_object(
    'batch_id', batch.id,
    'next_page', batch.next_page
  );
END
$$;

COMMIT;
