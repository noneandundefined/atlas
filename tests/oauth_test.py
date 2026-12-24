"""Public-client authorization with a synthetic issuer. No outbound traffic."""
from base64 import urlsafe_b64encode
from hashlib import sha256
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from urllib.parse import parse_qs, urlsplit

sys.path.insert(0, "scripts")
from oauth import connect

issuer = "https://login.example.test"
resource = "https://tools.example.test/mcp"
profile = dict(type="mcp", issuer=issuer, resource=resource, connection="remote",
               client_id="atlas", scope="tools.read", redirect_uri="http://127.0.0.1:51312/callback")
revocations = []
challenge = None


def authorize(url):
    global challenge
    q = parse_qs(urlsplit(url).query)
    challenge = q["code_challenge"][0]
    assert q["code_challenge_method"] == ["S256"] and q["resource"] == [resource]
    return profile["redirect_uri"]+"?code=approved&state="+q["state"][0]


def service(url, fields=None):
    if url == "https://tools.example.test/.well-known/oauth-protected-resource/mcp":
        return dict(resource=resource, authorization_servers=[issuer])
    if url == issuer+"/.well-known/oauth-authorization-server":
        return dict(issuer=issuer, authorization_endpoint=issuer+"/start", token_endpoint=issuer+"/token",
                    revocation_endpoint=issuer+"/revoke", code_challenge_methods_supported=["S256"])
    if url == issuer+"/revoke":
        revocations.append(fields["token_type_hint"])
        return {}
    assert url == issuer+"/token" and fields["resource"] == resource
    if fields["grant_type"] == "authorization_code":
        assert fields["code"] == "approved"
        assert urlsafe_b64encode(sha256(fields["code_verifier"].encode()).digest()).decode()[:-1] == challenge
        return dict(access_token="synthetic", token_type="Bearer", expires_in=180, refresh_token="fixture")
    assert fields["refresh_token"] == "fixture"
    return dict(access_token="renewed", token_type="Bearer", expires_in=180)


with tempfile.TemporaryDirectory() as root:
    directory = Path(root)
    os.environ.update(OWNER_TELEGRAM_ID="11", TELEGRAM_BOT_ID="42", ATLAS_CONNECTOR_VAULT=root)
    path = directory/"mcp-remote.json"
    try:
        connect(directory, profile, "login", service, lambda url: authorize(url)+"wrong")
        raise AssertionError("incorrect state accepted")
    except ValueError:
        assert not path.exists()
    connect(directory, profile, "login", service, authorize)
    assert path.stat().st_mode & 0o777 == 0o600
    subprocess.run([sys.argv[1]], check=True)
    connect(directory, profile, "refresh", service)
    assert json.loads(path.read_text())["access_token"] == "renewed"
    connect(directory, profile, "login", service, authorize)
    connect(directory, profile, "revoke", service)
    assert revocations == ["refresh_token", "access_token"] and not path.exists()
    print("oauth: metadata, state, PKCE, binding, refresh, reauthorization and revocation ok")
