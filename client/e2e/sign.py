"""One-off proofs for the isolated Playwright test. No network listener."""
from hashlib import sha256
from pathlib import Path
import hmac
import json
import os
import sys
import time
from urllib.parse import urlencode
from urllib.request import urlopen
from uuid import uuid4

assert os.environ["ATLAS_ENV"] == "demo"
options = json.load(sys.stdin)
now = int(time.time())
owner = 8100000001
if options.get("foreign"):
    owner += 1
if options["kind"] == "oidc":
    data = dict(header=dict(alg="RS256", typ="JWT", kid="test-oidc"),
                claims=dict(iss="https://oauth.telegram.org", sub=str(owner), aud="8200000002",
                            iat=now, exp=now+3600, nonce=options["nonce"], id=owner,
                            name="Владелец", preferred_username="atlas_owner"))
    with urlopen("http://oidc:8103/sign", json.dumps(data).encode(), timeout=6) as res:
        print(res.read().decode())
elif options["kind"] == "mini":
    token = Path("/run/atlas-bot/telegram").read_bytes()
    assert token.startswith(b"8200000002:")
    fields = dict(auth_date=str(now), user=json.dumps(dict(id=owner, first_name="Владелец", username="atlas_owner")),
                  query_id=uuid4().hex)
    if options.get("target"):
        fields["start_param"] = options["target"]
    data = "\n".join(f"{key}={value}" for key, value in sorted(fields.items()))
    key = hmac.digest(b"WebAppData", token, "sha256")
    fields["hash"] = hmac.new(key, data.encode(), sha256).hexdigest()
    print(json.dumps({"initData": urlencode(fields)}))
elif options["kind"] == "walt":
    payload = json.dumps(dict(native_wallet=True, empty_positions=True, available="120.25")).encode()
    with urlopen("http://emulator:8090/walt/test", payload, timeout=6) as res:
        print(json.dumps({"executions": json.load(res)["executions"]}))
else:
    raise ValueError("unexpected fixture")
