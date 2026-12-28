"""Ephemeral offline Telegram Login signer. Only mount in the isolated test network."""
from base64 import urlsafe_b64encode
from hashlib import sha256
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
from subprocess import check_output, DEVNULL
from tempfile import TemporaryDirectory
import time
from urllib.request import Request, urlopen


def encode(data):
    return urlsafe_b64encode(data).rstrip(b"=").decode()


def segment(value):
    return encode(json.dumps(value, ensure_ascii=False, separators=(",", ":")).encode())


def serve(key):
    check_output(["openssl", "genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048",
                  "-pkeyopt", "rsa_keygen_pubexp:65537", "-out", key], stderr=DEVNULL)
    modulus = check_output(["openssl", "rsa", "-in", key, "-noout", "-modulus"]).decode().split("=", 1)[1]
    jwk = dict(kty="RSA", alg="RS256", kid="test-oidc", key_ops=["verify"], e="AQAB",
               n=encode(bytes.fromhex(modulus)))

    class Service(BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def respond(self, obj):
            data = json.dumps(obj).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            if self.path != "/jwks":
                return self.send_error(404)
            self.respond({"keys": [jwk]})

        def do_POST(self):
            size = int(self.headers["Content-Length"])
            if self.path != "/sign" or not 1 <= size <= 4096:
                return self.send_error(400)
            data = json.loads(self.rfile.read(size))
            signing_input = segment(data["header"]) + "." + segment(data["claims"])
            signature = check_output(["openssl", "dgst", "-sha256", "-sign", key],
                                     input=signing_input.encode(), stderr=DEVNULL)
            self.respond({"id_token": signing_input + "." + encode(signature)})

    ThreadingHTTPServer(("0.0.0.0", 8103), Service).serve_forever()


def run(call, sql):
    assert sql("SELECT demo FROM installation") == "t"
    owner = int(sql("SELECT owner_id FROM installation"))
    bot = sql("SELECT bot_id FROM installation")

    def challenge():
        result = call("POST", "/auth/challenge", {}, bearer="")
        assert result["client_id"] == bot and result["expires_in"] == 300
        assert len(result["nonce"]) == 64
        return result["nonce"]

    def sign(nonce, header=None, **changes):
        now = int(time.time())
        claims = dict(iss="https://oauth.telegram.org", sub="1200000000000000000", aud=bot,
                      iat=now, exp=now+3600, nonce=nonce, id=owner, name="Пример",
                      preferred_username="fixture_oidc", picture="https://example.test/test.jpg")
        claims.update(changes)
        fields = dict(header=header or dict(alg="RS256", typ="JWT", kid="test-oidc"), claims=claims)
        request = Request("http://oidc:8103/sign", json.dumps(fields).encode(),
                          headers={"Content-Type": "application/json"})
        with urlopen(request, timeout=5) as response:
            return json.load(response)

    def rejected(payload, status=401):
        call("POST", "/auth/oidc", payload, status=status, bearer="")

    call("POST", "/auth/challenge", {"id": owner}, status=400, bearer="")
    rejected({"id_token": "invalid"})
    rejected(sign(challenge(), id=owner+1, sub=str(owner)), 403)
    nonce = challenge()
    for change in (dict(iss="https://example.test"), dict(aud="123"), dict(exp=int(time.time())-1),
                   dict(iat=int(time.time())+600), dict(iat=int(time.time())-600),
                   dict(sub=""), dict(id=None), dict(id=str(owner))):
        rejected(sign(nonce, **change))
    for header in (dict(alg="ES256", kid="test-oidc"), dict(alg="RS256", kid="other")):
        rejected(sign(nonce, header=header))
    rejected(sign("0"*64))
    signed = sign(nonce)
    token = signed["id_token"]
    prefix, sig = token.rsplit(".", 1)
    rejected({"id_token": prefix+"."+("A" if sig[0] != "A" else "B")+sig[1:]})
    rejected({"id_token": token + "="})
    rejected(dict(signed, id=owner))

    session = call("POST", "/auth/oidc", signed, bearer="")
    assert session["mini"] is False
    profile = call("GET", "/profile", bearer=session["token"])
    assert profile["id"] == str(owner) and profile["username"] == "fixture_oidc" and not profile["mini"]
    assert sql(f"SELECT count(*) FROM sessions WHERE proof='{sha256(token.encode()).hexdigest()}'") == "1"
    rejected(signed)
    rejected(sign(nonce, name="Другая подпись"))

    old = challenge()
    sql(f"UPDATE oidc_challenges SET expires_at=now()-interval '1 second' "
        f"WHERE digest='{sha256(old.encode()).hexdigest()}'")
    rejected(sign(old))
    print("Telegram OIDC: verified owner, wrong ID, audience, issuer, expiry, nonce and replay OK", flush=True)


if __name__ == "__main__":
    with TemporaryDirectory() as directory:
        serve(str(Path(directory)/"temporary.pem"))
