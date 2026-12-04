#!/usr/bin/env bash
#
# Checks this stack's security properties and the parts that depend on LiteLLM and Hermes
# internals. Re-run after changing compose.yaml, any image or Dockerfile, litellm/, hermes/,
# admin/, github-token/, or workspace/.
#
# Usage: tests/run.sh
#
# Uses fake credentials, mock models, and fake Jev, Atlassian, Anthropic, GitHub, and OIDC endpoints,
# so nothing reaches a real provider. Runs as its own Compose project ("hermes-test-N", where N is the
# run's slot) with its own images, and removes its containers and volumes on exit, so a running
# stack is untouched. Up to ten runs can go at once, e.g. from different worktrees: each claims a
# free slot (see tests/slot_lock.py) for its project, bridge names, port, and image tags. Needs
# Docker Compose 2.24.4+
# (for !override) and python3, openssl, shasum, base64, and git on the host.
#
# What it checks:
#   1. compose.yaml separates secrets, volumes, and networks; every service has no-new-privileges
#      and only the capabilities it needs; only the reviewer's webhook port is published beyond
#      127.0.0.1 (static).
#   2. Admin tool: agent add/edit/board/rotate/slack/delete; key lockdown (no management API, no
#      provider passthroughs, agent models only; workspace keys only /key/info; board page keys only
#      `fast`, chat, and read-only MCP servers); monthly budgets that survive rotation; per-key MCP
#      access with the right credential and only that server's tools; mcp-atlassian serves exactly
#      the allowed tools and refuses requests without a key; root-only workspace configuration; the
#      interactive interface.
#   3. Every Hermes side task, including background review and curator, uses LiteLLM's `fast`, for
#      agents and board pages.
#   4. `auto` classifier chain: Jev decides; if Jev fails, the LLM classifier does.
#   5. Hermes end to end: `auto` context length is 768000; chat goes through the router; titles
#      come from `fast`; the read-only SOUL.md reaches the model; MCP reaches only granted servers;
#      the terminal, file tools, and execute_code run in the workspace; the agent can't change its
#      .env but sees admin's changes after a restart; it holds no other secrets and can't reach
#      Postgres; it has no webhook listener.
#   6. tier_classifier.py internals: refuses router classifier models, follows Router rebuilds,
#      declines re-entry.
#   7. Classifier fallbacks: both fail -> heuristic; classifier model `auto` refused without
#      recursing; ROUTER_CLASSIFIERS=llm and a missing TypeSafe key skip Jev. Admin refuses an MCP
#      server with an empty credential and only warns about one that's down.
#   8. Each tier model's requests mark the system prompt and latest message for prompt caching.
#   9. gh in the workspace (and git through it) gets GitHub App tokens only for granted levels;
#      tokens carry each level's permissions and repository limits, are reused, and need a valid,
#      unrevoked key; the App key never reaches the agent or workspace; commits are authored as
#      the bot.
#  10. Board page: only kanban-web's port is reachable; only users the OIDC provider logs in reach the
#      Kanban tab and the board chat, and nothing else of the dashboard (secrets, settings, files,
#      cron, profiles, its terminal chat); it shares the agent's boards, and the agent, not the page,
#      runs their tasks; the chat has only Kanban and read-only tools, only `fast`, and no commands; the
#      page holds no agent secrets, can't reach the agent's services, and its cookies are Secure
#      behind an HTTPS proxy.
#  11. Workspaces: the default one opens a page with agent-browser; only the agent's key logs in,
#      and the agent refuses a different host key; commands run as an unprivileged user on a
#      read-only root filesystem, with each JDK; a branch and a pull request clone from a local git
#      server; the workspace can't read its configuration or reach LiteLLM or Postgres, and holds no
#      agent secrets; going idle kills its processes and deletes its files except the caches, or with
#      WORKSPACE_KEEP_FILES keeps /work, also across restarts. Then purging the agents removes all
#      of their data.
#  12. Reviewer: its services start with the managed config and SOUL.md mounted, and the plugin with
#      its pr-review skill from the image, which the agent can't change; a skill planted through the
#      workspace's sync_back comes back to the agent's own skills, which reviews list. The
#      plugin turns a github-pr webhook event into one Kanban task per commit, only for an open PR's
#      head on GitHub (a newer commit archives the older task; a resent or older one changes
#      nothing), with the pr-review skill, and skips the route's agent run; other routes and
#      platforms pass. post_pr_review posts one COMMENT review, with a github_review token, only in
#      a worker of a task the plugin made, for that task's PR and commit, once per (repository, PR,
#      commit), also across workers and at once; GitHub's 422 for a line leaves a retry possible,
#      any other 422 says not to retry, a refused connection records nothing, and an unknown outcome
#      (a 5xx, an unreadable answer) counts as posted. A worker can't reach other tasks' Kanban
#      tools, and its terminal and file tools run in its own directory, which the first of them
#      creates in the workspace. The github-pr route needs a valid signature, and queues a review
#      only for a ready, human-authored PR to a listed repository, after its coalesce window and for
#      the newest of a PR's commits in it; the dispatcher runs it as a worker that gets the
#      reviewer's SOUL.md and the pr-review skill but not the PR's text, exactly its tools, and its
#      own directory in the workspace, and finishes the task; two PRs' reviews run at once.
#
# Environment:
#   COMPOSE            Compose command (default "docker compose"; e.g. "docker-compose")
#   TEST_SLOT          Slot to use, 0-9 (default: the first free one); fails if another run has it
#   TEST_LITELLM_PORT  Host port the test LiteLLM publishes (default 14000 plus the slot; not used by
#                      the tests)
#   TEST_BOARD_PORT    Host port the test board page publishes (default 19119 plus the slot)
#   TEST_REVIEWER_PORT Host port the test reviewer's webhook publishes (default 14644 plus the slot)

set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
compose_cmd="${COMPOSE:-docker compose}"
# slot_lock.py holds the slot until this script exits; fd 3 keeps its output pipe open meanwhile.
exec 3< <(python3 "$root/tests/slot_lock.py" "${TMPDIR:-/tmp}/hermes-test-slots" $$ ${TEST_SLOT:+"$TEST_SLOT"})
if ! read -r TEST_SLOT <&3; then
  exit 1
fi
export TEST_SLOT
export TEST_LITELLM_PORT="${TEST_LITELLM_PORT:-$((14000 + TEST_SLOT))}"
export TEST_BOARD_PORT="${TEST_BOARD_PORT:-$((19119 + TEST_SLOT))}"
export TEST_REVIEWER_PORT="${TEST_REVIEWER_PORT:-$((14644 + TEST_SLOT))}"
# Exported to override the repository's .env, which Compose also reads.
export GIT_BOT_NAME="test-app[bot]" GIT_BOT_EMAIL="1+test-app[bot]@users.noreply.github.com"
master_key="sk-test-master"
expected_context=768000
# LiteLLM's log line when a classifier plugin call goes wrong (as opposed to declining).
plugin_error_pattern='classifier plugin (failed|timed out|returned)'

TEST_WORK="$(mktemp -d)"
export TEST_WORK
failures=0

# compose.yaml with a board page for `default` added, as `bin/admin agent compose default --board` prints
# it: what an operator does to give an agent one. compose.yaml itself has none.
python3 - "$root" "$TEST_WORK/compose.yaml" <<'EOF'
import sys
sys.path.insert(0, sys.argv[1] + "/admin")
from hermes_admin.__main__ import COMPOSE_BOARD
compose = open(sys.argv[1] + "/compose.yaml").read()
board = COMPOSE_BOARD.format(name="default", var="DEFAULT", port=9119)
assert compose.count("\nnetworks:\n") == 1, "compose.yaml: expected one top-level networks: line"
open(sys.argv[2], "w").write(compose.replace("\nnetworks:\n", "\n" + board + "\nnetworks:\n", 1))
EOF

compose() {
  # shellcheck disable=SC2086 # compose_cmd may be two words ("docker compose")
  $compose_cmd --progress quiet -p "hermes-test-$TEST_SLOT" --project-directory "$root" \
    -f "$TEST_WORK/compose.yaml" -f "$root/tests/compose.test.yaml" "$@"
}

cleanup() {
  compose --profile admin down -v --remove-orphans >/dev/null 2>&1 || true
  rm -rf "$TEST_WORK"
}
trap cleanup EXIT

pass() { echo "  PASS: $1"; }
fail() { echo "  FAIL: $1"; failures=$((failures + 1)); }

expect() {
  local name="$1" expected="$2" actual="$3"
  if [ "$expected" = "$actual" ]; then pass "$name"; else fail "$name (expected '$expected', got '$actual')"; fi
}

expect_ok() {
  local name="$1"
  shift
  if "$@" >"$TEST_WORK/out" 2>&1; then pass "$name"; else fail "$name ($(tail -n 3 "$TEST_WORK/out"))"; fi
}

expect_refused() {
  local name="$1"
  shift
  if "$@" >"$TEST_WORK/out" 2>&1; then fail "$name (command succeeded)"; else pass "$name"; fi
}

# Logs go to a file first: grep on a pipe can exit early, and under pipefail the writer's SIGPIPE
# would fail the pipeline.
log_count() {
  local service="$1" pattern="$2"
  compose logs --no-log-prefix "$service" > "$TEST_WORK/$service.log" 2>&1 || true
  grep -cE "$pattern" "$TEST_WORK/$service.log" || true
}

log_count_fixed() {
  local service="$1" text="$2"
  compose logs --no-log-prefix "$service" > "$TEST_WORK/$service.log" 2>&1 || true
  grep -cF -- "$text" "$TEST_WORK/$service.log" || true
}

set_jev_mode() {
  compose exec -T fake-jev sh -c "echo $1 > /tmp/mode"
}

jev_calls() {
  log_count fake-jev "jev request"
}

admin() {
  compose run --rm -T admin "$@"
}

# Runs admin with $1 on stdin, expanding escapes like \n.
admin_stdin() {
  local input="$1"
  shift
  printf '%b' "$input" | compose run --rm -T admin "$@"
}

# Runs a shell command in the admin container, which has all of agents-data at /agents.
admin_sh() {
  compose run --rm -T --entrypoint sh admin -c "$1"
}

agent_key() {
  admin_sh "sed -n 's/^LITELLM_API_KEY=//p' /agents/$1/.env"
}

board_key() {
  admin_sh "sed -n 's/^LITELLM_API_KEY=//p' /boards/$1/.env 2>/dev/null"
}

# Requests LiteLLM; prints the status and leaves the body in $TEST_WORK/body.
request() {
  local method="$1" path="$2" key="$3" data="${4:-}"
  [ -n "$data" ] || data='{}'
  compose exec -T litellm python3 /tests/http_request.py "$method" "$path" "$key" "$data" > "$TEST_WORK/response"
  tail -n +2 "$TEST_WORK/response" > "$TEST_WORK/body"
  head -n 1 "$TEST_WORK/response"
}

# Prints `auto`'s reply, which names the tier model that answered.
ask_auto() {
  local key="$1" prompt="$2"
  request POST /v1/chat/completions "$key" \
    "{\"model\": \"auto\", \"messages\": [{\"role\": \"user\", \"content\": \"$prompt\"}]}" >/dev/null
  python3 -c 'import json, sys; d = json.load(open(sys.argv[1])); print(d["choices"][0]["message"]["content"] if "choices" in d else d)' \
    "$TEST_WORK/body"
}

# Asks `auto` and checks both the answering tier model and how many times Jev was called.
expect_auto() {
  local name="$1" prompt="$2" expected_reply="$3" expected_jev_calls="$4"
  local before reply
  before="$(jev_calls)"
  reply="$(ask_auto "$reader_key" "$prompt")"
  expect "$name" "$expected_reply" "$reply"
  expect "$name: Jev calls" "$expected_jev_calls" "$(($(jev_calls) - before))"
}

expect_no_plugin_errors() {
  expect "$1: no classifier plugin errors" "0" "$(log_count litellm "$plugin_error_pattern")"
}

restart_litellm() {
  compose up -d --wait --wait-timeout 180 --force-recreate --no-deps litellm >/dev/null
}

expect_route_denied() {
  local name="$1" key="$2" method="$3" path="$4" status
  status="$(request "$method" "$path" "$key")"
  if grep -q "not allowed to call this route" "$TEST_WORK/body"; then
    pass "$name: $method $path denied"
  else
    fail "$name: $method $path denied (HTTP $status: $(head -c 200 "$TEST_WORK/body"))"
  fi
}

# Calls a tool on tests/fake_atlassian.py through one MCP server; prints the account LiteLLM used
# (read/jira-write/confluence-write/none), "denied" (key not granted the server), or
# "error <status>: <body>" (including a tool the server doesn't allow).
atlassian_call() {
  local key="$1" server_id="$2" tool="${3:-jira_get_issue}" status
  status="$(request POST /mcp-rest/tools/call "$key" \
    "{\"server_id\": \"$server_id\", \"name\": \"$tool\", \"arguments\": {}}")"
  python3 - "$TEST_WORK/body" "$status" <<'EOF'
import json, sys
body, status = open(sys.argv[1]).read(), sys.argv[2]
try:
    data = json.loads(body)
except ValueError:
    data = {}
if isinstance(data, dict) and data.get("content") and not data.get("isError"):
    print(data["content"][0].get("text"))
elif "access_denied" in body or "not allowed to access" in body:
    print("denied")
else:
    print(f"error {status}: {body[:150]}")
EOF
}

# How many calls to a tool have reached tests/fake_atlassian.py, to check a refused call never got
# upstream.
fake_atlassian_calls() {
  log_count_fixed fake-atlassian "atlassian call tool=$1 "
}

# Prints a field of one agent from `admin agent show --json`.
agent_field() {
  admin agent show "$1" --json | python3 -c 'import json, sys; v = json.load(sys.stdin)[sys.argv[1]]; print(",".join(v) if isinstance(v, list) else v)' "$2"
}

echo "== Setup"
compose --profile admin down -v --remove-orphans >/dev/null 2>&1 || true
# litellm-upstream.yaml, for the reviewer's webhook checks, sends the tier models to fake-anthropic.
python3 "$root/tests/make_litellm_config.py" "$root/litellm/config.yaml" "$TEST_WORK/litellm.yaml" \
  "$TEST_WORK/litellm-upstream.yaml"
# Throwaway GitHub App key pair: github-token signs, fake-github verifies.
openssl genrsa -out "$TEST_WORK/github-app.pem" 2048 2>/dev/null
openssl rsa -in "$TEST_WORK/github-app.pem" -pubout -out "$TEST_WORK/github-app.pub.pem" 2>/dev/null
# All levels share the test App. The test-only github_test_write checks that write permissions
# and repository limits reach GitHub and that grants are enforced per level.
github_key_base64="$(base64 < "$TEST_WORK/github-app.pem" | tr -d '\n')"
for prefix in GITHUB_READ GITHUB_PR GITHUB_TEST_WRITE; do
  echo "${prefix}_APP_ID=12345"
  echo "${prefix}_INSTALLATION_ID=67890"
  echo "${prefix}_PRIVATE_KEY_BASE64=$github_key_base64"
