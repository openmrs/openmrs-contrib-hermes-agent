"""Hands agents short-lived GitHub App installation tokens for the access levels they've been granted.

Levels are defined in LEVELS_FILE (levels.json): the token's permissions and, optionally, its
repositories. GitHub caps a token at what its App was granted, so each level normally has its own
App. Credentials come from environment variables prefixed with the upper-cased level name:

  <LEVEL>_APP_ID
  <LEVEL>_INSTALLATION_ID
  <LEVEL>_PRIVATE_KEY_BASE64      the App's PEM private key, base64-encoded onto one line

A level with `app` instead uses another level's App and credentials, with fewer permissions: each
of its permissions must be one that level has, at the same or a lower access.

Agents authenticate with their LiteLLM virtual key, checked against LiteLLM's /key/info. A token
is issued only for a level in the key's `github_levels` metadata (set by the admin tool). A level
with `agent_only` is further limited to agent keys, never workspace keys. Keys
LiteLLM rejects (revoked, expired, blocked) get nothing.

  GET /token/<level>   Authorization: Bearer <LiteLLM key>; returns the token as plain text.
                       401 bad key, 403 level not granted, 404 unknown level, 503 level has no
                       App credentials, 502 GitHub or LiteLLM failed.
  GET /healthz         each level and whether it has App credentials, without calling GitHub.

Tokens last an hour and are reused until five minutes before expiry. Key checks are cached for a
minute, so revoking a grant can take a minute. JWTs are signed with the openssl CLI to avoid
Python dependencies.
"""

import base64
import hashlib
import json
import os
import re
import subprocess
import threading
import time
import urllib.error
import urllib.request
from dataclasses import dataclass
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LEVELS_FILE = os.environ.get("LEVELS_FILE", "/app/levels.json")
GITHUB_API_URL = os.environ.get("GITHUB_API_URL", "https://api.github.com").rstrip("/")
LITELLM_URL = os.environ.get("LITELLM_URL", "http://litellm:4000").rstrip("/")
REFRESH_BEFORE_EXPIRY = 300
GRANT_CACHE_SECONDS = 60
LEVEL_NAME = re.compile(r"^[a-z][a-z0-9_]*$")


class TokenError(Exception):
    def __init__(self, status: int, message: str) -> None:
        super().__init__(message)
        self.status = status


@dataclass
class Level:
    name: str
    permissions: dict[str, str]
    repositories: list[str] | None
    agent_only: bool
    app_id: str
    installation_id: str
    private_key: bytes

    @property
    def configured(self) -> bool:
        return bool(self.app_id and self.installation_id and self.private_key)


def load_levels() -> dict[str, Level]:
    with open(LEVELS_FILE) as f:
        definitions = json.load(f)
    levels = {}
    for name, spec in definitions.items():
        if not LEVEL_NAME.match(name):
            raise SystemExit(f"{LEVELS_FILE}: invalid level name {name!r}")
        permissions = spec.get("permissions") or {}
        if not permissions or any(v not in ("read", "write") for v in permissions.values()):
            raise SystemExit(f"{LEVELS_FILE}: {name} needs permissions, each 'read' or 'write'")
        app = spec.get("app", name)
        if app != name:
            app_spec = definitions.get(app)
            if not isinstance(app_spec, dict) or "app" in app_spec:
                raise SystemExit(f"{LEVELS_FILE}: {name}'s app {app!r} is not a level with its own App")
            app_permissions = app_spec.get("permissions") or {}
            if any(app_permissions.get(k) not in (v, "write") for k, v in permissions.items()):
                raise SystemExit(f"{LEVELS_FILE}: {name} asks for permissions its app {app!r} doesn't have")
        prefix = app.upper()
        levels[name] = Level(
            name=name,
            permissions=permissions,
            repositories=spec.get("repositories"),
            agent_only=spec.get("agent_only", False),
            app_id=os.environ.get(f"{prefix}_APP_ID", "").strip(),
            installation_id=os.environ.get(f"{prefix}_INSTALLATION_ID", "").strip(),
            private_key=base64.b64decode(os.environ.get(f"{prefix}_PRIVATE_KEY_BASE64", "").strip() or b""),
        )
    return levels


LEVELS = load_levels()


def _b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def _sign(private_key: bytes, message: bytes) -> bytes:
    # The key reaches openssl through a pipe, so it's never written to disk.
    read_fd, write_fd = os.pipe()
    try:
        os.write(write_fd, private_key)
        os.close(write_fd)
        write_fd = None
        result = subprocess.run(
            ["openssl", "dgst", "-sha256", "-sign", f"/dev/fd/{read_fd}"],
            input=message, capture_output=True, check=False, pass_fds=(read_fd,),
        )
    finally:
        os.close(read_fd)
        if write_fd is not None:
            os.close(write_fd)
    if result.returncode != 0:
        raise TokenError(502, f"signing the App JWT failed: {result.stderr.decode(errors='replace').strip()}")
    return result.stdout


