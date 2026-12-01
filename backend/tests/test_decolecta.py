import io
import json
from urllib.error import HTTPError

import pytest

from app import decolecta


LOOKUP = "/api/master-data/clients/ruc"
CLIENTS = "/api/master-data/clients/"
RUC = "20601030013"
DNI = "00003126"
DNI_LOOKUP = "/api/master-data/clients/dni"


@pytest.fixture
def provider(app, monkeypatch):
    calls = []
    reply = {
        "numero_documento": RUC,
        "razon_social": "Empresa de prueba S.A.C.",
        "direccion": "Av. Central 100",
        "estado": "ACTIVO",
        "condicion": "HABIDO",
    }
    monkeypatch.setitem(app.config, "DECOLECTA_API_TOKEN", "token-ficticio")

    class Opener:
        def open(self, request, timeout):
            assert request.full_url in (
                f"https://api.decolecta.com/v1/sunat/ruc?numero={RUC}",
                f"https://api.decolecta.com/v1/reniec/dni?numero={DNI}",
            )
            assert request.get_header("Authorization") == "Bearer token-ficticio"
            calls.append(request.full_url)
            if reply.get("error"):
                raise HTTPError(request.full_url, reply["error"], "Fallo de prueba", {}, None)
            response = io.BytesIO(json.dumps(reply).encode())
            response.status = 200
            return response

    monkeypatch.setattr(decolecta, "build_opener", lambda *args: Opener())
    return calls, reply


def test_lookup_save_audit_and_duplicate(client, admin, provider):
    calls, _ = provider
    assert client.get(LOOKUP, query_string={"number": RUC}).status_code == 401
    assert client.get(LOOKUP, headers=admin, query_string={"number": "20601030014"}).status_code == 400
    assert calls == []
    result = client.get(LOOKUP, headers=admin, query_string={"number": RUC})
    assert result.status_code == 200
    assert result.json["condition"] == "HABIDO"
    customer = {
        "document_type": "RUC", "document_number": RUC,
        "business_name": result.json["business_name"], "address": result.json["address"],
        "ruc_proof": result.json["proof"], "origin": "COOLBOX",
    }
    response = client.post(CLIENTS, headers=admin, json=customer)
    assert response.status_code == 201, response.json
    assert response.json["record"]["origin"] == "J2F"
    verification = response.json["record"]["verification"]
    assert (verification["status"], verification["source"]) == ("verified_api", "Decolecta")
    assert verification["audit"][0]["document_number"] == RUC
    assert client.get(LOOKUP, headers=admin, query_string={"number": RUC}).status_code == 409
    assert len(calls) == 1
    trace = client.get("/api/master-data/clients/api-history", headers=admin).json["calls"][0]
    assert (trace["provider"], trace["operation"], trace["outcome"], trace["http_status"]) == (
        "Decolecta", "RUC", "success", 200
    )
    assert trace["duration_ms"] >= 0 and trace["started_at"]
    assert client.post(CLIENTS, headers=admin, json=dict(customer, document_number="20100055237")).status_code == 400
    record_id = response.json["record"]["id"]
    updated = client.put(f"{CLIENTS}{record_id}", headers=admin, json={"document_number": "20100055237"})
    assert updated.status_code == 200, updated.json
    assert updated.json["record"]["verification"]["status"] == "pending"


@pytest.mark.parametrize(("status", "expected"), [(422, 422), (429, 503), (500, 503)])
def test_provider_error_and_manual_fallback(client, admin, provider, status, expected):
    _, reply = provider
    reply["error"] = status
    assert client.get(LOOKUP, headers=admin, query_string={"number": RUC}).status_code == expected
    # Un formulario manipulado no puede declarar su propia verificación.
    response = client.post(CLIENTS, headers=admin, json={
        "document_type": "RUC", "document_number": RUC,
        "business_name": "Empresa ingresada manualmente",
        "verification": {"status": "verified_api", "source": "Decolecta"},
        "verification_json": '{"status":"verified_api"}',
    })
    assert response.status_code == 201, response.json
    assert response.json["record"]["verification"]["status"] == "pending"
    assert client.delete(f"{CLIENTS}{response.json['record']['id']}", headers=admin).status_code == 200


def test_user_email_uniqueness_ignores_case(client, admin):
    profiles = client.get("/api/profiles/", headers=admin).json["profiles"]
    profile = next(row for row in profiles if row["role_code"] == "operator")
    user = {
        "dni": "76661231", "email": "RegistroPrueba@example.test", "full_name": "Usuario nuevo",
        "profile_ids": [profile["id"]], "password": "PruebaClave123",
    }
    assert client.post("/api/users/", headers=admin, json=user).status_code == 201
    duplicate = dict(user, dni="76661232", email="registroprueba@EXAMPLE.TEST")
    response = client.post("/api/users/", headers=admin, json=duplicate)
    assert response.status_code == 409 and "correo" in response.json["error"]


def test_dni_lookup_save_and_refuse_reused_proof(client, admin, provider):
    calls, reply = provider
    reply.clear()
    reply.update(document_number=DNI, first_name="Rosa", first_last_name="Pérez",
                 second_last_name="López", direccion="No corresponde a DNI")
    assert client.get(DNI_LOOKUP, headers=admin, query_string={"number": "123"}).status_code == 400
    assert calls == []
    lookup = client.get(DNI_LOOKUP, headers=admin, query_string={"number": DNI})
    assert lookup.status_code == 200, lookup.json
    assert (lookup.json["business_name"], lookup.json["address"]) == ("Rosa Pérez López", "")
    customer = {
        "document_type": "DNI", "document_number": DNI,
        "business_name": lookup.json["business_name"], "document_proof": lookup.json["proof"],
    }
    assert client.post(CLIENTS, headers=admin, json=dict(customer, document_type="RUC")).status_code == 400
    saved = client.post(CLIENTS, headers=admin, json=customer)
    assert saved.status_code == 201, saved.json
    verification = saved.json["record"]["verification"]
    assert verification["status"] == "verified_api" and verification["document_type"] == "DNI"
    assert client.get(DNI_LOOKUP, headers=admin, query_string={"number": DNI}).status_code == 409
    assert len(calls) == 1
    assert client.delete(f"{CLIENTS}{saved.json['record']['id']}", headers=admin).status_code == 200


def test_dni_provider_permission_or_id_mismatch(client, admin, provider):
    _, reply = provider
    reply["error"] = 403
    assert client.get(DNI_LOOKUP, headers=admin, query_string={"number": DNI}).status_code == 503
    reply.clear()
    reply.update(document_number="00003127", full_name="Nombre de prueba")
    assert client.get(DNI_LOOKUP, headers=admin, query_string={"number": DNI}).status_code == 502
    entries = client.get("/api/master-data/clients/api-history", headers=admin).json["calls"][:2]
    assert [(entry["outcome"], entry["http_status"]) for entry in entries] == [
        ("failed", 200), ("failed", 403)
    ]
    assert all(DNI not in json.dumps(entry) and "Nombre de prueba" not in json.dumps(entry)
               for entry in entries)