done > "$TEST_WORK/github-app.env"
python3 -c 'import json, sys
levels = json.load(open(sys.argv[1]))
levels["github_test_write"] = {"permissions": {"contents": "write", "metadata": "read", "pull_requests": "write"},
                               "repositories": ["openmrs-test-repo"]}
json.dump(levels, open(sys.argv[2], "w"), indent=2)' "$root/github-token/levels.json" "$TEST_WORK/github-levels.json"
# The reviewer's managed config with a 5-second coalesce window (30 at most), and a dispatcher that
# looks for ready tasks every 5 seconds, not 60, so the webhook checks don't wait. Everything else is
# the real file.
python3 - "$root/hermes/reviewer/config.yaml" "$TEST_WORK/reviewer-config.yaml" <<'PY'
import sys
config = open(sys.argv[1]).read()
for old, new in (("  window_seconds: 900\n", "  window_seconds: 5\n"), ("  max_wait_seconds: 3600\n", "  max_wait_seconds: 30\n"),
                 ("  max_in_progress: 2\n", "  max_in_progress: 2\n  dispatch_interval_seconds: 5\n")):
    if config.count(old) != 1:
        sys.exit(f"hermes/reviewer/config.yaml has no single {old.strip()!r} for the tests to change")
    config = config.replace(old, new)
open(sys.argv[2], "w").write(config)
PY
# The workspace's test repository: `main` and a pull request (refs/pull/7/head) that differ in one
# file, served by fake-git, which allows partial clones as GitHub does.
git -c init.defaultBranch=main init -q "$TEST_WORK/repo"
git_test() { git -C "$TEST_WORK/repo" -c user.name=test -c user.email=test@example.org "$@"; }
echo main > "$TEST_WORK/repo/marker" && git_test add marker && git_test commit -qm main
git_test checkout -qb pr && echo pr > "$TEST_WORK/repo/marker" && git_test commit -qam pr
mkdir -p "$TEST_WORK/git"
git clone -q --bare "$TEST_WORK/repo" "$TEST_WORK/git/test-repo"
git -C "$TEST_WORK/git/test-repo" update-ref refs/pull/7/head "$(git_test rev-parse pr)"
git -C "$TEST_WORK/git/test-repo" config uploadpack.allowFilter true
mkdir -p "$TEST_WORK/check-home"
cp "$root/hermes/config.yaml" "$TEST_WORK/check-home/config.yaml"
mkdir -p "$TEST_WORK/board-check-home"
cp "$root/hermes/board.yaml" "$TEST_WORK/board-check-home/config.yaml"
# A throwaway certificate authority and certificate for tests/fake_oidc.py: the board page only accepts
# an https issuer. Python 3.14 needs the key-usage extensions.
mkdir -p "$TEST_WORK/tls"
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$TEST_WORK/tls/ca.key" -out "$TEST_WORK/tls/ca.crt" -days 1 \
  -subj /CN=hermes-test-ca -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign \
  -addext subjectKeyIdentifier=hash 2>/dev/null
openssl req -newkey rsa:2048 -nodes -keyout "$TEST_WORK/tls/fake-oidc.key" -out "$TEST_WORK/tls/fake-oidc.csr" \
  -subj /CN=fake-oidc 2>/dev/null
printf '%s\n' subjectAltName=DNS:fake-oidc basicConstraints=critical,CA:FALSE \
  keyUsage=critical,digitalSignature,keyEncipherment extendedKeyUsage=serverAuth subjectKeyIdentifier=hash \
  authorityKeyIdentifier=keyid > "$TEST_WORK/tls/ext"
openssl x509 -req -in "$TEST_WORK/tls/fake-oidc.csr" -CA "$TEST_WORK/tls/ca.crt" -CAkey "$TEST_WORK/tls/ca.key" \
  -CAcreateserial -out "$TEST_WORK/tls/fake-oidc.crt" -days 1 -extfile "$TEST_WORK/tls/ext" 2>/dev/null
chmod 644 "$TEST_WORK"/tls/*

echo "== 1. compose.yaml isolation (static)"
# Resolved against placeholder secrets (see tests/compose_isolation.py), so real secrets/*.env
# never reach the output.
python3 "$root/tests/compose_isolation.py" write-secrets "$TEST_WORK/compose-check/secrets"
# shellcheck disable=SC2086
if $compose_cmd --profile '*' --project-directory "$TEST_WORK/compose-check" -f "$root/compose.yaml" \
  config --format json 2>/dev/null > "$TEST_WORK/compose.json" &&
  python3 "$root/tests/compose_isolation.py" < "$TEST_WORK/compose.json"; then
  pass "compose.yaml isolation"
else
  fail "compose.yaml isolation (see output above)"
fi
# shellcheck disable=SC2086
if $compose_cmd --profile '*' --project-directory "$TEST_WORK/compose-check" -f "$TEST_WORK/compose.yaml" \
  config --format json 2>/dev/null > "$TEST_WORK/compose-board.json" &&
  grep -q '"kanban-web-default"' "$TEST_WORK/compose-board.json" &&
  python3 "$root/tests/compose_isolation.py" < "$TEST_WORK/compose-board.json"; then
  pass "compose.yaml with a board page isolation"
else
  fail "compose.yaml with a board page isolation (see output above)"
fi

echo "== Starting LiteLLM"
compose --profile admin build admin agent-default workspace-default agent-reviewer workspace-reviewer \
  github-token >/dev/null
compose up -d --wait --wait-timeout 180 postgres litellm mcp-atlassian github-token fake-jev fake-atlassian \
  fake-onyx fake-anthropic \
  fake-github fake-git >/dev/null

echo "== 2. Admin tool"
expect "agent servers lists the configured MCP servers" '["atlassian_confluence_write", "atlassian_jira_write", "atlassian_read", "onyx_search"]' "$(admin agent servers --json | python3 -c 'import json, sys; print(json.dumps(json.load(sys.stdin)))')"
expect "agent levels lists the GitHub access levels" '["github_pr", "github_read", "github_review", "github_test_write"]' "$(admin agent levels --json | python3 -c 'import json, sys; print(json.dumps(json.load(sys.stdin)))')"
expect_ok "agent add default (atlassian_read, github_read, with Slack)" admin_stdin \
  'SLACK_BOT_TOKEN=xoxb-test\nSLACK_APP_TOKEN=xapp-test\nSLACK_ALLOWED_USERS=U1\n' \
  agent add default --mcp atlassian_read --github github_read --from-stdin
expect_ok "agent add writer (atlassian_jira_write, \$50 budget)" admin agent add writer --mcp atlassian_jira_write --budget 50
expect_ok "agent add nobody (no MCP)" admin agent add nobody
expect_refused "agent add refuses an existing agent" admin agent add default --mcp atlassian_read
expect_refused "agent add refuses an unknown MCP server" admin agent add typo --mcp atlassian_raed
expect "unknown MCP server: no agent created" "" "$(admin agent list --json | python3 -c 'import json, sys; print(",".join(a["name"] for a in json.load(sys.stdin) if a["name"] == "typo"))')"
expect_refused "agent add refuses an unknown GitHub level" admin agent add typo --github github_raed
expect_refused "agent add refuses an invalid name" admin agent add Bad_Name
expect_refused "agent add refuses a zero budget" admin agent add typo --budget 0
expect_refused "agent add refuses a negative budget" admin agent add typo --budget -5
expect "agent list shows the agents" "default nobody writer" \
  "$(admin agent list --json | python3 -c 'import json, sys; print(" ".join(a["name"] for a in json.load(sys.stdin)))')"
# Without a terminal, input() doesn't end the prompt's line, so the shown agent's name follows it.
expect "agent show without a name asks which agent" "writer" \
  "$(admin_stdin '3\n' agent show | sed -n 's/^Which agent? \[1-3\] //p')"
expect_refused "agent show refuses a choice that isn't listed" admin_stdin '9\n' agent show
expect "agent slack --from-stdin needs a name" "error: give the agent's name: with --from-stdin, stdin holds the settings" \
  "$(admin_stdin 'SLACK_ALLOWED_USERS=U3\n' agent slack --from-stdin 2>&1 | head -n 1)"
expect "default's grants" "atlassian_read" "$(agent_field default mcp_servers)"
expect "nobody's grants" "" "$(agent_field nobody mcp_servers)"
expect "default's GitHub grants" "github_read" "$(agent_field default github_levels)"
expect "nobody's GitHub grants" "" "$(agent_field nobody github_levels)"
expect "agent add sets the default monthly budget" "1000.0" "$(agent_field default budget)"
expect "agent add sets the given monthly budget" "50.0" "$(agent_field writer budget)"
expect "budgets are on the agent's LiteLLM user, monthly" "50.0 1mo" \
  "$(request GET /user/info?user_id=hermes-agent-writer "$master_key" >/dev/null
     python3 -c 'import json, sys; u = json.load(open(sys.argv[1]))["user_info"]; print(u["max_budget"], u["budget_duration"])' \
     "$TEST_WORK/body")"
expect "default's .env: mode 600, owned by the Hermes user" "600 10000" "$(admin_sh 'stat -c "%a %u" /agents/default/.env')"
expect "default's .env has key, Slack settings, and workspace host" \
  "LITELLM_API_KEY SLACK_ALLOWED_USERS SLACK_APP_TOKEN SLACK_BOT_TOKEN TERMINAL_SSH_HOST" \
  "$(admin_sh 'cut -d= -f1 /agents/default/.env | sort | tr "\n" " "' | sed 's/ $//')"
expect "agent add gives the agent no board page: it doesn't need one" "absent none" \
  "$(admin_sh 'test -e /boards/writer && echo present || echo absent') $(admin agent show writer | sed -n 's/^  Board page: *//p')"
expect "agent add gives the agent a workspace key, not a second agent key" "1 1 True" \
  "$(agent_field default keys) $(agent_field default workspace_keys) $(agent_field default has_workspace)"
expect "default's SSH key: mode 600, owned by the Hermes user; known_hosts pins workspace-default" \
  "600 10000 [workspace-default]:2222 ssh-ed25519" \
  "$(admin_sh 'stat -c "%a %u" /agents/default/ssh/id_ed25519; cut -d" " -f1,2 /agents/default/ssh/known_hosts' | tr '\n' ' ' | sed 's/ $//')"
expect "workspace configuration is root-only" "700 0 600 0 600 0 600 0" \
  "$(admin_sh 'cd /workspaces/default && stat -c "%a %u" . authorized_keys ssh_host_ed25519_key litellm_key' | tr '\n' ' ' | sed 's/ $//')"
workspace_key() {
  admin_sh "cat /workspaces/$1/litellm_key"
}
default_workspace_key="$(workspace_key default)"
expect "workspace key can read its own key info" "200" "$(request GET /key/info "$default_workspace_key")"
for route in "POST /v1/chat/completions" "GET /v1/models" "POST /mcp-rest/tools/call" "POST /key/generate" \
  "POST /anthropic/v1/messages"; do
  # shellcheck disable=SC2086 # split "METHOD PATH"
  expect_route_denied "workspace key" "$default_workspace_key" $route
done

# A key the tool didn't create must be invisible to it and untouched.
request POST /key/generate "$master_key" '{"key_alias": "someone-else", "metadata": {"hermes_agent": "default"}}' >/dev/null
unmanaged_key="$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["key"])' "$TEST_WORK/body")"
expect "keys without the managed_by marker are ignored" "1" "$(agent_field default keys)"

reader_key="$(agent_key default)"
writer_key="$(agent_key writer)"
nobody_key="$(agent_key nobody)"

# Agent keys may call /key/info (github-token reads grants with it), but only for their own keys:
# each agent has its own user_id.
expect "agent key can read its own key info" "200" "$(request GET /key/info "$writer_key")"
expect "agent key can't read another agent's key info" "403" \
  "$(request GET "/key/info?key=$(printf '%s' "$reader_key" | shasum -a 256 | cut -d' ' -f1)" "$writer_key")"
expect "agent key can't read a non-agent key's info" "403" \
  "$(request GET "/key/info?key=$(printf '%s' "$unmanaged_key" | shasum -a 256 | cut -d' ' -f1)" "$writer_key")"
for agent in reader writer nobody; do
  key_var="${agent}_key"
  key="${!key_var}"
  for route in "POST /key/generate" "POST /key/update" "GET /key/list" "POST /model/new" \
    "GET /v1/mcp/server" "POST /v1/mcp/server" "POST /anthropic/v1/messages" "POST /v1/messages" \
    "POST /v1/responses" "POST /v1/embeddings" "POST /v1/systemone" "POST /v1/decisions"; do
    # shellcheck disable=SC2086 # split "METHOD PATH"
    expect_route_denied "$agent" "$key" $route
  done
done
expect "agent key lists only the agent models" "auto balanced fast strong" \
  "$(request GET /v1/models "$reader_key" >/dev/null; python3 -c 'import json, sys; print(" ".join(sorted(m["id"] for m in json.load(open(sys.argv[1]))["data"])))' "$TEST_WORK/body")"
status="$(request POST /v1/chat/completions "$reader_key" '{"model": "classifier-mock", "messages": [{"role": "user", "content": "hi"}]}')"
if [ "$status" = 200 ]; then
  fail "agent key can't use models outside the agent list (got HTTP 200)"
else
  pass "agent key can't use models outside the agent list (HTTP $status)"
fi

request GET /v1/mcp/server "$master_key" >/dev/null
atlassian_read_id="$(python3 -c 'import json, sys; print(next(s["server_id"] for s in json.load(open(sys.argv[1])) if s["server_name"] == "atlassian_read"))' "$TEST_WORK/body")"
request GET /v1/mcp/server "$master_key" >/dev/null
atlassian_jira_write_id="$(python3 -c 'import json, sys; print(next(s["server_id"] for s in json.load(open(sys.argv[1])) if s["server_name"] == "atlassian_jira_write"))' "$TEST_WORK/body")"
atlassian_confluence_write_id="$(python3 -c 'import json, sys; print(next(s["server_id"] for s in json.load(open(sys.argv[1])) if s["server_name"] == "atlassian_confluence_write"))' "$TEST_WORK/body")"
expect "reader -> atlassian_read uses the read account" "read" "$(atlassian_call "$reader_key" "$atlassian_read_id")"
expect "reader -> atlassian_jira_write denied" "denied" "$(atlassian_call "$reader_key" "$atlassian_jira_write_id")"
expect "writer -> atlassian_jira_write uses the Jira write account" "jira-write" "$(atlassian_call "$writer_key" "$atlassian_jira_write_id")"
expect "writer -> atlassian_read denied" "denied" "$(atlassian_call "$writer_key" "$atlassian_read_id")"
expect "writer -> atlassian_confluence_write denied" "denied" "$(atlassian_call "$writer_key" "$atlassian_confluence_write_id")"
expect "nobody -> atlassian_read denied" "denied" "$(atlassian_call "$nobody_key" "$atlassian_read_id")"
expect "nobody -> atlassian_jira_write denied" "denied" "$(atlassian_call "$nobody_key" "$atlassian_jira_write_id")"

