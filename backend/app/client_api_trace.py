"""Bitácora de llamadas externas de Clientes, sin datos del documento."""
from contextlib import contextmanager
from time import monotonic

from flask import current_app
from psycopg2 import Error

from app.database import invoke


@contextmanager
def trace_client_call(actor, profile, provider, operation, *, batch=None, page=None, attempt=1):
    call_id = invoke("j2f_client_api_start", actor, profile, provider, operation, batch, page, attempt)
    started = monotonic()
    result = {"status": None, "success": False}
    try:
        yield result
    finally:
        duration = round((monotonic() - started) * 1000)
        try:
            invoke("j2f_client_api_finish", call_id, actor, duration, result["status"], result["success"])
        except Error:
            # La fila inicial permite detectar intentos que quedaron sin confirmación.
            current_app.logger.error("No se pudo cerrar la llamada externa %s", call_id)
