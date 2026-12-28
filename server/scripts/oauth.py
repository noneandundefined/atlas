"""Server-side public MCP client and installer for short-lived service credentials."""
import argparse
import base64
import fcntl
import getpass
import hashlib
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import sys
import tempfile
import time
from urllib.parse import parse_qs, urlencode, urlsplit

SERVICES = {
    "github": "https://api.github.com", "notion": "https://api.notion.com",
    "trello": "https://api.trello.com", "figma": "https://api.figma.com",
    "sheets": "https://sheets.googleapis.com", "calendar": "https://www.googleapis.com/calendar/v3",
    "drive": "https://www.googleapis.com/drive/v3",
}


def check(condition):
    if not condition:
        raise ValueError("Invalid authorization configuration or response")


def https(url):
    check(re.fullmatch(r"https://[a-z0-9.-]+(?::[0-9]+)?(?:/[a-zA-Z0-9._/-]*)?", url))
    check(".." not in url and "/./" not in url)
    return urlsplit(url)


def request(url, fields=None):
    https(url)
    args = ["curl", "-q", "--silent", "--fail", "--proto", "=https", "--noproxy", "*",
            "--connect-timeout", "5", "--max-time", "25", "--max-filesize", "131072",
            "--write-out", "\n%{http_code}", "--url", url]
    data = b""
    if fields is not None:
        args += ["--data-binary", "@-"]
        data = urlencode(fields).encode()
    response = subprocess.run(args, input=data, capture_output=True, timeout=30, check=True)
    raw, status = response.stdout.rsplit(b"\n", 1)
    check(status == b"200")
    return json.loads(raw) if raw else {}


def discover(profile, send):
    resource, issuer = profile["resource"], profile["issuer"]
    server, authority = https(resource), https(issuer)
    metadata = send("https://"+server.netloc+"/.well-known/oauth-protected-resource"+server.path)
    check(metadata["resource"] == resource and issuer in metadata["authorization_servers"])
    info = send("https://"+authority.netloc+"/.well-known/oauth-authorization-server"+authority.path)
    check(info["issuer"] == issuer and "S256" in info["code_challenge_methods_supported"])
    for key in ("authorization_endpoint", "token_endpoint", "revocation_endpoint"):
        check(https(info[key]).netloc == authority.netloc)
    return info


def consent(url):
    query = parse_qs(urlsplit(url).query)
    redirect = query["redirect_uri"][0]

    class Callback(BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_GET(self):
            parts = urlsplit(self.path)
            valid = parts.path == "/callback" and parse_qs(parts.query).get("state") == query["state"]
            if valid:
                self.server.result = redirect+"?"+parts.query
            self.send_response(200 if valid else 400)
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(b"Return to the Atlas terminal." if valid else b"Invalid callback.")

    with HTTPServer(("127.0.0.1", urlsplit(redirect).port), Callback) as server:
        server.timeout = 2
        server.result = None
        print("Открой ссылку на этом устройстве и подтверди доступ\n"+url, flush=True)
        deadline = time.monotonic()+180
        while not server.result and time.monotonic() < deadline:
            server.handle_request()
        check(server.result)
        return server.result


def grant(profile, info, previous=None, send=request, approve=consent):
    fields = dict(client_id=profile["client_id"], resource=profile["resource"])
    if previous:
        fields.update(grant_type="refresh_token", refresh_token=previous["refresh_token"])
    else:
        redirect = profile["redirect_uri"]
        check(re.fullmatch(r"http://127\.0\.0\.1:[1-9][0-9]{3,4}/callback", redirect))
        verifier, state = secrets.token_urlsafe(48), secrets.token_urlsafe(32)
        challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).decode().rstrip("=")
        query = dict(fields, response_type="code", redirect_uri=redirect, scope=profile["scope"], state=state,
                     code_challenge_method="S256", code_challenge=challenge)
        result = approve(info["authorization_endpoint"]+"?"+urlencode(query))
        check(result.split("?", 1)[0] == redirect and not urlsplit(result).fragment)
        params = parse_qs(urlsplit(result).query, strict_parsing=True)
        check(params["state"] == [state] and len(params["code"]) == 1 and "error" not in params)
        check(params.get("iss", [profile["issuer"]]) == [profile["issuer"]])
        fields.update(grant_type="authorization_code", code=params["code"][0],
                      code_verifier=verifier, redirect_uri=redirect)
    tokens = send(info["token_endpoint"], fields)
    check(tokens["token_type"].lower() == "bearer" and int(tokens["expires_in"]) > 5)
    check(set(tokens.get("scope", profile["scope"]).split()) == set(profile["scope"].split()))
    return dict(access_token=tokens["access_token"], expires=int(time.time())+int(tokens["expires_in"]),
                refresh_token=tokens.get("refresh_token", (previous or {}).get("refresh_token")))


