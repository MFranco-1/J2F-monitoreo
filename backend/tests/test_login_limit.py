from concurrent.futures import ThreadPoolExecutor


LOGIN = "/api/auth/login"


def test_login_limit_shared_between_aliases_and_resets(client, admin, app):
    profiles = client.get("/api/profiles/", headers=admin).json["profiles"]
    operator = next(profile for profile in profiles if profile["role_code"] == "operator")
    user = dict(
        dni="79123271", email="operador.login@example.test", full_name="Usuario de pruebas",
        password="PruebaClave123", profile_ids=[operator["id"]],
    )
    response = client.post("/api/users/", headers=admin, json=user)
    assert response.status_code == 201
    user_id = response.json["user"]["id"]

    def attempt(identifier, password="ContraseñaIncorrecta"):
        return client.post(LOGIN, json={"identifier": identifier, "password": password})

    for identifier in (user["dni"], user["email"]) * 2:
        assert attempt(identifier).status_code == 401
    assert attempt(user["dni"], user["password"]).status_code == 200

    for identifier in (user["dni"], user["email"].upper(), user["dni"], user["email"], user["dni"]):
        assert attempt(identifier).status_code == 401
    blocked = attempt(user["email"], user["password"])
    assert blocked.status_code == 429
    assert 1 <= int(blocked.headers["Retry-After"]) <= 900
    app.config["TEST_SQL"](
        f"UPDATE login_attempts SET expires_at = now() - interval '1 second' WHERE bucket = 'user:{user_id}';"
    )
    assert attempt(user["email"], user["password"]).status_code == 200


def test_parallel_unknown_attempts_respect_the_limit(app):
    def attempt(index):
        with app.test_client() as client:
            return client.post(
                LOGIN,
                json={"identifier": f"unknown{index}@example.test", "password": "PruebaClave123"},
                environ_overrides={"REMOTE_ADDR": "192.0.2.12"},
            ).status_code

    with ThreadPoolExecutor(max_workers=8) as pool:
        statuses = list(pool.map(attempt, range(8)))
    assert statuses.count(401) == 5 and statuses.count(429) == 3