# Each server allows only its level's tools, refused at LiteLLM so the call never reaches upstream.
# reader has atlassian_read; writer has atlassian_jira_write.
for check in "reader atlassian_read jira_add_comment" "reader atlassian_read confluence_update_page" \
  "writer atlassian_jira_write confluence_update_page" "writer atlassian_jira_write jira_delete_issue"; do
  set -- $check
  key_var="${1}_key" server_var="${2}_id"
  before="$(fake_atlassian_calls "$3")"
  result="$(atlassian_call "${!key_var}" "${!server_var}" "$3")"
  case "$result" in
    error*) expect "$1 -> $2 can't call $3" "$before" "$(fake_atlassian_calls "$3")" ;;
    *) fail "$1 -> $2 can't call $3 (got: $result)" ;;
  esac
done
expect "writer -> atlassian_jira_write can call jira_add_comment" "jira-write" \
  "$(atlassian_call "$writer_key" "$atlassian_jira_write_id" jira_add_comment)"

# The real mcp-atlassian container (see tests/mcp_atlassian_checks.py).
compose exec -T litellm python3 /tests/mcp_atlassian_checks.py /app/config.yaml > "$TEST_WORK/mcp-atlassian" 2>&1
mcp_atlassian_check() { sed -n "s/^$1: //p" "$TEST_WORK/mcp-atlassian"; }
expect "mcp-atlassian serves exactly the tools the atlassian_* servers allow" "match" "$(mcp_atlassian_check tools)"
expect "mcp-atlassian marks exactly atlassian_read's tools read-only" "ok" "$(mcp_atlassian_check read-only)"
expect "mcp-atlassian refuses requests without a key" "401" "$(mcp_atlassian_check no-key)"

# onyx_search serves its pinned tool in place of Onyx's (tests/fake_onyx.py upstream) and refuses
# the parameters it hides before they reach Onyx.
expect_ok "agent edit nobody onyx_search" admin agent edit nobody --mcp onyx_search
compose exec -T litellm python3 /tests/onyx_gateway_checks.py /app/config.yaml "$nobody_key" > "$TEST_WORK/onyx-gateway" 2>&1
onyx_gateway_check() { sed -n "s/^$1: //p" "$TEST_WORK/onyx-gateway"; }
expect "onyx_search serves the pinned description" "pinned" "$(onyx_gateway_check description)"
expect "onyx_search serves only the pinned parameters" "query skip_query_expansion source_types time_cutoff" \
  "$(onyx_gateway_check params)"
expect "onyx_search passes the pinned parameters through" \
  '{"query": "how do I configure O3?", "skip_query_expansion": true, "source_types": ["web"], "time_cutoff": "2026-01-01T00:00:00Z"}' \
  "$(onyx_gateway_check call)"
case "$(onyx_gateway_check hidden)" in
  "error: "*"['agent'] are not allowed"*) pass "onyx_search refuses a hidden parameter" ;;
  *) fail "onyx_search refuses a hidden parameter (got: $(onyx_gateway_check hidden))" ;;
esac
expect "a refused call never reaches Onyx" "1" "$(log_count_fixed fake-onyx "onyx call args=")"
expect_ok "agent edit nobody no servers" admin agent edit nobody --no-mcp

# The pinned parameters against the real Onyx's (see tests/onyx_tool_checks.py).
admin_source_types="$(admin_sh "python -c 'from hermes_admin.onyx import SOURCE_TYPES; print(*SOURCE_TYPES)'")"
# shellcheck disable=SC2086 # one argument per source type
compose run --rm --no-deps -T --entrypoint python onyx-mcp /tests/onyx_tool_checks.py $admin_source_types \
  < "$root/litellm/config.yaml" > "$TEST_WORK/onyx-tool" 2>&1
onyx_tool_check() { sed -n "s/^$1: //p" "$TEST_WORK/onyx-tool"; }
expect "Onyx's tool has the pinned parameters, with the same types" "ok" "$(onyx_tool_check params)"
expect "Onyx's tool requires what the pinned one does" "ok" "$(onyx_tool_check required)"
expect "pinned source_types are admin's source types, all Onyx sources" "ok" "$(onyx_tool_check source-types)"

expect_ok "agent edit writer both servers" admin agent edit writer --mcp atlassian_read,atlassian_jira_write
expect "agent edit takes effect without a new key" "read" "$(atlassian_call "$writer_key" "$atlassian_read_id")"
expect_ok "agent edit writer no servers" admin agent edit writer --no-mcp
expect "--no-mcp removes access" "denied" "$(atlassian_call "$writer_key" "$atlassian_jira_write_id")"
expect_ok "agent edit writer atlassian_confluence_write" admin agent edit writer --mcp atlassian_confluence_write
expect "writer -> atlassian_confluence_write uses the Confluence write account" "confluence-write" \
  "$(atlassian_call "$writer_key" "$atlassian_confluence_write_id" confluence_update_page)"
expect "writer -> atlassian_jira_write denied after regrant" "denied" "$(atlassian_call "$writer_key" "$atlassian_jira_write_id")"
expect_ok "agent edit writer back to atlassian_jira_write" admin agent edit writer --mcp atlassian_jira_write
expect "restored grant works" "jira-write" "$(atlassian_call "$writer_key" "$atlassian_jira_write_id")"
expect_ok "agent edit writer github_test_write" admin agent edit writer --github github_test_write
expect "GitHub grant changes only GitHub levels" "github_test_write atlassian_jira_write" \
  "$(agent_field writer github_levels) $(agent_field writer mcp_servers)"
expect_refused "agent edit needs something to change" admin agent edit writer
expect_ok "agent edit writer a \$75 budget" admin agent edit writer --budget 75
expect "agent edit changes the budget" "75.0" "$(agent_field writer budget)"
expect "budget grant leaves access unchanged" "github_test_write atlassian_jira_write" \
  "$(agent_field writer github_levels) $(agent_field writer mcp_servers)"
expect_refused "agent edit refuses a zero budget" admin agent edit writer --budget 0
# Agents from before budgets have a key but no LiteLLM user; their next grant adds one.
request POST /key/generate "$master_key" '{"user_id": "hermes-agent-legacy",
  "metadata": {"managed_by": "hermes-admin", "hermes_agent": "legacy", "github_levels": []}}' >/dev/null
expect "an agent without a LiteLLM user has no budget" "None" "$(agent_field legacy budget)"
expect_ok "agent edit legacy without a budget" admin agent edit legacy --no-mcp
expect "agent edit gives an agent without a budget the default" "1000.0" "$(agent_field legacy budget)"
expect_ok "agent delete legacy --purge" admin agent delete legacy --purge --yes

expect_ok "agent edit nobody github_read" admin agent edit nobody --github github_read
old_nobody_workspace_key="$(workspace_key nobody)"
old_nobody_ssh_key="$(admin_sh 'cat /agents/nobody/ssh/id_ed25519' | shasum -a 256)"
# Agents created before admin wrote the workspace host to .env get it from rotate.
admin_sh 'grep -v ^TERMINAL_SSH_HOST= /agents/nobody/.env > /agents/nobody/.env.new && cat /agents/nobody/.env.new > /agents/nobody/.env && rm /agents/nobody/.env.new'
expect_ok "agent board nobody" admin agent board nobody
if compose run --rm -T --entrypoint python admin /tests/admin_rotate_checks.py nobody; then
  pass "a rotate that fails at the board page puts back the keys it replaced"
else
  fail "a rotate that fails at the board page puts back the keys it replaced (see output above)"
fi
old_nobody_board_key="$(board_key nobody)"
expect_refused "agent rotate needs confirmation without --yes" admin agent rotate nobody </dev/null
expect "agent rotate without confirmation keeps the key" "$nobody_key" "$(agent_key nobody)"
expect_ok "agent rotate nobody" admin agent rotate nobody --yes
expect "agent rotate writes the workspace host to .env" "TERMINAL_SSH_HOST=workspace-nobody" \
  "$(admin_sh 'grep ^TERMINAL_SSH_HOST= /agents/nobody/.env')"
expect "agent rotate revokes the old workspace key and leaves one" "401 1" \
  "$(request GET /key/info "$old_nobody_workspace_key") $(agent_field nobody workspace_keys)"
expect "agent rotate issues a new workspace key and SSH key" "new new" \
  "$([ "$(workspace_key nobody)" != "$old_nobody_workspace_key" ] && echo new || echo same) $(
    [ "$(admin_sh 'cat /agents/nobody/ssh/id_ed25519' | shasum -a 256)" != "$old_nobody_ssh_key" ] && echo new || echo same)"
new_nobody_key="$(agent_key nobody)"
expect "agent rotate revokes the old key" "401" "$(request GET /v1/models "$nobody_key")"
expect "rotate's new key works" "200" "$(request GET /v1/models "$new_nobody_key")"
expect "agent rotate leaves one key" "1" "$(agent_field nobody keys)"
expect "agent rotate keeps GitHub grants" "github_read" "$(agent_field nobody github_levels)"
expect "agent rotate replaces the board page key in its .env, revoking the old one" "401 1 new" \
  "$(request GET /v1/models "$old_nobody_board_key") $(agent_field nobody board_keys) $(
    [ -n "$(board_key nobody)" ] && [ "$(board_key nobody)" != "$old_nobody_board_key" ] && echo new || echo same)"
new_nobody_board_key="$(board_key nobody)"

# The budget is on the agent's LiteLLM user, so rotating keys can't reset spend. LiteLLM answers
# 422 once spend reaches it.
expect_ok "agent edit nobody a tiny budget" admin agent edit nobody --budget 0.000001
expect "an agent under budget is answered" "200" \
  "$(request POST /v1/chat/completions "$new_nobody_key" '{"model": "fast", "messages": [{"role": "user", "content": "hi"}]}')"
for _ in $(seq 1 30); do
  status="$(request POST /v1/chat/completions "$new_nobody_key" '{"model": "fast", "messages": [{"role": "user", "content": "hi"}]}')"
  [ "$status" = "422" ] && break
  sleep 2
done
expect "an agent over budget is refused" "422 budget_exceeded" \
  "$status $(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["error"]["type"])' "$TEST_WORK/body" 2>/dev/null)"
expect_ok "agent rotate nobody over budget" admin agent rotate nobody --yes
over_budget_key="$(agent_key nobody)"
expect "agent rotate doesn't reset spend" "422" \
  "$(request POST /v1/chat/completions "$over_budget_key" '{"model": "fast", "messages": [{"role": "user", "content": "hi"}]}')"
expect_ok "raise nobody's budget" admin agent edit nobody --budget 1000
expect "raising the budget takes effect immediately" "200" \
  "$(request POST /v1/chat/completions "$over_budget_key" '{"model": "fast", "messages": [{"role": "user", "content": "hi"}]}')"
new_nobody_key="$over_budget_key"

expect_ok "agent slack updates one setting from stdin" admin_stdin 'SLACK_ALLOWED_USERS=U2\n' agent slack default --from-stdin
expect "agent slack keeps the other settings" "SLACK_ALLOWED_USERS=U2 SLACK_BOT_TOKEN=xoxb-test" \
  "$(admin_sh 'grep -E "^SLACK_(ALLOWED_USERS|BOT_TOKEN)=" /agents/default/.env | sort | tr "\n" " "' | sed 's/ $//')"
expect "agent slack keeps the agent's key" "$reader_key" "$(agent_key default)"

# Board pages: their chat's key may only use `fast`, chat, and read-only MCP servers, on its own budget.
expect_refused "agent board refuses a write MCP server" admin agent board default --mcp atlassian_jira_write
expect_refused "agent board refuses an unknown agent" admin agent board typo
expect_refused "agent board refuses --revoke with other changes" admin agent board default --revoke --budget 5 --yes
expect "a refused agent board changes nothing" "0" "$(agent_field default board_keys)"
expect_ok "agent board default (atlassian_read)" admin agent board default --mcp atlassian_read
board_key_default="$(board_key default)"
expect "board page .env: mode 600, owned by the Hermes user, holding only its LiteLLM and API server keys" \
  "600 10000 API_SERVER_KEY LITELLM_API_KEY" \
  "$(admin_sh 'stat -c "%a %u" /boards/default/.env; cut -d= -f1 /boards/default/.env | sort' | tr '\n' ' ' | sed 's/ $//')"
expect "board page home, its proxy's key, and the agent's board directory are the Hermes user's" \
  "755 10000 700 10000 600 10000 755 10000" \
  "$(admin_sh 'stat -c "%a %u" /boards/default /boards/default/web /boards/default/web/api-server-key /agents/default/kanban-shared' |
    tr '\n' ' ' | sed 's/ $//')"
expect "the proxy's API server key is the page's" "same" \
  "$(admin_sh '[ "$(cat /boards/default/web/api-server-key)" = "$(sed -n "s/^API_SERVER_KEY=//p" /boards/default/.env)" ] && echo same || echo different')"
expect "board page key: one, not the agent's, granted atlassian_read" "1 different atlassian_read True" \
  "$(agent_field default board_keys) $([ -n "$board_key_default" ] && [ "$board_key_default" != "$reader_key" ] && echo different || echo same) $(agent_field default board_mcp_servers) $(agent_field default has_board_page)"
expect "board page budget: the default, on its own LiteLLM user, apart from the agent's" "50.0 1mo 1000.0" \
  "$(request GET /user/info?user_id=hermes-board-default "$master_key" >/dev/null
     python3 -c 'import json, sys; u = json.load(open(sys.argv[1]))["user_info"]; print(u["max_budget"], u["budget_duration"])' \
     "$TEST_WORK/body") $(agent_field default budget)"
expect "board page key lists only fast" "fast" \
  "$(request GET /v1/models "$board_key_default" >/dev/null; python3 -c 'import json, sys; print(" ".join(sorted(m["id"] for m in json.load(open(sys.argv[1]))["data"])))' "$TEST_WORK/body")"
expect "board page key can use fast" "200" \
  "$(request POST /v1/chat/completions "$board_key_default" '{"model": "fast", "messages": [{"role": "user", "content": "hi"}]}')"
for model in auto balanced strong; do
  status="$(request POST /v1/chat/completions "$board_key_default" "{\"model\": \"$model\", \"messages\": [{\"role\": \"user\", \"content\": \"hi\"}]}")"
  if [ "$status" = 200 ]; then fail "board page key can't use $model (got HTTP 200)"; else pass "board page key can't use $model (HTTP $status)"; fi