def store(path, value):
    with tempfile.NamedTemporaryFile(dir=path.parent, mode="w", delete=False) as output:
        json.dump(value, output)
        output.flush()
        os.fsync(output.fileno())
    os.replace(output.name, path)


def connect(directory, profile, action, send=request, approve=consent):
    name = profile["connection"]
    check(re.fullmatch(r"[a-zA-Z0-9_-]{1,64}", name))
    office = profile["type"] == "office"
    check(office or profile["type"] == "mcp")
    binding = dict(bot=os.environ["TELEGRAM_BOT_ID"], owner=os.environ["OWNER_TELEGRAM_ID"],
                   connection=name, type=profile["type"], resource=profile["resource"])
    check(all(re.fullmatch(r"[1-9][0-9]*", binding[k]) for k in ("bot", "owner")))
    path = directory / (profile["type"]+"-"+name+".json")
    check(not path.is_symlink())
    prior = json.loads(path.read_text()) if path.exists() else None
    if office:
        check(SERVICES[name] == binding["resource"])
    else:
        binding.update(issuer=profile["issuer"], client_id=profile["client_id"], scope=profile["scope"])
    if prior:
        check(all(prior[k] == v for k, v in binding.items()))
    if action == "revoke":
        check(prior)
        # Disable the worker first. Keep a private retry record on provider failure.
        if not office:
            store(path, dict(prior, expires=0))
            info = discover(profile, send)
            for key in ("refresh_token", "access_token"):
                if prior.get(key):
                    send(info["revocation_endpoint"], dict(token=prior[key], token_type_hint=key,
                                                          client_id=profile["client_id"]))
        path.unlink()
        return
    if office:
        check(action == "install" and 5 < int(profile["lifetime"]) <= 31536000)
        if name == "trello":
            binding["consumer_key"] = getpass.getpass("Trello API key ")
            check(re.fullmatch("[a-zA-Z0-9_-]{1,128}", binding["consumer_key"]))
        binding.update(access_token=getpass.getpass("Access token "), expires=int(time.time())+int(profile["lifetime"]))
    else:
        check(action == "login" or (action == "refresh" and prior and prior["expires"] and prior["refresh_token"]))
        info = discover(profile, send)
        binding.update(grant(profile, info, prior if action == "refresh" else None, send, approve))
    check(re.fullmatch(r"[a-zA-Z0-9._~+/=-]{1,8192}", binding["access_token"]))
    store(path, binding)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=["login", "refresh", "revoke", "install"])
    parser.add_argument("profile", type=Path)
    args = parser.parse_args()
    directory = Path(os.environ["ATLAS_CONNECTOR_VAULT"])
    check(directory.is_absolute())
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    check(not directory.is_symlink() and directory.stat().st_uid == os.geteuid()
          and not directory.stat().st_mode & 0o077)
    with (directory/".lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        connect(directory, json.loads(args.profile.read_text()), args.action)
    print("Настройки доступа обновлены.")


if __name__ == "__main__":
    try:
        check(sys.stdin.isatty() or "install" not in sys.argv)
        main()
    except (OSError, EOFError, ValueError, KeyError, TypeError, subprocess.SubprocessError):
        raise SystemExit("Операция не завершена. Проверь профиль, разрешения и доступность сервера авторизации.") from None
