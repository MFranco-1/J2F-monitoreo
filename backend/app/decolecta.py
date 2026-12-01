"""Consulta documentos y acredita el resultado al guardar el cliente."""
import json
import re
from urllib.error import HTTPError, URLError
from urllib.parse import urlencode
from urllib.request import Request, build_opener

from flask import abort, current_app
from itsdangerous import BadData, URLSafeTimedSerializer

from app.client_api_trace import trace_client_call
from app.database import invoke
from app.fact_api import NoRedirect

RUC_URL = "https://api.decolecta.com/v1/sunat/ruc"
DNI_URL = "https://api.decolecta.com/v1/reniec/dni"
RUC_WEIGHTS = (5, 4, 3, 2, 7, 6, 5, 4, 3, 2)
PROOF_LIFETIME = 15 * 60


def proof_serializer(kind):
    return URLSafeTimedSerializer(current_app.config["SECRET_KEY"], salt=f"j2f-decolecta-{kind.lower()}")


def validate_ruc(number):
    if not re.fullmatch(r"(10|15|16|17|20)[0-9]{9}", number):
        abort(400, "Ingresa un RUC válido de 11 dígitos.")
    total = sum(int(digit) * weight for digit, weight in zip(number, RUC_WEIGHTS))
    if (11 - total % 11) % 10 != int(number[-1]):
        abort(400, "El dígito verificador del RUC no es válido.")


def lookup_document(kind, number, actor, profile):
    if kind == "RUC":
        validate_ruc(number)
        url, number_field, name_field = RUC_URL, "numero_documento", "razon_social"
    else:
        if not re.fullmatch(r"[0-9]{8}", number):
            abort(400, "Ingresa un DNI válido de 8 dígitos.")
        url, number_field, name_field = DNI_URL, "document_number", "full_name"
    # La rutina existente comprueba la unicidad del número para cualquier tipo.
    if invoke("j2f_client_ruc_exists", actor, profile, number):
        abort(409, "Ya existe un cliente con ese número de documento.")

    token = current_app.config["DECOLECTA_API_TOKEN"]
    if not token:
        abort(503, f"La consulta de {kind} no está configurada.")
    request = Request(
        f"{url}?{urlencode({'numero': number})}",
        headers={"Authorization": f"Bearer {token}", "Accept": "application/json"},
    )
    with trace_client_call(actor, profile, "Decolecta", kind) as trace:
        try:
            with build_opener(NoRedirect).open(request, timeout=8) as response:
                trace['status'] = response.status
                data = json.load(response)
        except HTTPError as error:
            trace['status'] = error.code
            if error.code in (400, 404, 422):
                abort(422, f"Decolecta no encontró el {kind} o lo considera inválido.")
            if error.code in (401, 403):
                abort(503, f"Decolecta rechazó el acceso a la consulta de {kind}.")
            if error.code == 429:
                abort(503, "Se alcanzó el límite de consultas. Reintenta más tarde.")
            abort(503, f"Decolecta no está disponible para consultar este {kind}.")
        except (OSError, URLError, ValueError):
            abort(503, f"No se pudo consultar el {kind}. Reintenta más tarde.")

        def field(key, max_length):
            value = data.get(key)
            return value.strip()[:max_length] if isinstance(value, str) else ""

        if not isinstance(data, dict) or data.get(number_field) != number:
            abort(502, f"El proveedor devolvió un {kind} distinto o incompleto.")
        name = field(name_field, 180)
        if kind == "DNI" and not name:
            name = " ".join(filter(None, (
                field("first_name", 180), field("first_last_name", 180), field("second_last_name", 180)
            )))[:180]
        if not name:
            abort(502, "El proveedor devolvió un nombre incompleto.")
        status = field("estado", 80) if kind == "RUC" else ""
        condition = field("condicion", 80) if kind == "RUC" else ""
        address = (field("direccion", 255) or field("dirección", 255)) if kind == "RUC" else ""
        trace["success"] = True
        return {
            "business_name": name,
            "address": address,
            "status": status,
            "condition": condition,
            "proof": proof_serializer(kind).dumps([actor, profile, number, status, condition]),
        }


def client_verification(data, actor, profile):
    legacy_proof = data.pop("ruc_proof", None)
    proof = data.pop("document_proof", legacy_proof)
    if proof is None:
        return
    kind = data.get("document_type")
    if kind not in ("RUC", "DNI") or not isinstance(proof, str) or len(proof) > 2048:
        abort(400, "Vuelve a consultar el documento antes de guardar.")
    try:
        saved_actor, saved_profile, number, status, condition = proof_serializer(kind).loads(
            proof, max_age=PROOF_LIFETIME
        )
    except (BadData, ValueError, TypeError):
        abort(400, "Vuelve a consultar el documento antes de guardar.")
    if (
        (saved_actor, saved_profile) != (actor, profile)
        or data.get("document_number") != number
    ):
        abort(400, "La consulta no corresponde al documento que estás guardando.")
    data["verification"] = {
        "status": "verified_api",
        "source": "Decolecta",
        "document_number": number,
        "document_type": kind,
    }
    if kind == "RUC":
        data["verification"].update(sunat_status=status, sunat_condition=condition)