done
for route in "GET /key/info" "POST /key/generate" "POST /key/update" "GET /v1/mcp/server" "POST /anthropic/v1/messages" \
  "POST /v1/messages" "POST /v1/responses" "POST /v1/embeddings"; do
  # shellcheck disable=SC2086 # split "METHOD PATH"
  expect_route_denied "board page key" "$board_key_default" $route
done
expect "board page key -> atlassian_read uses the read account" "read" "$(atlassian_call "$board_key_default" "$atlassian_read_id")"
expect "board page key -> atlassian_jira_write denied" "denied" "$(atlassian_call "$board_key_default" "$atlassian_jira_write_id")"
expect "board page key -> atlassian_read can't call a write tool" "error" \
  "$(atlassian_call "$board_key_default" "$atlassian_read_id" jira_add_comment | cut -d' ' -f1)"
expect_ok "agent board changes the page's servers and budget" admin agent board default --mcp atlassian_read,onyx_search --budget 20
expect "agent board changes take effect without a new key" "$board_key_default 20.0 atlassian_read,onyx_search" \
  "$(board_key default) $(agent_field default board_budget) $(agent_field default board_mcp_servers)"
expect "agent board leaves the agent's grants and budget unchanged" "atlassian_read 1000.0" \
  "$(agent_field default mcp_servers) $(agent_field default budget)"
expect_ok "agent board writer (no MCP servers)" admin agent board writer
writer_board_key="$(board_key writer)"
expect "a board page with no MCP servers is denied atlassian_read" "denied" "$(atlassian_call "$writer_board_key" "$atlassian_read_id")"
expect_refused "agent board --revoke needs confirmation without --yes" admin agent board writer --revoke </dev/null
expect_ok "agent board writer --revoke" admin agent board writer --revoke --yes
expect "agent board --revoke revokes the key and removes both keys from the page, keeping the budget" "401 0 False  50.0" \
  "$(request GET /v1/models "$writer_board_key") $(agent_field writer board_keys) $(agent_field writer has_board_page) $(
    admin_sh 'cat /boards/writer/.env /boards/writer/web/api-server-key 2>/dev/null') $(agent_field writer board_budget)"
webhook_secret="$(admin agent webhook default --yes | grep -E -x '[0-9a-f]{64}' || true)"
expect "agent webhook prints a 64-character hex secret" "64" "$(printf '%s' "$webhook_secret" | wc -c | tr -d ' ')"
expect "agent webhook writes the same secret to .env" "$webhook_secret" \
  "$(admin_sh "sed -n 's/^WEBHOOK_SECRET=//p' /agents/default/.env")"
expect_refused "agent webhook asks before replacing a secret" admin agent webhook default </dev/null
expect "a refused replacement keeps the secret" "$webhook_secret" \
  "$(admin_sh "sed -n 's/^WEBHOOK_SECRET=//p' /agents/default/.env")"
new_webhook_secret="$(admin agent webhook default --yes | grep -E -x '[0-9a-f]{64}' || true)"
expect "agent webhook --yes replaces the secret" "different" \
  "$([ -n "$new_webhook_secret" ] && [ "$new_webhook_secret" != "$webhook_secret" ] && echo different || echo same)"
expect "the replacement is in .env" "$new_webhook_secret" "$(admin_sh "sed -n 's/^WEBHOOK_SECRET=//p' /agents/default/.env")"
expect "agent webhook keeps the other settings and the agent's key" "$reader_key" "$(agent_key default)"

expect_refused "agent delete needs confirmation without --yes" admin agent delete nobody </dev/null
expect_refused "agent delete refuses an answer other than y" admin_stdin 'n\n' agent delete nobody
# Without a TTY (bin/admin passes -T when output is redirected), the answer still comes from stdin.
expect_ok "agent delete nobody (keep data), confirmed on stdin" admin_stdin 'y\n' agent delete nobody
expect "agent delete revokes the key" "401" "$(request GET /v1/models "$new_nobody_key")"
expect "agent delete revokes the board page key and removes it from the page's .env" "401 0 " \
  "$(request GET /v1/models "$new_nobody_board_key") $(agent_field nobody board_keys) $(board_key nobody)"
expect "agent delete keeps the agent's data" "False True" "$(agent_field nobody provisioned) $(agent_field nobody has_data)"
expect "agent delete keeps the agent's budget" "1000.0" "$(agent_field nobody budget)"
expect "agent delete removes secrets from .env" "" "$(admin_sh 'grep -E "^(LITELLM_API_KEY|SLACK_)" /agents/nobody/.env || true')"
expect "agent delete revokes the workspace key and removes the SSH key and workspace configuration" "0 absent absent" \
  "$(agent_field nobody workspace_keys) $(admin_sh 'for p in /agents/nobody/ssh /workspaces/nobody; do
    test -e $p && echo present || echo absent; done' | tr '\n' ' ' | sed 's/ $//')"
expect_ok "agent add re-creates a deleted agent, reusing its data" admin agent add nobody
expect_ok "agent delete nobody --purge" admin agent delete nobody --purge --yes
expect "purge removes the agent's data" "absent" "$(admin_sh 'test -e /agents/nobody && echo present || echo absent')"
expect "purge removes the agent's LiteLLM user" "404" "$(request GET /user/info?user_id=hermes-agent-nobody "$master_key")"
expect "purge removes the board page's home and LiteLLM user" "absent 404" \
  "$(admin_sh 'test -e /boards/nobody && echo present || echo absent') $(request GET /user/info?user_id=hermes-board-nobody "$master_key")"
expect "unmanaged key untouched" "200" "$(request GET /v1/models "$unmanaged_key")"

# `admin agent compose` must match compose.yaml's agent-default block, and its block for a new agent
# must pass the isolation checks.
admin agent compose default > "$TEST_WORK/compose-default.yaml" 2>/dev/null || true
if [ -s "$TEST_WORK/compose-default.yaml" ] &&
  python3 -c 'import sys; sys.exit(open(sys.argv[2]).read() not in open(sys.argv[1]).read())' \
    "$root/compose.yaml" "$TEST_WORK/compose-default.yaml"; then
  pass "agent compose prints the agent-default block in compose.yaml"
else
  fail "agent compose prints the agent-default block in compose.yaml (got: $(cat "$TEST_WORK/compose-default.yaml"))"
fi
admin agent compose default --board > "$TEST_WORK/compose-default-board.yaml" 2>/dev/null || true
if [ -s "$TEST_WORK/compose-default-board.yaml" ] &&
  ! grep -q '^  agent-default:' "$TEST_WORK/compose-default-board.yaml" &&
  python3 -c 'import sys; sys.exit(open(sys.argv[2]).read() not in open(sys.argv[1]).read())' \
    "$TEST_WORK/compose.yaml" "$TEST_WORK/compose-default-board.yaml"; then
  pass "agent compose --board prints only the board page's blocks, as the test stack runs them"
else
  fail "agent compose --board prints only the board page's blocks (got: $(head -n 5 "$TEST_WORK/compose-default-board.yaml"))"
fi
# The block uses compose.yaml's x-hermes-agent anchor, so it goes into a copy of compose.yaml, not
# an override file.
{ admin agent compose extra; admin agent compose extra --board --board-port 9120; } 2>/dev/null \
  > "$TEST_WORK/compose-extra-block.yaml" || true
python3 -c 'import sys; c = open(sys.argv[1]).read(); b = open(sys.argv[2]).read(); print(c.replace("\nnetworks:\n", "\n" + b + "\nnetworks:\n", 1), end="")' \
  "$root/compose.yaml" "$TEST_WORK/compose-extra-block.yaml" > "$TEST_WORK/compose-extra.yaml"
# shellcheck disable=SC2086
if $compose_cmd --profile '*' --project-directory "$TEST_WORK/compose-check" -f "$TEST_WORK/compose-extra.yaml" \
  config --format json 2>/dev/null > "$TEST_WORK/compose-extra.json" &&
  grep -q '"agent-extra"' "$TEST_WORK/compose-extra.json" && grep -q '"kanban-web-extra"' "$TEST_WORK/compose-extra.json" &&
  python3 "$root/tests/compose_isolation.py" < "$TEST_WORK/compose-extra.json" >/dev/null; then
  pass "agent compose output for a new agent and its board page passes the isolation checks"
else
  fail "agent compose output for a new agent and its board page passes the isolation checks"
fi
expect_refused "agent compose refuses an invalid name" admin agent compose Bad_Name
# The tests don't run Onyx, so these pass only if admin refuses before calling it. Only the
# first line is compared: Podman's compose wrapper adds its own line when a command fails.
expect "onyx add refuses a source missing its token" "error: Token (fine-grained, read-only, public repositories) is required" \
  "$(admin_stdin 'repo_owner=openmrs\n' onyx add github github --from-stdin --yes 2>&1 | head -n 1)"
expect "onyx add refuses an unknown setting" "error: unexpected line on stdin for 'space'; expected ['base_url', 'categories', 'discourse_api_key', 'discourse_api_username']" \
  "$(admin_stdin 'space=DEV\n' onyx add discourse talk --from-stdin --yes 2>&1 | head -n 1)"

if compose run --rm -T --entrypoint python admin /tests/admin_tui_checks.py; then
  pass "interactive interface"
else
  fail "interactive interface (see output above)"
fi

echo "== 3. Hermes side tasks use fast"
# Clears check-home from inside: with rootful Docker, Hermes' files there are root-owned on the
# host and cleanup couldn't remove them.
if compose run --rm --no-deps -T -e HERMES_HOME=/check-home -e LITELLM_API_KEY=sk-placeholder \
  -v "$TEST_WORK/check-home:/check-home" -v "$root/tests/hermes_side_tasks.py:/check.py:ro" \
  --entrypoint sh agent-default -c \
  '/opt/hermes/.venv/bin/python /check.py; status=$?; find /check-home -mindepth 1 -delete; exit $status'; then
  pass "all side tasks route to litellm/fast"
else
  fail "side task routing (see output above)"
fi
if compose run --rm --no-deps -T -e HERMES_HOME=/check-home -e LITELLM_API_KEY=sk-placeholder \
  -v "$TEST_WORK/board-check-home:/check-home" -v "$root/tests/hermes_side_tasks.py:/check.py:ro" \
  --entrypoint sh agent-default -c \
  '/opt/hermes/.venv/bin/python /check.py; status=$?; find /check-home -mindepth 1 -delete; exit $status'; then
  pass "all side tasks route to litellm/fast with hermes/board.yaml"
else
  fail "side task routing with hermes/board.yaml (see output above)"
fi

echo "== 4. Classifier chain"
set_jev_mode SIMPLE
expect_auto "Jev SIMPLE routes to fast" "What is the capital of France?" "fast-model-answered" 1
set_jev_mode MEDIUM
expect_auto "Jev MEDIUM routes to balanced" "Explain REST vs gRPC." "balanced-model-answered" 1
set_jev_mode COMPLEX
expect_auto "Jev COMPLEX routes to balanced" "Design a rate limiter." "balanced-model-answered" 1
set_jev_mode REASONING
expect_auto "Jev REASONING routes to strong" "Prove it." "strong-model-answered" 1
expect "Jev received the TypeSafe key on every call" "0" "$(log_count fake-jev "auth_ok=False")"
set_jev_mode fail
# The LLM classifier's call is charged to the agent whose request it routes. Spend logs are
# written asynchronously, so this polls.
classifier_query="select count(*) from \"LiteLLM_SpendLogs\" where model_group = 'classifier-mock'
  and \"user\" = 'hermes-agent-default';"
classifier_calls() {
  printf '%s\n' "$classifier_query" | compose exec -T postgres psql -U litellm -d litellm -At 2>/dev/null || echo 0
}
classifier_before="$(classifier_calls)"
expect_auto "Jev failure falls back to LLM classifier (REASONING -> strong)" "Design a rate limiter." \
  "strong-model-answered" 1
expect "LLM classifier ran after the Jev failure" "1" "$(log_count litellm "jev classifier did not decide")"
classifier_after="$classifier_before"
for _ in $(seq 1 30); do
  classifier_after="$(classifier_calls)"
  [ "${classifier_after:-0}" -gt "${classifier_before:-0}" ] && break
  sleep 3
done
expect "LLM classifier calls are charged to the agent" "1" "$((${classifier_after:-0} - ${classifier_before:-0}))"
expect_no_plugin_errors "classifier chain"

echo "== 5. Hermes end to end"
set_jev_mode MEDIUM
denied_before="$(log_count litellm "not allowed to call this route")"
compose up -d --wait --wait-timeout 180 workspace-default >/dev/null && compose up -d --no-deps agent-default >/dev/null
context=""
for _ in $(seq 1 60); do
  context="$(compose exec -T agent-default sh -c 'cat /opt/data/logs/gateway.log 2>/dev/null' |
    sed -n 's/.*Model context warmed: auto -> \([0-9]*\) tokens.*/\1/p' | tail -n 1 || true)"
  [ -n "$context" ] && break
  sleep 3
done
expect "Hermes context length for auto" "$expected_context" "$context"
chat="$(compose exec -T agent-default hermes chat -q "Explain REST vs gRPC briefly." 2>&1 || true)"
if printf '%s' "$chat" | grep -q "balanced-model-answered"; then
  pass "Hermes chat goes through the auto router"
else
  fail "Hermes chat goes through the auto router (output: $(printf '%s' "$chat" | tail -n 5))"
fi
expect "Hermes session title comes from fast" "fast-model-answered" \
  "$(printf '%s' "$chat" | sed -n 's/^Title:[[:space:]]*//p' | tail -n 1)"
# hermes/config.yaml lists every Atlassian server; the key only grants atlassian_read.
mcp="$(compose exec -T agent-default hermes mcp test atlassian_read 2>&1 || true)"
if printf '%s' "$mcp" | grep -q "jira_get_issue"; then
  pass "Hermes MCP reaches the granted server"
else
  fail "Hermes MCP reaches the granted server (output: $(printf '%s' "$mcp" | tail -n 6))"
fi
mcp="$(compose exec -T agent-default hermes mcp test atlassian_jira_write 2>&1 || true)"
if printf '%s' "$mcp" | grep -q "jira_get_issue"; then
  fail "Hermes MCP can't reach a server it wasn't granted (output: $(printf '%s' "$mcp" | tail -n 6))"
else
  pass "Hermes MCP can't reach a server it wasn't granted"
fi
expect "Hermes user profile memory is off" "false" \
  "$(compose exec -T agent-default hermes config get memory.user_profile_enabled 2>&1 | tr -d '[:space:]')"
expect "Hermes prunes sessions after 30 days" "true 30" \
  "$(compose exec -T agent-default sh -c 'echo $(hermes config get sessions.auto_prune) $(hermes config get sessions.retention_days)' 2>&1)"
# SOUL.md is the repo file, mounted read-only. The test LiteLLM config stores prompts in spend
# logs, written asynchronously, so the prompt check polls.
soul_file="$root/hermes/souls/default.md"
expect "SOUL.md in the agent is hermes/souls/default.md" "$(shasum -a 256 < "$soul_file" | cut -d' ' -f1)" \
  "$(compose exec -T agent-default cat /opt/data/SOUL.md | shasum -a 256 | cut -d' ' -f1)"
