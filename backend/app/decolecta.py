"""Consulta RUC y acredita el resultado al guardar desde el formulario."""
import json
import re
from urllib.error import HTTPError, URLError
from urllib.parse import urlencode
from urllib.request import Request, build_opener

from flask import abort, current_app
from itsdangerous import BadData, URLSafeTimedSerializer

from app.database import invoke
from app.fact_api import NoRedirect

RUC_URL = "https://api.decolecta.com/v1/sunat/ruc"
RUC_WEIGHTS = (5, 4, 3, 2, 7, 6, 5, 4, 3, 2)
PROOF_LIFETIME = 15 * 60


def proof_serializer():
    return URLSafeTimedSerializer(current_app.config["SECRET_KEY"], salt="j2f-decolecta-ruc")


def lookup_ruc(number, actor, profile):
    if not re.fullmatch(r"(10|15|16|17|20)[0-9]{9}", number):
        abort(400, "Ingresa un RUC válido de 11 dígitos.")
    total = sum(int(digit) * weight for digit, weight in zip(number, RUC_WEIGHTS))
    if (11 - total % 11) % 10 != int(number[-1]):
        abort(400, "El dígito verificador del RUC no es válido.")
    if invoke("j2f_client_ruc_exists", actor, profile, number):
        abort(409, "Ya existe un cliente con ese número de documento.")

    token = current_app.config["DECOLECTA_API_TOKEN"]
    if not token:
        abort(503, "La consulta de RUC no está configurada.")
    request = Request(
        f"{RUC_URL}?{urlencode({'numero': number})}",
        headers={"Authorization": f"Bearer {token}", "Accept": "application/json"},
    )
    try:
        with build_opener(NoRedirect).open(request, timeout=8) as response:
            data = json.load(response)
    except HTTPError as error:
        if error.code in (400, 404, 422):
            abort(422, "Decolecta no encontró el RUC o lo considera inválido.")
        if error.code == 429:
            abort(503, "Se alcanzó el límite de consultas de RUC. Reintenta más tarde.")
        abort(503, "Decolecta no está disponible para consultar este RUC.")
    except (OSError, URLError, ValueError):
        abort(503, "No se pudo consultar el RUC. Reintenta más tarde.")

    def field(key, max_length):
        value = data.get(key)
        return value.strip()[:max_length] if isinstance(value, str) else ""

    if not isinstance(data, dict) or data.get("numero_documento") != number:
        abort(502, "El proveedor devolvió un RUC distinto o incompleto.")
    name = field("razon_social", 180)
    if not name:
        abort(502, "El proveedor devolvió una razón social incompleta.")
    status = field("estado", 80)
    condition = field("condicion", 80)
    return {
        "business_name": name,
        "address": field("direccion", 255) or field("dirección", 255),
        "status": status,
        "condition": condition,
        "proof": proof_serializer().dumps([actor, profile, number, status, condition]),
    }


def client_verification(data, actor, profile):
    proof = data.pop("ruc_proof", None)
    if proof is None:
        return
    if not isinstance(proof, str) or len(proof) > 2048:
        abort(400, "Vuelve a consultar el RUC antes de guardar.")
    try:
        saved_actor, saved_profile, number, status, condition = proof_serializer().loads(
            proof, max_age=PROOF_LIFETIME
        )
    except (BadData, ValueError, TypeError):
        abort(400, "Vuelve a consultar el RUC antes de guardar.")
    if (
        (saved_actor, saved_profile) != (actor, profile)
        or data.get("document_type") != "RUC"
        or data.get("document_number") != number
    ):
        abort(400, "La consulta no corresponde al RUC que estás guardando.")
    data["verification"] = {
        "status": "verified_api",
        "source": "Decolecta",
        "document_number": number,
        "sunat_status": status,
        "sunat_condition": condition,
    }