def _app_jwt(level: Level) -> str:
    now = int(time.time())
    # iat is backdated to allow for clock drift; GitHub rejects expiries over 10 minutes.
    header = _b64url(json.dumps({"alg": "RS256", "typ": "JWT"}).encode())
    payload = _b64url(json.dumps({"iat": now - 60, "exp": now + 540, "iss": level.app_id}).encode())
    signing_input = f"{header}.{payload}".encode()
    return f"{header}.{payload}.{_b64url(_sign(level.private_key, signing_input))}"


def _mint(level: Level) -> tuple[str, float]:
    body: dict = {"permissions": level.permissions}
    if level.repositories is not None:
        body["repositories"] = level.repositories
    request = urllib.request.Request(
        f"{GITHUB_API_URL}/app/installations/{level.installation_id}/access_tokens",
        method="POST",
        data=json.dumps(body).encode(),
        headers={
            "Authorization": f"Bearer {_app_jwt(level)}",
            "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28",
            "Content-Type": "application/json",
        },
    )
    try:
        with urllib.request.urlopen(request, timeout=15) as response:
            result = json.load(response)
    except urllib.error.HTTPError as e:
        detail = e.read().decode(errors="replace")[:300]
        raise TokenError(502, f"GitHub refused the {level.name} token request: HTTP {e.code} {detail}")
    except (urllib.error.URLError, TimeoutError) as e:
        raise TokenError(502, f"could not reach GitHub: {e}")
    expires = datetime.fromisoformat(result["expires_at"].replace("Z", "+00:00")).timestamp()
    return result["token"], expires


def _key_metadata(litellm_key: str) -> dict:
    """The key's metadata, from /key/info authenticated as the key itself."""
    request = urllib.request.Request(f"{LITELLM_URL}/key/info", headers={"Authorization": f"Bearer {litellm_key}"})
    try:
        with urllib.request.urlopen(request, timeout=10) as response:
            info = json.load(response).get("info") or {}
    except urllib.error.HTTPError as e:
        if e.code in (400, 401, 403, 404):
            raise TokenError(401, "LiteLLM did not accept this key")
        raise TokenError(502, f"LiteLLM key check failed: HTTP {e.code}")
    except (urllib.error.URLError, TimeoutError) as e:
        raise TokenError(502, f"could not reach LiteLLM: {e}")
    if info.get("status", "active") != "active":
        raise TokenError(401, f"key is {info.get('status')}")
    return info.get("metadata") or {}


_lock = threading.Lock()
_tokens: dict[str, tuple[str, float]] = {}
_keys: dict[str, tuple[dict, float]] = {}


def _cached_metadata(litellm_key: str) -> dict:
    digest = hashlib.sha256(litellm_key.encode()).hexdigest()
    with _lock:
        cached = _keys.get(digest)
        if cached and cached[1] > time.time():
            return cached[0]
    metadata = _key_metadata(litellm_key)
    with _lock:
        _keys[digest] = (metadata, time.time() + GRANT_CACHE_SECONDS)
    return metadata


def token_for(level_name: str, litellm_key: str) -> str:
    level = LEVELS.get(level_name)
    if level is None:
        raise TokenError(404, f"unknown level {level_name!r}; levels: {', '.join(sorted(LEVELS)) or 'none'}")
    if not litellm_key:
        raise TokenError(401, "missing Authorization: Bearer <LiteLLM key>")
    metadata = _cached_metadata(litellm_key)
    if level_name not in (metadata.get("github_levels") or []):
        raise TokenError(403, f"this agent has not been granted {level_name}")
    # Allow-list: only an agent's own key qualifies, so a workspace key or any future role is refused.
    if level.agent_only and not (metadata.get("hermes_agent") and "hermes_role" not in metadata):
        raise TokenError(403, "level is for agents only")
    if not level.configured:
        raise TokenError(503, f"{level_name} has no GitHub App credentials (see secrets/github-app.env)")
    with _lock:
        cached = _tokens.get(level_name)
        if cached is None or cached[1] - time.time() < REFRESH_BEFORE_EXPIRY:
            cached = _tokens[level_name] = _mint(level)
            print(f"minted {level_name} token, expires {datetime.fromtimestamp(cached[1]).isoformat()}", flush=True)
        return cached[0]


class Handler(BaseHTTPRequestHandler):
    def _reply(self, status: int, text: str) -> None:
        data = text.encode()
        self.send_response(status)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path == "/healthz":
            self._reply(200, "".join(
                f"{name}: {'configured' if level.configured else 'not configured'}\n" for name, level in LEVELS.items()
            ))
            return
        if not self.path.startswith("/token/"):
            self._reply(404, "not found\n")
            return
        level_name = self.path[len("/token/"):]
        auth = self.headers.get("Authorization", "")
        try:
            self._reply(200, token_for(level_name, auth[len("Bearer "):].strip() if auth.startswith("Bearer ") else ""))
        except TokenError as e:
            print(f"{level_name} token refused ({e.status}): {e}", flush=True)
            self._reply(e.status, f"{e}\n")

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    for level in LEVELS.values():
        print(f"github-token: {level.name} {'configured' if level.configured else 'not configured'}", flush=True)
    ThreadingHTTPServer(("0.0.0.0", 8080), Handler).serve_forever()