expect_refused "agent can't write its SOUL.md" compose exec -T agent-default sh -c 'echo changed >> /opt/data/SOUL.md'
# config.yaml too. Its _config_version must match the image's, or Hermes' startup migration would
# try to rewrite it.
expect "config.yaml in the agent is hermes/config.yaml" "$(shasum -a 256 < "$root/hermes/config.yaml" | cut -d' ' -f1)" \
  "$(compose exec -T agent-default cat /opt/data/config.yaml | shasum -a 256 | cut -d' ' -f1)"
expect_refused "agent can't write its config.yaml" compose exec -T agent-default sh -c 'echo changed >> /opt/data/config.yaml'
expect_refused "agent can't write its .env" compose exec -T agent-default sh -c 'echo X=1 >> /opt/data/.env'
expect_refused "agent can't replace its .env" compose exec -T agent-default sh -c 'rm /opt/data/.env'
expect "hermes/config.yaml's _config_version is the Hermes image's" \
  "$(compose exec -T agent-default /opt/hermes/.venv/bin/python -c \
    'from hermes_cli.config_defaults import DEFAULT_CONFIG; print(DEFAULT_CONFIG["_config_version"])' 2>&1)" \
  "$(sed -n 's/^_config_version: *//p' "$root/hermes/config.yaml")"
expect "Hermes started without a config migration warning" "0" \
  "$(log_count_fixed agent-default "docker_config_migrate.py failed")"
# Hermes' own tools, called as the agent would, all run in the workspace and can't see the agent's
# files.
expect "Hermes' terminal, file tools, and execute_code run in the workspace" \
  "terminal=20000@$(compose exec -T workspace-default hostname) write_file=written agent_file_visible=False execute_code=20000" \
  "$(compose exec -T -u "${HERMES_UID:-10000}" -w /opt/hermes agent-default python - < "$root/tests/hermes_workspace_tools.py" 2>/dev/null |
    tail -n 1)"
expect "Hermes caps runs at 50 model calls, warning at 80%" "50 0.8" \
  "$(compose exec -T agent-default sh -c 'echo $(hermes config get agent.max_turns) $(hermes config get agent.budget_warning_ratio)' 2>&1)"
soul_marker="$(head -c 60 "$soul_file")"
soul_query="select count(*) from \"LiteLLM_SpendLogs\" where model_group = 'auto' and
  position(:'marker' in coalesce(messages::text, '') || coalesce(proxy_server_request::text, '')) > 0;"
soul_prompts=0
for _ in $(seq 1 30); do
  soul_prompts="$(printf '%s\n' "$soul_query" |
    compose exec -T postgres psql -U litellm -d litellm -At -v marker="$soul_marker" 2>/dev/null || echo 0)"
  [ "${soul_prompts:-0}" -gt 0 ] && break
  sleep 3
done
if [ "${soul_prompts:-0}" -gt 0 ]; then
  pass "Hermes sends SOUL.md to the model"
else
  fail "Hermes sends SOUL.md to the model (no auto request containing '$soul_marker')"
fi
expect "Hermes needed no routes outside the agent key's allow-list" "$denied_before" \
  "$(log_count litellm "not allowed to call this route")"
expect_no_plugin_errors "Hermes end to end"

secrets="$(cat "$root/tests/fixtures/litellm.env" "$root/tests/fixtures/master.env" "$root/tests/fixtures/postgres.env" |
  grep -v -E '^(#|$|LLM_MODEL_)' | cut -d= -f2-)"
scan="$(printf '%s\n' "$secrets" | compose exec -T agent-default sh -c '
  env > /tmp/agent-env; checked=0; leaked=0
  while read -r s; do
    checked=$((checked + 1))
    if grep -rqF -- "$s" /tmp/agent-env /opt/data; then leaked=$((leaked + 1)); fi
  done
  rm /tmp/agent-env; echo "$checked $leaked"' || true)"
# Comparing the checked count keeps a failed exec from passing as "nothing leaked".
expect "agent environment and data hold no LiteLLM, master, or Postgres secrets (checked, leaked)" \
  "$(printf '%s\n' "$secrets" | wc -l | tr -d ' ') 0" "$scan"
if compose exec -T agent-default python3 -c 'import socket; socket.create_connection(("postgres", 5432), timeout=3)' \
  >/dev/null 2>&1; then
  fail "agent can't reach Postgres"
else
  pass "agent can't reach Postgres"
fi
# The reviewer's webhook route is in its own managed config only.
if compose exec -T litellm python3 -c 'import socket; socket.create_connection(("agent-default", 8644), timeout=3)' \
  >/dev/null 2>&1; then
  fail "agent-default has no listener on 8644"
else
  pass "agent-default has no listener on 8644"
fi
# admin replaces .env with a new file, which the agent's mount only picks up on restart.
expect_ok "agent slack sets the home channel" admin_stdin 'SLACK_HOME_CHANNEL=C0TEST\n' agent slack default --from-stdin
compose restart agent-default >/dev/null
expect "the agent sees admin's .env changes after a restart" "SLACK_HOME_CHANNEL=C0TEST" \
  "$(compose exec -T agent-default sh -c 'grep "^SLACK_HOME_CHANNEL=" /opt/data/.env' 2>&1)"
compose stop agent-default >/dev/null

echo "== 6. tier_classifier.py internals"
if compose exec -T litellm python3 /tests/tier_classifier_checks.py; then
  pass "tier_classifier.py internals"
else
  fail "tier_classifier.py internals (see output above)"
fi

echo "== 7. Classifier fallbacks (restarts LiteLLM with different settings)"
export TEST_ROUTER_CLASSIFIER_MODEL=classifier-mock-invalid
restart_litellm
set_jev_mode fail
expect_auto "Both classifiers fail: heuristic routes a greeting to fast" "hi" "fast-model-answered" 1
expect "both classifiers reported no decision" "2" "$(log_count litellm "classifier did not decide")"
expect_no_plugin_errors "both classifiers fail"

export TEST_ROUTER_CLASSIFIER_MODEL=auto TEST_ROUTER_CLASSIFIERS=llm
restart_litellm
started="$(date +%s)"
reply="$(ask_auto "$reader_key" "hi")"
elapsed=$(($(date +%s) - started))
expect "Classifier model auto: request still answered" "fast-model-answered" "$reply"
if [ "$elapsed" -lt 5 ]; then
  pass "Classifier model auto: no recursion (${elapsed}s)"
else
  fail "Classifier model auto: no recursion (took ${elapsed}s)"
fi
expect "Classifier model auto: refused with an error" "1" "$(log_count litellm "skipping llm classifier.*is a router")"
expect_no_plugin_errors "classifier model auto"
unset TEST_ROUTER_CLASSIFIER_MODEL TEST_ROUTER_CLASSIFIERS

export TEST_ROUTER_CLASSIFIERS=llm
restart_litellm
set_jev_mode SIMPLE
expect_auto "ROUTER_CLASSIFIERS=llm uses the LLM classifier" "What is the capital of France?" "strong-model-answered" 0
expect_no_plugin_errors "ROUTER_CLASSIFIERS=llm"
unset TEST_ROUTER_CLASSIFIERS

export TEST_TYPESAFE_API_KEY=""
restart_litellm
expect_auto "No TypeSafe key: LLM classifier decides" "What is the capital of France?" "strong-model-answered" 0
expect "No TypeSafe key: Jev skipped with a warning" "1" "$(log_count litellm "skipping jev classifier")"
expect_no_plugin_errors "no TypeSafe key"
unset TEST_TYPESAFE_API_KEY

# A server with an empty credential loads but is unusable, so admin must refuse it. One that's only
# down upstream is granted with a warning.
export TEST_ATLASSIAN_JIRA_WRITE_API_KEY=""
restart_litellm
expect "agent servers marks a server with an empty credential" "atlassian_jira_write  (unusable: check its credential)" \
  "$(admin agent servers 2>&1 | grep atlassian_jira_write)"
expect_refused "agent edit refuses a server with an empty credential" admin agent edit writer --mcp atlassian_read,atlassian_jira_write
expect "a refused grant changes nothing" "atlassian_jira_write" "$(agent_field writer mcp_servers)"
compose stop fake-atlassian >/dev/null
expect_ok "agent edit allows a server that's down upstream" admin agent edit writer --mcp atlassian_read
expect "agent edit warns about a server it couldn't check" "1" \
  "$(grep -c "couldn't check MCP server 'atlassian_read'" "$TEST_WORK/out")"
compose start fake-atlassian >/dev/null
unset TEST_ATLASSIAN_JIRA_WRITE_API_KEY
restart_litellm
expect_ok "agent edit writer back to atlassian_jira_write" admin agent edit writer --mcp atlassian_jira_write

echo "== 8. Prompt-cache markers"
# cache-check-<tier> are unmocked copies of the tier entries, pointed at tests/fake_anthropic.py.
cache_request='{"model": "MODEL", "messages": [{"role": "system", "content": "You are a test."}, {"role": "user", "content": "Hi"}, {"role": "assistant", "content": "Hello"}, {"role": "user", "content": "Again"}]}'
for tier in fast balanced strong; do
  before="$(log_count fake-anthropic "anthropic request")"
  status="$(request POST /v1/chat/completions "$master_key" "${cache_request/MODEL/cache-check-$tier}")"
  expect "$tier request succeeds" "200" "$status"
  log_count fake-anthropic "anthropic request" >/dev/null
  expect "$tier request marks the system prompt and latest message for caching" \
    "system_cached=True last_cached=True" \
    "$(grep "anthropic request" "$TEST_WORK/fake-anthropic.log" | tail -n +$((before + 1)) | sed -E 's/.*(system_cached=[A-Za-z]+ last_cached=[A-Za-z]+).*/\1/')"
done

echo "== 9. GitHub"
compose up -d --wait --wait-timeout 180 workspace-default >/dev/null && compose up -d --no-deps agent-default >/dev/null
# Runs a command in the agent's workspace as Hermes does: SSH from the agent container, as the
# Hermes user, with its key and the pinned host key.
ws() {
  compose exec -T -u "${HERMES_UID:-10000}" agent-default \
    ssh -p 2222 -i /opt/data/ssh/id_ed25519 -o BatchMode=yes -o ConnectTimeout=10 workspace@workspace-default "$1"
}
expect "github-token has credentials for each level" "github_read: configured github_pr: configured github_review: configured github_test_write: configured" \
  "$(compose exec -T github-token python3 -c 'import urllib.request; print(urllib.request.urlopen("http://127.0.0.1:8080/healthz").read().decode())' 2>&1 |
    tr '\n' ' ' | sed 's/ *$//')"
expect "workspace gh is the pinned version" "2.103.3" \
  "$(ws 'gh --version' 2>&1 | sed -n 's/^gh version \([0-9.]*\).*/\1/p')"
expect "workspace gh gets a github_read token" "ghs_test_1" "$(ws 'gh auth token' 2>&1)"
expect "github-token reuses an unexpired token" "ghs_test_1" "$(ws 'gh auth token' 2>&1)"
git_credential() {
  ws "printf 'protocol=https\nhost=github.com\n\n' | ${1:-} git credential fill" 2>&1 | sed -n 's/^password=//p'
}
expect "workspace git gets GitHub credentials through gh" "ghs_test_1" "$(git_credential)"
expect "workspace git gets no credentials for a level it wasn't granted" "" "$(git_credential GH_LEVEL=github_test_write)"
expect "workspace commits are authored and committed as the bot" \
  "$GIT_BOT_NAME <$GIT_BOT_EMAIL> $GIT_BOT_NAME <$GIT_BOT_EMAIL>" \
  "$(ws 'echo $(git var GIT_AUTHOR_IDENT | sed "s/>.*/>/") $(git var GIT_COMMITTER_IDENT | sed "s/>.*/>/")' 2>&1)"
expect "github_read token: valid App JWT, levels.json permissions, no repository limit" "1" \
  "$(log_count_fixed fake-github "mint path_ok=True jwt_ok=True permissions=$(python3 -c 'import json, sys; print(json.dumps(json.load(open(sys.argv[1]))["github_read"]["permissions"], sort_keys=True, separators=(",", ":")))' "$root/github-token/levels.json") repositories=null")"
if ws 'GH_LEVEL=github_test_write gh auth token' >"$TEST_WORK/out" 2>&1; then
  fail "workspace gh refused a level it wasn't granted (got a token)"
else
  expect "workspace gh refused a level it wasn't granted" "1" "$(grep -c "not been granted github_test_write" "$TEST_WORK/out")"
fi

# Requests github-token directly from the agent's network, with any key.
token_request() {
  compose exec -T -e KEY="$1" -e LEVEL="$2" agent-default sh -c '
    url="http://github-token:8080/token/$LEVEL"
    if [ -n "$KEY" ]; then
      curl -s -o /dev/null -w "%{http_code}" -H "Authorization: Bearer $KEY" "$url"
    else
      curl -s -o /dev/null -w "%{http_code}" "$url"
    fi'

}
# github_review is for agent keys only: granted to writer, its agent key gets a token and its
# workspace key doesn't.
expect_ok "agent edit writer github_test_write, github_review" admin agent edit writer --github github_test_write,github_review
expect "a workspace key is refused an agent-only level (403)" "403" "$(token_request "$(workspace_key writer)" github_review)"
expect "an agent key gets an agent-only level" "200" "$(token_request "$writer_key" github_review)"
expect "github_review token: pull_requests write, metadata read, the three repositories" "1" \
  "$(log_count_fixed fake-github 'permissions={"metadata":"read","pull_requests":"write"} repositories=["openmrs-esm-patient-chart","openmrs-esm-patient-management","openmrs-core"]')"
expect "a granted write level gets a token" "200" "$(token_request "$writer_key" github_test_write)"
expect "write token: write permissions, limited to the level's repositories" "1" \
  "$(log_count_fixed fake-github 'permissions={"contents":"write","metadata":"read","pull_requests":"write"} repositories=["openmrs-test-repo"]')"
expect "agent edit changes reach the workspace key" "200" "$(token_request "$(workspace_key writer)" github_test_write)"
expect "a key without the grant is refused (403)" "403" "$(token_request "$writer_key" github_read)"
expect "no key is refused (401)" "401" "$(token_request "" github_read)"
expect "an unknown key is refused (401)" "401" "$(token_request "sk-not-a-key" github_read)"
expect "a revoked key is refused even though it had the grant (401)" "401" "$(token_request "$new_nobody_key" github_read)"
expect "an unknown level is refused (404)" "404" "$(token_request "$reader_key" github_admin)"
expect "github-token asked GitHub for exactly three tokens" "3" "$(log_count fake-github "^mint ")"
# github_review uses github_pr's App, but is its own token, with its own permissions.
expect_ok "agent edit writer adds github_pr" admin agent edit writer --github github_test_write,github_review,github_pr
token_text() {
  compose exec -T -e KEY="$1" -e LEVEL="$2" agent-default sh -c \
    'curl -sf -H "Authorization: Bearer $KEY" "http://github-token:8080/token/$LEVEL"' || true
}
# github-token caches a key's grants for a minute, and the writer key was just used.
pr_token=""
for _ in $(seq 1 25); do
  pr_token="$(token_text "$writer_key" github_pr)"
  [ -n "$pr_token" ] && break
  sleep 3
done
expect "github_pr and github_review tokens are separate, each minted with its own permissions" "different 1 1" \
  "$([ -n "$pr_token" ] && [ "$pr_token" != "$(token_text "$writer_key" github_review)" ] && echo different || echo same) $(
    log_count_fixed fake-github 'permissions={"contents":"write","metadata":"read","pull_requests":"write"} repositories=null') $(
    log_count_fixed fake-github 'permissions={"metadata":"read","pull_requests":"write"} repositories=["openmrs-esm-patient-chart","openmrs-esm-patient-management","openmrs-core"]')"
expect_ok "agent edit writer drops github_pr again" admin agent edit writer --github github_test_write,github_review
# A line of the PEM and a stretch of its base64 form, from the middle where they're unique to
# this key.
github_key_markers="$(sed -n 5p "$TEST_WORK/github-app.pem")
$(printf '%s' "$github_key_base64" | cut -c 400-460)"
expect "agent environment and data hold no GitHub App key (markers, files)" "2 0" \
  "$(printf '%s\n' "$github_key_markers" | compose exec -T agent-default sh -c '
    cat > /tmp/markers; env > /tmp/agent-env
    echo "$(grep -c . /tmp/markers) $(grep -rlF -f /tmp/markers /tmp/agent-env /opt/data | wc -l | tr -d " ")"
    rm /tmp/markers /tmp/agent-env' || echo error)"
expect "workspace environment and files hold no GitHub App key (markers, files)" "2 0" \
  "$(printf '%s\n' "$github_key_markers" | compose exec -T workspace-default sh -c '
    cat > /tmp/markers; env > /tmp/workspace-env
    echo "$(grep -c . /tmp/markers) $(grep -rlF -f /tmp/markers /tmp/workspace-env /config /run /work | wc -l | tr -d " ")"
    rm /tmp/markers /tmp/workspace-env' || echo error)"

echo "== 10. Board page"
# agent-default is running (section 9); default's board page key is from section 2. kanban-web-default
# brings up board-default, in whose network namespace it runs.
# A page whose address is a loopback one runs its dashboard without a login: kanban-web must refuse
# everything then, and not pass on the unprotected dashboard. (Here the address is the only thing
# missing; a page with no OIDC settings at all has no dashboard, so kanban-web refuses everything too.)
# Prints the statuses of a page and the Kanban API through kanban-web, once kanban-web answers.
page_statuses() {
  for _ in $(seq 1 60); do
    statuses="$(compose exec -T fake-oidc /opt/hermes/.venv/bin/python -c '
import urllib.error, urllib.request
statuses = []
for path in ("/", "/api/plugins/kanban/board"):
    try:
        statuses.append(urllib.request.urlopen("http://board-default:8080" + path, timeout=5).status)
    except urllib.error.HTTPError as e:
        statuses.append(e.code)
print(*statuses)' 2>/dev/null || true)"
    [ -n "$statuses" ] && { echo "$statuses"; return; }
    sleep 3
  done
  echo "no answer"
}
compose up -d --wait --wait-timeout 180 fake-oidc fake-openai >/dev/null
TEST_BOARD_URL=http://127.0.0.1:8080 compose up -d --wait --wait-timeout 180 kanban-web-default >/dev/null
# Its dashboard takes a while to start; refusing before that would prove nothing.
for _ in $(seq 1 60); do
  compose exec -T board-default python3 -c \
    'import urllib.request; urllib.request.urlopen("http://127.0.0.1:9119/api/status", timeout=5)' >/dev/null 2>&1 && break
  sleep 3
done
# kanban-web checks the dashboard at most every 30 seconds, so the answer below is about the running one.
sleep 31
expect "a page whose dashboard has no login refuses everything" "503 503" "$(page_statuses)"
compose up -d --wait --wait-timeout 180 --force-recreate board-default kanban-web-default >/dev/null
# From fake-oidc, on boards-egress like a user's proxy: is the page serving yet?
board_ready=no
for _ in $(seq 1 60); do
  if compose exec -T fake-oidc /opt/hermes/.venv/bin/python -c \
    'import urllib.request; urllib.request.urlopen("http://board-default:8080/api/status", timeout=5)' >/dev/null 2>&1; then
    board_ready=yes
    break
  fi
  sleep 3
done
expect "board page serves through kanban-web" "yes" "$board_ready"
expect "only kanban-web's port is reachable: the dashboard and API server listen inside the page only" \
  "reachable unreachable unreachable" \
  "$(compose exec -T fake-oidc sh -c 'for port in 8080 9119 8642; do
    /opt/hermes/.venv/bin/python -c "import socket, sys; socket.create_connection((\"board-default\", int(sys.argv[1])), timeout=3)" \
      $port 2>/dev/null && echo reachable || echo unreachable; done' 2>&1 | tr '\n' ' ' | sed 's/ $//')"
task_title="board page task $$"
compose exec -T fake-oidc /opt/hermes/.venv/bin/python /tests/board_page_checks.py http://board-default:8080 "$task_title" \
  > "$TEST_WORK/board-page" 2>&1 || true
board_check() { sed -n "s|^$1: ||p" "$TEST_WORK/board-page"; }
expect "board page refuses the board without a login" "401" "$(board_check "anonymous /api/plugins/kanban/board")"
for path in /api/env /api/config /api/sessions /api/cron/jobs; do
  expect "kanban-web refuses $path" "404" "$(board_check "anonymous $path")"
done
expect "board page refuses to create a task without a login" "401" "$(board_check "anonymous create")"
expect "board page sends a visitor without a login to log in" "302" "$(board_check "anonymous page")"
expect "the chat page loads, but the chat refuses a visitor without a login" "200 | 401 Log in to the board page first." \
  "$(board_check "anonymous chat page") | $(board_check "anonymous chat")"
expect "a user the provider denies gets no session" "none 401" "$(board_check "denied session") $(board_check "denied board")"
expect "a user the provider logs in reaches the board" "302 / | 200 board-user@example.org | 200" \
  "$(board_check login) | $(board_check me) | $(board_check board)"
board_task="$(board_check task)"
expect "a logged-in user creates and comments on a task" "200  200" "$(board_check create) $(board_check comment)"
board_attachment="$(board_check attachment | cut -d' ' -f2-)"
expect "an attachment uploaded on the page is stored where the agent can read it" "200 present" \
  "$(board_check attachment | cut -d' ' -f1) $(compose exec -T agent-default sh -c "test -f '$board_attachment' && echo present || echo missing" 2>&1)"
expect "the Kanban tab's live updates connect through kanban-web" "connected" "$(board_check "live updates")"
expect "kanban-web refuses the dashboard's terminal chat" "refused 404" "$(board_check "terminal websocket")"
expect "kanban-web refuses the rest of the dashboard to a logged-in user (secrets, settings, sessions, files, cron, profiles, hooks, skills, gateway, Kanban dispatch, reclaim, terminate, import, export, switch)" \
  "$(printf '404 %.0s' $(seq 1 20) | sed 's/ $//')" "$(board_check refused)"
expect "kanban-web refuses dot segments and encoded slashes" "400 400 400 400" "$(board_check "refused paths")"
expect "the board chat answers a logged-in user, with fast through the page's key" "200 fast-model-answered" "$(board_check chat)"
expect "the board chat takes a long conversation that arrives in pieces" "200" "$(board_check "chat in pieces")"
expect "a forged client address doesn't reach the dashboard's audit log" "0" \
  "$(compose exec -T board-default sh -c 'grep -c 203.0.113.99 /opt/data/logs/dashboard-auth.log || true' 2>&1)"
expect "the board chat refuses slash and shell commands" \
  "400 Commands (messages starting with / or !) aren't available here. | 400 Commands (messages starting with / or !) aren't available here." \
  "$(board_check "chat slash command") | $(board_check "chat shell command")"
expect "logging out ends the session, for the board and the chat" "401 401" \
  "$(board_check "after logout") $(board_check "after logout chat")"
case "$board_task" in
  t_*) ;;
  *) sed 's/^/    /' "$TEST_WORK/board-page" >&2 ;;
esac

# Prints the profiles that ran a task, as `hermes kanban runs --json` in service $1 reports them.
task_run_profiles() {
  compose exec -T "$1" hermes kanban runs "$2" --json 2>/dev/null | python3 -c '
import json, sys
data = json.load(sys.stdin)
runs = data.get("runs", []) if isinstance(data, dict) else data
print(" ".join(sorted({run.get("profile") or "?" for run in runs})))' 2>/dev/null || true
}
# Prints fields of a task, as `hermes kanban show --json` in agent-default reports them.
task_fields() {
  compose exec -T agent-default hermes kanban show "$1" --json 2>/dev/null | python3 -c '
import json, sys
data = json.load(sys.stdin)
task = data.get("task", data)
print(*(task.get(field) for field in sys.argv[1:]))' "${@:2}" 2>&1
}
# The agent shares the board, and it, not the page, runs the task.
expect "the agent sees the page's task, assigned to it" "$task_title default" "$(task_fields "$board_task" title assignee)"
compose exec -T agent-default hermes kanban dispatch >/dev/null 2>&1 || true
board_runs=""
for _ in $(seq 1 40); do
  board_runs="$(task_run_profiles agent-default "$board_task")"
  [ -n "$board_runs" ] && break
  sleep 3
done
expect "the agent's dispatcher ran the page's task as the agent" "default" "$board_runs"
expect "the task's scratch directory is under /work/kanban, which the workspace can create too" \
  "/work/kanban/$board_task 1777 700 20000" \
  "$(task_fields "$board_task" workspace_path) $(compose exec -T agent-default stat -c %a /work/kanban) $(
    ws 'stat -c "%a %u" /work/kanban' 2>&1)"
expect "the page sees the agent's run" "default" "$(task_run_profiles board-default "$board_task")"

# Behind an HTTPS proxy on the host, kanban-web passes on X-Forwarded-Proto and the dashboard, which
# trusts loopback, marks cookies Secure (with the __Host- prefix). Prints whether the login's PKCE
# cookie was Secure.
pkce_cookie_script='
import sys, urllib.error, urllib.request
class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None
opener = urllib.request.build_opener(NoRedirect, urllib.request.ProxyHandler({}))
request = urllib.request.Request(sys.argv[1] + "/auth/login?provider=self-hosted",
                                 headers={"Host": "board-default:8080", "X-Forwarded-Proto": sys.argv[2]})
try:
    response = opener.open(request, timeout=30)
except urllib.error.HTTPError as e:
    response = e
cookie = [c for c in response.headers.get_all("Set-Cookie") or [] if c.split("=")[0].endswith("hermes_session_pkce")]
print("secure" if cookie and "secure" in cookie[0].lower() else f"not secure ({response.status})")'
expect "board page cookies are Secure behind an HTTPS proxy on the host, not over plain HTTP" "secure not secure (302)" \
  "$(python3 -c "$pkce_cookie_script" "http://127.0.0.1:$TEST_BOARD_PORT" https 2>&1) $(
    python3 -c "$pkce_cookie_script" "http://127.0.0.1:$TEST_BOARD_PORT" http 2>&1)"

# The board chat's tools (the API server's): Kanban and the granted read-only MCP servers only.
mcp="$(compose exec -T board-default hermes mcp test atlassian_read 2>&1 || true)"
if printf '%s' "$mcp" | grep -q "jira_get_issue"; then
  pass "board page reaches atlassian_read with its key"
else
  fail "board page reaches atlassian_read with its key (output: $(printf '%s' "$mcp" | tail -n 6))"
fi
mcp="$(compose exec -T board-default hermes mcp test atlassian_jira_write 2>&1 || true)"
if printf '%s' "$mcp" | grep -q "jira_add_comment"; then
  fail "board page has no Jira write server (output: $(printf '%s' "$mcp" | tail -n 6))"
else
  pass "board page has no Jira write server"
fi
compose exec -T -u "${HERMES_UID:-10000}" -w /opt/hermes board-default /opt/hermes/.venv/bin/python - \
  < "$root/tests/board_chat_checks.py" > "$TEST_WORK/board-chat" 2>&1 || true
chat_check() { sed -n "s|^$1: ||p" "$TEST_WORK/board-chat"; }
expect "board chat has only the Kanban and granted MCP toolsets" "atlassian_read kanban onyx_search" "$(chat_check toolsets)"
expect "board chat has no command, file, web, delegation, or memory tools" "none" "$(chat_check forbidden)"
expect "board chat has the Kanban tools" "True" "$(chat_check kanban)"
case "$(chat_check terminal)" in
  "tool-result: Tool 'terminal' does not exist"*) pass "board chat refuses terminal" ;;
  *) fail "board chat refuses terminal (got: $(chat_check terminal); $(tail -n 3 "$TEST_WORK/board-chat"))" ;;
esac
case "$(chat_check "tool_call terminal")" in
  *"'terminal' is not available"*) pass "board chat refuses terminal through tool_call" ;;
  *) fail "board chat refuses terminal through tool_call (got: $(chat_check "tool_call terminal"))" ;;
esac
case "$(chat_check kanban_list)" in
  *"$board_task"*) pass "board chat lists the agent's tasks" ;;
  *) fail "board chat lists the agent's tasks (got: $(chat_check kanban_list | cut -c1-200))" ;;
esac

# What the page holds and reaches.
expect "board page config.yaml and SOUL.md are the repository's" \
  "$(cat "$root/hermes/board.yaml" "$root/hermes/souls/board.md" | shasum -a 256 | cut -d' ' -f1)" \
  "$(compose exec -T board-default cat /opt/data/config.yaml /opt/data/SOUL.md | shasum -a 256 | cut -d' ' -f1)"
expect_refused "board page can't write its config.yaml" compose exec -T board-default sh -c 'echo changed >> /opt/data/config.yaml'
expect_refused "board page can't write its SOUL.md" compose exec -T board-default sh -c 'echo changed >> /opt/data/SOUL.md'
expect_refused "board page can't write its .env" compose exec -T board-default sh -c 'echo X=1 >> /opt/data/.env'
expect "board page claims no tasks and runs no dispatcher" "[] false" \
  "$(compose exec -T board-default sh -c 'echo $(hermes config get kanban.dispatch_profiles) $(hermes config get kanban.dispatch_in_gateway)' 2>&1)"
expect "kanban-web runs as the Hermes user on a read-only filesystem" "10000 read-only" \
  "$(compose exec -T kanban-web-default sh -c 'id -u; touch /app/x 2>/dev/null || echo read-only' 2>&1 | tr '\n' ' ' | sed 's/ $//')"
board_markers="$(printf '%s\n' "$reader_key" "$default_workspace_key" xoxb-test xapp-test "$secrets")"
expect "board page environment and files hold no agent, workspace, LiteLLM, master, or Postgres secrets (checked, leaked)" \
  "$(printf '%s\n' "$board_markers" | wc -l | tr -d ' ') 0" \
  "$(printf '%s\n' "$board_markers" | compose exec -T board-default sh -c '
    env > /tmp/board-env; checked=0; leaked=0
    while read -r s; do
      checked=$((checked + 1))
      if grep -rqF -- "$s" /tmp/board-env /opt/data; then leaked=$((leaked + 1)); fi
    done
    rm /tmp/board-env; echo "$checked $leaked"' || true)"
expect "board page reaches LiteLLM, but not Postgres, the workspace, github-token, or mcp-atlassian" \
  "reachable unreachable unreachable unreachable unreachable" \
  "$(compose exec -T board-default sh -c 'for target in litellm:4000 postgres:5432 workspace-default:2222 github-token:8080 mcp-atlassian:9000; do
    python3 -c "import socket, sys; h, p = sys.argv[1].split(\":\"); socket.create_connection((h, int(p)), timeout=3)" \
      $target 2>/dev/null && echo reachable || echo unreachable; done' 2>&1 | tr '\n' ' ' | sed 's/ $//')"
expect "the board page key gets no GitHub token" "401" "$(token_request "$board_key_default" github_read)"
# Even code running in the page's container gets no more than its key allows.
expect "code in the board page container, with its key, gets fast and no other model" "200 403 403 403" \
  "$(compose exec -T -u "${HERMES_UID:-10000}" board-default python3 -c '
import json, urllib.error, urllib.request
key = next(l.split("=", 1)[1].strip() for l in open("/opt/data/.env") if l.startswith("LITELLM_API_KEY="))
statuses = []
for model in ("fast", "auto", "balanced", "strong"):
    body = json.dumps({"model": model, "messages": [{"role": "user", "content": "hi"}]}).encode()
    request = urllib.request.Request("http://litellm:4000/v1/chat/completions", data=body,
                                     headers={"Authorization": f"Bearer {key}", "Content-Type": "application/json"})
    try:
        statuses.append(urllib.request.urlopen(request, timeout=30).status)
    except urllib.error.HTTPError as e:
        statuses.append(e.code)
print(*statuses)' 2>&1)"
compose stop kanban-web-default board-default fake-oidc fake-openai >/dev/null

echo "== 11. Workspaces"
# The github-review plugin is in every agent's image; only the reviewer's config enables it.
expect "agent-default has the github-review plugin in its image, but doesn't load it" "present absent" \
  "$(compose exec -T agent-default sh -c 'test -f /opt/hermes/plugins/github-review/__init__.py && echo present') $(
    compose exec -T -u "${HERMES_UID:-10000}" -w /opt/hermes agent-default python -c '
from hermes_cli.plugins import discover_plugins, get_plugin_manager
discover_plugins()
print("loaded" if any(p.manifest.name == "github-review" and p.enabled for p in get_plugin_manager()._plugins.values())
      else "absent")' 2>/dev/null)"
# Over SSH, as the agent runs commands: Docker's ENV doesn't reach login sessions.
expect "workspace-default opens a page with agent-browser" "Workspace browser check" \
  "$(ws '
    mkdir -p ~/site && echo "<title>Workspace browser check</title>" > ~/site/index.html
    python3 -m http.server 8765 --bind 127.0.0.1 -d ~/site >/dev/null 2>&1 &
    server=$!
    for _ in $(seq 1 20); do
      python3 -c "import socket; socket.create_connection((\"127.0.0.1\", 8765), timeout=1)" 2>/dev/null && break
      sleep 0.5
    done
    agent-browser open http://127.0.0.1:8765/ >/dev/null 2>&1 && agent-browser get title 2>/dev/null
    agent-browser close >/dev/null 2>&1
    kill $server; rm -rf ~/site' 2>/dev/null)"
expect "workspace runs commands as the unprivileged user on a read-only root filesystem" "20000 read-only" \
  "$(ws 'id -u; touch /etc/x 2>/dev/null || echo read-only' 2>&1 | tr '\n' ' ' | sed 's/ $//')"
expect "workspace has each JDK, 21 by default, and Maven and Node" "21.0 1.8 11.0 17.0 21.0 ok" \
  "$(ws 'java -version 2>&1 | head -n 1 | cut -d\" -f2 | cut -d. -f1-2
    for v in 8 11 17 21; do /opt/java/$v/bin/java -version 2>&1 | head -n 1 | cut -d\" -f2 | cut -d. -f1-2; done
    mvn -v >/dev/null && node --version >/dev/null && echo ok' 2>&1 | tr '\n' ' ' | sed 's/ $//')"
expect "workspace clones a branch and a pull request's head" "main pr $(git_test rev-parse pr)" \
  "$(ws 'git clone -q -b main --filter=blob:none git://fake-git:8005/test-repo repo && cd repo && cat marker &&
    git fetch -q origin pull/7/head && git -c advice.detachedHead=false checkout -q FETCH_HEAD && cat marker &&
    git rev-parse HEAD' 2>&1 | tr '\n' ' ' | sed 's/ $//')"
expect "workspace user can't read its configuration or host key" "denied denied" \
  "$(ws 'for f in /config/litellm_key /run/workspace/ssh_host_ed25519_key; do
    cat $f >/dev/null 2>&1 && echo readable || echo denied; done' 2>&1 | tr '\n' ' ' | sed 's/ $//')"
expect "workspace can't reach LiteLLM or Postgres" "unreachable unreachable" \
  "$(ws 'for target in litellm:4000 postgres:5432; do
    python3 -c "import socket, sys; h, p = sys.argv[1].split(\":\"); socket.create_connection((h, int(p)), timeout=3)" \
      $target 2>/dev/null && echo reachable || echo unreachable; done' 2>&1 | tr '\n' ' ' | sed 's/ $//')"
expect "workspace holds none of the agent's secrets" "0" \
  "$(printf '%s\n' "$reader_key" xoxb-test xapp-test | compose exec -T workspace-default sh -c '
    cat > /tmp/markers; env > /tmp/workspace-env
    grep -rlF -f /tmp/markers /tmp/workspace-env /config /run /work | wc -l | tr -d " "
    rm /tmp/markers /tmp/workspace-env' || echo error)"
expect_refused "workspace refuses any other SSH key" compose exec -T -u "${HERMES_UID:-10000}" agent-default sh -c '
  ssh-keygen -q -t ed25519 -N "" -f /tmp/other &&
    ssh -p 2222 -i /tmp/other -o IdentitiesOnly=yes -o BatchMode=yes workspace@workspace-default true
  status=$?; rm -f /tmp/other /tmp/other.pub; exit $status'
expect_refused "workspace refuses root logins" compose exec -T -u "${HERMES_UID:-10000}" agent-default \
  ssh -p 2222 -i /opt/data/ssh/id_ed25519 -o BatchMode=yes root@workspace-default true
# Hermes connects with StrictHostKeyChecking=accept-new, which must still refuse a changed key.
expect_refused "agent refuses a workspace whose host key isn't the pinned one" \
  compose exec -T -u "${HERMES_UID:-10000}" agent-default sh -c '
  ssh-keygen -q -t ed25519 -N "" -f /tmp/fake && echo "[workspace-default]:2222 $(cut -d" " -f1,2 /tmp/fake.pub)" > /tmp/kh &&
    ssh -p 2222 -i /opt/data/ssh/id_ed25519 -o BatchMode=yes -o GlobalKnownHostsFile=/tmp/kh \
      -o StrictHostKeyChecking=accept-new workspace@workspace-default true
  status=$?; rm -f /tmp/fake /tmp/fake.pub /tmp/kh; exit $status'
# Leaves files, a background process, and a cache entry, then lets the idle limit (15 seconds in
# tests/compose.test.yaml) pass with no one logged in. Counts resets only after the login, so a
# reset from earlier logins can't pass for this one.
ws 'echo x > ~/left; echo x > /tmp/left; echo x > /dev/shm/left; touch /cache/m2/kept
  (setsid sleep 600 >/dev/null 2>&1 &)' >/dev/null 2>&1
resets_before="$(log_count_fixed workspace-default "reset after going idle")"
compose stop agent-default >/dev/null
# Waits up to three minutes for a reset after $resets_before, and prints whether one happened. On a
# timeout it prints the workspace's log, which shows its logins.
wait_for_reset() {
  for _ in $(seq 1 60); do
    [ "$(log_count_fixed workspace-default "reset after going idle")" -gt "$resets_before" ] && { echo reset; return; }
    sleep 3
  done
  echo "no reset"
  compose logs -t workspace-default 2>&1 | grep -v "Connection closed by 127" | tail -n 20 | sed 's/^/    /' >&2
}
expect "workspace resets after going idle, despite a leftover process" "reset" "$(wait_for_reset)"
# Prints which of the leftover files still exist, and "leftover-process" if any process of the
# workspace user is still running.
leftovers() {
  compose exec -T workspace-default sh -c '
    for f in /work/home/left /tmp/left /dev/shm/left /cache/m2/kept; do [ -e $f ] && echo $f; done
    grep -l "^Uid:[[:space:]]*20000" /proc/[0-9]*/status 2>/dev/null | sed "s/.*/leftover-process/" | sort -u
    true' | tr '\n' ' ' | sed 's/ $//'
}
expect "a reset leaves no files or processes, only the caches" "/cache/m2/kept" "$(leftovers)"

# With WORKSPACE_KEEP_FILES, a reset still kills processes but keeps /work, also across restarts.
# The recreated workspace's only session lasts milliseconds, shorter than a poll, so this also
# checks that every login counts as use.
export TEST_WORKSPACE_KEEP_FILES=true
compose up -d --wait --wait-timeout 180 --force-recreate --no-deps workspace-default >/dev/null
compose up -d --no-deps agent-default >/dev/null
ws 'echo x > ~/left; echo x > /tmp/left; echo x > /dev/shm/left; touch /cache/m2/kept
  (setsid sleep 600 >/dev/null 2>&1 &)' >/dev/null 2>&1
resets_before="$(log_count_fixed workspace-default "reset after going idle")"
compose stop agent-default >/dev/null
expect "WORKSPACE_KEEP_FILES: workspace resets after going idle" "reset" "$(wait_for_reset)"
expect "WORKSPACE_KEEP_FILES: a reset kills processes but keeps /work" "/work/home/left /cache/m2/kept" \
  "$(leftovers)"
compose restart --no-deps workspace-default >/dev/null
expect "WORKSPACE_KEEP_FILES: /work survives a restart" "/work/home/left /cache/m2/kept" "$(leftovers)"
unset TEST_WORKSPACE_KEEP_FILES

# Files an agent copies from its image can carry that agent's own SELinux label; admin must still
# be able to remove them.
expect_ok "agent delete --purge an agent that has run" admin agent delete default --purge --yes
expect "purge removes all of a run agent's data and its workspace configuration" "absent absent" \
  "$(admin_sh 'for p in /agents/default /workspaces/default; do test -e $p && echo present || echo absent; done' |
    tr '\n' ' ' | sed 's/ $//')"

echo "== 12. Reviewer"
expect_ok "agent add reviewer (github_read, github_review)" admin agent add reviewer --github github_read,github_review
reviewer_secret="$(admin agent webhook reviewer --yes | grep -E -x '[0-9a-f]{64}' || true)"
expect "reviewer's .env holds only its key, the workspace host, and the webhook secret" \
  "LITELLM_API_KEY TERMINAL_SSH_HOST WEBHOOK_SECRET" \
  "$(admin_sh 'cut -d= -f1 /agents/reviewer/.env | sort | tr "\n" " "' | sed 's/ $//')"
expect "reviewer's webhook secret is the one admin printed" "$reviewer_secret" \
  "$(admin_sh "sed -n 's/^WEBHOOK_SECRET=//p' /agents/reviewer/.env")"
if compose up -d --wait --wait-timeout 180 workspace-reviewer >/dev/null &&
  compose up -d --no-deps agent-reviewer >/dev/null; then
  pass "reviewer services start"
else
  fail "reviewer services start"
fi
context=""
for _ in $(seq 1 60); do
  context="$(compose exec -T agent-reviewer sh -c 'cat /opt/data/logs/gateway.log 2>/dev/null' |
    sed -n 's/.*Model context warmed: auto -> \([0-9]*\) tokens.*/\1/p' | tail -n 1 || true)"
  [ -n "$context" ] && break
  sleep 3
done
expect "reviewer gateway starts (auto context length)" "$expected_context" "$context"
expect "reviewer's SOUL.md is hermes/souls/reviewer.md" "$(shasum -a 256 < "$root/hermes/souls/reviewer.md" | cut -d' ' -f1)" \
  "$(compose exec -T agent-reviewer cat /opt/data/SOUL.md | shasum -a 256 | cut -d' ' -f1)"
expect "reviewer's managed config applies over hermes/config.yaml" "150 true 2" \
  "$(compose exec -T agent-reviewer sh -c 'echo $(hermes config get agent.max_turns) $(hermes config get memory.memory_enabled) $(hermes config get kanban.max_in_progress)' 2>&1)"
# skill_view is the agent's own tool.
expect "reviewer's pr-review skill is the github-review plugin's, in the image" \
  "/opt/hermes/plugins/github-review/skills/pr-review" \
  "$(compose exec -T -u "${HERMES_UID:-10000}" -w /opt/hermes agent-reviewer python -c 'import json
from hermes_cli.plugins import discover_plugins
from model_tools import handle_function_call
discover_plugins()
print(json.loads(handle_function_call("skill_view", {"name": "github-review:pr-review"}, task_id="skills-check")).get("skill_dir"))' 2>/dev/null)"
skill_hash="$(shasum -a 256 < "$root/hermes/image/plugins/github-review/skills/pr-review/SKILL.md" | cut -d' ' -f1)"
plugin_hash="$(shasum -a 256 < "$root/hermes/image/plugins/github-review/__init__.py" | cut -d' ' -f1)"
expect "reviewer's image has the repository's github-review plugin and its pr-review skill" "$skill_hash $plugin_hash" \
  "$(compose exec -T agent-reviewer sh -c 'p=/opt/hermes/plugins/github-review; echo $(sha256sum < $p/skills/pr-review/SKILL.md | cut -d" " -f1) $(
    sha256sum < $p/__init__.py | cut -d" " -f1)')"
expect_refused "reviewer can't write its skill" \
  compose exec -T -u "${HERMES_UID:-10000}" agent-reviewer sh -c 'echo x >> /opt/hermes/plugins/github-review/skills/pr-review/SKILL.md'
expect_refused "reviewer can't write its plugin" \
  compose exec -T -u "${HERMES_UID:-10000}" agent-reviewer sh -c 'echo x >> /opt/hermes/plugins/github-review/__init__.py'
# Ending a terminal session copies changed files in the workspace's .hermes back to the agent
# (sync_back), also a skill planted among the agent's own skills there (an accepted risk, see
# README.md). It can't replace the plugin's skill, which the webhook checks below show reviews still
# load.
expect "a pr-review skill planted in the workspace's .hermes/skills, session ended" "planted_in_workspace=yes" \
  "$(compose exec -T -u "${HERMES_UID:-10000}" -w /opt/hermes agent-reviewer python - < "$root/tests/hermes_sync_back.py" 2>/dev/null |
    tail -n 1)"
expect "the planted skill comes back to the reviewer's own skills; the plugin's is unchanged" "present $skill_hash" \
  "$(compose exec -T agent-reviewer sh -c 'echo $(test -e /opt/data/skills/pr-review && echo present || echo absent) $(
    sha256sum < /opt/hermes/plugins/github-review/skills/pr-review/SKILL.md | cut -d" " -f1)')"
# The agent has no healthcheck: it is healthy when it still runs and its webhook listener accepts.
expect "reviewer is still running, with its webhook listener, after sync_back" "running listening" \
  "$(compose ps --format '{{.State}}' agent-reviewer) $(compose exec -T agent-reviewer python3 -c \
    'import socket; socket.create_connection(("127.0.0.1", 8644), timeout=3); print("listening")' 2>/dev/null)"
expect "the plugin's hooks and post_pr_review: tasks from webhook events, one review per commit, a worker's tools" \
  "q1=skipped q1-task=ready:default:github-review:github-review:pr-review:2:7200:True q2=skipped:1 q3=skipped:a-archived,b-ready q8=skipped:a-archived,b-ready q9=skipped:b-ready q10=skipped:0 q11=skipped:0 q12=skipped:a-archived,b-ready q4=skipped:0 q5=skipped:0 q6=passed q7=passed q-other=0 a=posted b=refused b2=refused c=refused d=refused f1=github-422 f2=posted g1=github-422-final g2=refused h1=unknown h2=refused h3=posted h4=refused i1=unsent i2=posted k=posted,refused j-create=blocked j-unblock=blocked j-complete=allowed j-dir-before=absent j-pwd=/work/kanban/<task> j-write=/work/kanban/<task>/j.txt j-dir=present j-bad-dir=blocked j-other=allowed" \
  "$(compose exec -T -u "${HERMES_UID:-10000}" -w /opt/hermes agent-reviewer python - < "$root/tests/hermes_review_tool.py" 2>/dev/null |
    tail -n 1)"
review_token="$(compose exec -T -e KEY="$(agent_key reviewer)" agent-reviewer sh -c \
  'curl -sf -H "Authorization: Bearer $KEY" http://github-token:8080/token/github_review' || true)"
expect "the reviewer's key gets a github_review token" "yes" \
  "$(printf '%s' "$review_token" | grep -Eqx 'ghs_test_[0-9]+' && echo yes || echo "no: '$review_token'")"
expect "review: the task's PR and commit, COMMENT, both comments, a github_review token, whatever the parameters say" "1" \
  "$(log_count fake-github "^review repo=openmrs/openmrs-esm-patient-chart pr=11 commit=$(printf 'a%.0s' $(seq 40)) event=COMMENT comments=2 token=${review_token}\$")"
expect "review is posted again after GitHub's 422 for a line" "2" \
  "$(log_count_fixed fake-github "review repo=openmrs/openmrs-esm-patient-chart pr=14 commit=$(printf '1%.0s' $(seq 40)) event=COMMENT ")"
expect "GitHub's 500 and a non-JSON answer each reach GitHub once, with no retry" "1 1" \
  "$(log_count_fixed fake-github "review repo=openmrs/openmrs-esm-patient-chart pr=15 ") $(log_count_fixed fake-github "review repo=openmrs/openmrs-esm-patient-chart pr=16 ")"
expect "two posts at once for one commit reach GitHub once" "1" "$(log_count_fixed fake-github "review repo=openmrs/openmrs-core pr=18 ")"
expect "refused reviews never reach GitHub" "8" "$(log_count fake-github "^review ")"
expect "posted reviews, and reviews whose outcome is unknown, are recorded, owned by the Hermes user" "7 ${HERMES_UID:-10000}" \
  "$(compose exec -T agent-reviewer sh -c 'd=/opt/data/github-review/posted; echo $(ls $d | wc -l) $(stat -c %u $d)' 2>&1)"

# The webhook route. The tier models now go to fake-anthropic, which logs what the model gets; in a
# review it calls `pwd` in the terminal, then kanban_complete, then answers with plain text.
export TEST_LITELLM_CONFIG=litellm-upstream.yaml
restart_litellm
# Prints a pull_request event: action, draft, author type, repository, PR number, and the head
# commit's repeated character (default c). The PR's title, body, and author carry PR-TEXT-MARKER,
# which must never reach the model.
pr_event() {
  printf '{"action": "%s", "number": %s, "repository": {"full_name": "%s"}, "pull_request": {"number": %s, "draft": %s,
    "user": {"login": "PR-TEXT-MARKER-login", "type": "%s"}, "head": {"sha": "%s"}, "base": {"ref": "main"},
    "html_url": "https://github.com/%s/pull/%s", "title": "PR-TEXT-MARKER title", "body": "PR-TEXT-MARKER body"}}' \
    "$1" "$5" "$4" "$5" "$2" "$3" "$(printf "${6:-c}%.0s" $(seq 40))" "$4" "$5"
}
# Sends an event, signed with the reviewer's secret, from inside the agents network; prints the
# HTTP status and the answer's status and reason.
webhook() {
  printf '%s' "$1" | compose exec -T litellm python3 /tests/webhook_post.py \
    http://agent-reviewer:8644/webhooks/github-pr "$reviewer_secret" pull_request "${@:2}"
}
# Sets what fake-github answers for pull requests (JSON: {"<repo>#<n>": {"state": ..., "sha": ...}}).
# The plugin queues only an open PR's head commit.
github_pulls() {
  compose exec -T litellm python3 -c 'import sys, urllib.request
urllib.request.urlopen(urllib.request.Request("http://fake-github:8004/test/pulls", data=sys.argv[1].encode(),
                                             method="POST"), timeout=10).read()' "$1"
}
# The reviewer's board: one "<idempotency key> <status> <id> <started> <completed>" line per task
# for a pull request (owner/name#number), archived ones too; one "board-error" line if it can't be
# read, so a check that expects no task fails.
board() {
  local out
  out="$(compose exec -T -u "${HERMES_UID:-10000}" -w /opt/hermes agent-reviewer python -c 'import sys
from hermes_cli import kanban_db
from hermes_cli.kanban_db_connect import connect
conn = connect()
for t in kanban_db.list_tasks(conn, tenant=sys.argv[1], include_archived=True):
    print(t.idempotency_key, t.status, t.id, t.started_at, t.completed_at)' "$1" 2>&1)" ||
    { echo "board-error: $(printf '%s' "$out" | tail -n 1)"; return; }
  [ -z "$out" ] || printf '%s\n' "$out"
}
# Waits until every task for the pull requests is done (or 3 minutes have passed).
wait_done() {
  for _ in $(seq 1 60); do
    local waiting=0
    for pull in "$@"; do
      board "$pull" | grep -q ' done ' || waiting=1
    done
    [ "$waiting" -eq 0 ] && return
    sleep 3
  done
}
# Requests that offer post_pr_review are reviews; side tasks offer no tools.
review_requests() {
  log_count fake-anthropic "anthropic request .* tools=[^ ]*post_pr_review"
}
chart=openmrs/openmrs-esm-patient-chart
github_pulls "$(python3 -c 'import json, sys
c = sys.argv[1]
print(json.dumps({f"{c}#{n}": {"state": "open", "sha": h * 40} for n, h in ((26, "c"), (28, "e"), (31, "c"), (32, "c"))}))' "$chart")"
model_before="$(log_count fake-anthropic "anthropic request")"
expect "webhook: a draft PR is ignored" "200 ignored filter" "$(webhook "$(pr_event opened true User "$chart" 21)")"
expect "webhook: a bot's PR is ignored" "200 ignored filter" "$(webhook "$(pr_event opened false Bot "$chart" 22)")"
expect "webhook: an unlisted repository is ignored" "200 ignored filter" \
  "$(webhook "$(pr_event opened false User openmrs/openmrs-module-fhir2 23)")"
expect "webhook: a bad signature is refused" "401" "$(webhook "$(pr_event opened false User "$chart" 25)" --bad-signature)"
expect "webhook: the published port answers on 127.0.0.1" "401" \
  "$(pr_event opened false User "$chart" 25 | python3 "$root/tests/webhook_post.py" \
    "http://127.0.0.1:$TEST_REVIEWER_PORT/webhooks/github-pr" "$reviewer_secret" pull_request --bad-signature)"
expect "webhook: ignored and refused events reach no model and queue nothing" "$model_before 0 0 0" \
  "$(log_count fake-anthropic "anthropic request") $(board "$chart#21" | wc -l | tr -d ' ') $(
    board "$chart#22" | wc -l | tr -d ' ') $(board "$chart#25" | wc -l | tr -d ' ')"
review_before="$(review_requests)"
tool_uses_before="$(log_count fake-anthropic "anthropic tool_use ")"
results_before="$(log_count fake-anthropic "anthropic tool_result ")"
# Every accepted event waits in the route's coalesce window (5 s in the tests), then becomes a task.
expect "webhook: a new PR (opened) is accepted, to queue a review after the coalesce window" "202 coalesced" \
  "$(webhook "$(pr_event opened false User "$chart" 26)")"
wait_done "$chart#26"
task_26="$(board "$chart#26" | awk '{print $3}')"
expect "webhook: one task for the PR's commit, run and finished by a worker" "$chart#26@$(printf 'c%.0s' $(seq 40)) done" \
  "$(board "$chart#26" | awk '{print $1, $2}')"
# The gateway asks GitHub for the PR's head with the github_review token: a failed check would
# still queue the commit, with a warning.
expect "webhook: the gateway checked the PR's head on GitHub before it queued the review" "1 0" \
  "$(log_count_fixed fake-github "pull repo=$chart pr=26") $(compose exec -T agent-reviewer sh -c \
    'cat /opt/data/logs/*.log 2>/dev/null' | grep -c "can't check .*head" || true)"
expect "webhook: the route's own agent run is skipped" "1 0" \
  "$(compose exec -T agent-reviewer sh -c 'cat /opt/data/logs/gateway.log 2>/dev/null' | grep -c "pre_gateway_dispatch skip: .*github-review" || true) $(
    grep -c "did not queue it" "$TEST_WORK/fake-anthropic.log" || true)"
expect "webhook: the review reaches the model three times: before each tool call and after them" "3" \
  "$(($(review_requests) - review_before))"
expect "webhook: the worker's tool calls are pwd in its own directory in the workspace, then kanban_complete" \
  "terminal kanban_complete /work/kanban/$task_26 \"ok\": true" \
  "$(grep -E "anthropic tool_use " "$TEST_WORK/fake-anthropic.log" | sed -n "$((tool_uses_before + 1)),\$s/.*name=//p" | paste -sd ' ' -) $(
    grep -E "anthropic tool_result " "$TEST_WORK/fake-anthropic.log" | sed -n "$((results_before + 1))p" | grep -oE "/work/kanban/[A-Za-z0-9._-]+" | head -n 1) $(
    grep -E "anthropic tool_result " "$TEST_WORK/fake-anthropic.log" | sed -n "$((results_before + 2))p" | grep -oE '"ok": true')"
review_line="$(grep -E "anthropic request .* tools=[^ ]*post_pr_review" "$TEST_WORK/fake-anthropic.log" | tail -n 1 || true)"
# The planted skill is among the reviewer's own skills, which a review lists.
expect "webhook: the model gets the reviewer's SOUL.md, the plugin's pr-review skill, and its own skills, but not the PR's title, body, or author" \
  "soul_marker=True skill_marker=True pr_text_marker=False planted_skill_marker=True" \
  "$(printf '%s' "$review_line" | sed -nE 's/.*(soul_marker=[A-Za-z]+ skill_marker=[A-Za-z]+ pr_text_marker=[A-Za-z]+ planted_skill_marker=[A-Za-z]+).*/\1/p')"
# Exactly the cli toolsets and the Kanban tools (the plugin refuses all but kanban_show, kanban_complete,
# kanban_block, and kanban_heartbeat): no MCP or tool-search tools (tool_search would hide the others
# behind it).
expect "webhook: the review has exactly the terminal, file, memory, skills, github_review, and Kanban tools" \
  "kanban_attach,kanban_attach_url,kanban_attachments,kanban_block,kanban_comment,kanban_complete,kanban_create,kanban_heartbeat,kanban_link,kanban_request_changes,kanban_request_review,kanban_schedule,kanban_show,memory,patch,post_pr_review,process_manage,read_file,search_files,skill_manage,skill_view,skills_list,terminal,write_file" \
  "$(printf '%s' "$review_line" | sed -nE 's/.* tools=([^ ]*).*/\1/p' | tr , '\n' | sort | paste -sd , -)"
# Two new commits to one PR within the window queue one review, for the newer commit.
expect "webhook: new commits (synchronize) are accepted and coalesced" "202 coalesced 202 coalesced" \
  "$(webhook "$(pr_event synchronize false User "$chart" 28 d)") $(webhook "$(pr_event synchronize false User "$chart" 28 e)")"
wait_done "$chart#28"
expect "webhook: two commits in the window queue one review, for the newer commit" "$chart#28@$(printf 'e%.0s' $(seq 40)) done" \
  "$(board "$chart#28" | awk '{print $1, $2}')"
# Two pull requests' reviews run at once (kanban.max_in_progress).
expect "webhook: two PRs are accepted" "202 coalesced 202 coalesced" \
  "$(webhook "$(pr_event opened false User "$chart" 31)") $(webhook "$(pr_event opened false User "$chart" 32)")"
wait_done "$chart#31" "$chart#32"
expect "webhook: the two PRs' reviews run at the same time" "overlap" \
  "$( (board "$chart#31"; board "$chart#32") | awk '{s[NR] = $4; c[NR] = $5} END {
    print (NR == 2 && s[1] <= c[2] && s[2] <= c[1] ? "overlap" : "no overlap: " s[1] "-" c[1] " " s[2] "-" c[2])}')"
unset TEST_LITELLM_CONFIG
restart_litellm
compose stop agent-reviewer workspace-reviewer >/dev/null

echo
if [ "$failures" -eq 0 ]; then
  echo "All checks passed."
else
  echo "$failures check(s) failed."
  exit 1
fi
