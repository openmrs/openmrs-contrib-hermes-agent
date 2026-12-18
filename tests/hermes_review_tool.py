"""Calls the github-review plugin's hooks and its post_pr_review tool the way Hermes does, used by
tests/run.sh.

Runs in agent-reviewer (on stdin, as the Hermes user). Loads the plugin through Hermes' own plugin
discovery, so it also checks that the managed config (/etc/hermes/config.yaml) enables it. Tasks go
to a board of their own (HERMES_KANBAN_DB), which the gateway's dispatcher doesn't sweep, so none of
them runs. Worker cases set HERMES_KANBAN_TASK as the dispatcher does, and start the plugin's
per-worker state afresh. Posts go to tests/fake_github.py, whose log run.sh checks. Prints one
summary line, `<case>=<outcome>` for each case: "posted", "refused", "github-422" (GitHub's message
for a line outside the diff came back), "github-422-final" (a 422 the model must not retry),
"unsent" (GitHub couldn't be reached), "unknown" (the tool can't tell whether GitHub created the
review), "posted-nolabel" (posted, but the unsafe label was refused), or a case's own outcome.

The tool needs the agent's LiteLLM key for github-token and its workspace host, which Hermes reads
from the profile's secret scope; a bare `compose exec` has no scope, so the scope is loaded here from
the agent's .env first, and the terminal scope too.
"""

import contextvars
import json
import os
import subprocess
import tempfile
import threading
import urllib.request
from types import SimpleNamespace

os.environ["HERMES_KANBAN_DB"] = os.path.join(tempfile.mkdtemp(prefix="review-test-"), "kanban.db")

from agent.secret_scope import build_profile_secret_scope, set_secret_scope  # noqa: E402
from hermes_cli import kanban_db  # noqa: E402
from hermes_cli.kanban_db_connect import connect  # noqa: E402
from hermes_cli.plugins import discover_plugins, get_plugin_manager, invoke_hook  # noqa: E402
from hermes_constants import get_hermes_home  # noqa: E402
from model_tools import handle_function_call  # noqa: E402
from tools.terminal_scope import install_profile_terminal_scope, terminal_env  # noqa: E402

set_secret_scope(build_profile_secret_scope(get_hermes_home()), profile_home=str(get_hermes_home()))
install_profile_terminal_scope(get_hermes_home())
discover_plugins()
plugin = next(p.module for p in get_plugin_manager()._plugins.values()
              if p.manifest.name == "github-review" and p.enabled and p.module)

CHART = "openmrs/openmrs-esm-patient-chart"
CORE = "openmrs/openmrs-core"
COMMENTS = [
    {"path": "src/a.ts", "line": 3, "body": "First"},
    {"path": "src/b.ts", "line": 8, "side": "RIGHT", "start_line": 6, "body": "Second"},
]
review = {"body": "Looks fine overall.", "comments": COMMENTS}
outcomes = {}


def payload(repo, pr, sha):
    return {"action": "synchronize", "repository": {"full_name": repo},
            "pull_request": {"number": pr, "head": {"sha": sha}, "base": {"ref": "main"},
                             "html_url": f"https://github.com/{repo}/pull/{pr}"}}


def event(raw, route="github-pr", platform="webhook"):
    """Hermes' pre_gateway_dispatch for an event; "skipped" if a hook dropped it, else "passed"."""
    source = SimpleNamespace(platform=SimpleNamespace(value=platform), chat_name=f"webhook/{route}")
    results = invoke_hook("pre_gateway_dispatch", event=SimpleNamespace(source=source, raw_message=raw),
                          gateway=None, session_store=None)
    return "skipped" if any(isinstance(r, dict) and r.get("action") == "skip" for r in results or []) else "passed"


def tasks(tenant):
    conn = connect()
    try:
        return kanban_db.list_tasks(conn, tenant=tenant, include_archived=True)
    finally:
        conn.close()


def github_pull(repo, pr, sha, state="open"):
    """What fake-github answers for the pull request: its state and head commit."""
    body = json.dumps({f"{repo}#{pr}": {"state": state, "sha": sha}}).encode()
    urllib.request.urlopen(urllib.request.Request("http://fake-github:8004/test/pulls", data=body, method="POST"),
                           timeout=10).read()


def keys(tenant):
    return ",".join(sorted(f"{t.idempotency_key[-1]}-{t.status}" for t in tasks(tenant)))


def queue(repo, pr, sha):
    """A task for the commit, the PR's head, made as the webhook makes it; returns its id."""
    github_pull(repo, pr, sha)
    event(payload(repo, pr, sha))
    return next(t.id for t in tasks(f"{repo}#{pr}") if t.idempotency_key == f"{repo}#{pr}@{sha}")


def worker(task_id, workspace=None):
    """This process becomes the dispatcher's worker for the task, as a fresh process would be."""
    if task_id is None:
        os.environ.pop("HERMES_KANBAN_TASK", None)
    else:
        os.environ["HERMES_KANBAN_TASK"] = task_id
    os.environ["HERMES_KANBAN_WORKSPACE"] = workspace or f"/work/kanban/{task_id}"
    plugin._target = None
    plugin._task_dir_ready = False
    plugin._cwd_set.clear()


def post(args):
    result = json.loads(handle_function_call("post_pr_review", args, task_id="review-test"))
    error = str(result.get("error"))
    if result.get("success"):
        return "posted-nolabel" if "label is not" in str(result.get("warning")) else "posted"
    if "must be part of the diff" in error:
        return "github-422"
    if "refused the review" in error and "Don't retry" in error:
        return "github-422-final"
    if "nothing was sent" in error:
        return "unsent"
    if "may or may not have been posted" in error:
        return "unknown"
    return "refused"


def guard(tool, task="review-test"):
    results = invoke_hook("pre_tool_call", tool_name=tool, args={}, task_id=task, session_id="review-test")
    blocked = [r for r in results or [] if isinstance(r, dict) and r.get("action") == "block"]
    return "blocked" if blocked else "allowed"


def in_workspace(command):
    return subprocess.run(
        ["ssh", "-i", "/opt/data/ssh/id_ed25519", "-p", "2222", "-o", "BatchMode=yes",
         f"workspace@{terminal_env('TERMINAL_SSH_HOST')}", command],
        capture_output=True, text=True, timeout=30, check=False).stdout.strip()


# (q) The webhook's events become tasks, and no agent run.
github_pull(CHART, 50, "a" * 40)
outcomes["q1"] = event(payload(CHART, 50, "a" * 40))
task = tasks(f"{CHART}#50")[0]
outcomes["q1-task"] = ":".join(str(v) for v in (
    task.status, task.assignee, task.created_by, ",".join(task.skills or []), task.max_retries,
    task.max_runtime_seconds, task.idempotency_key == f"{CHART}#50@{'a' * 40}"))
outcomes["q2"] = f"{event(payload(CHART, 50, 'a' * 40))}:{len(tasks(f'{CHART}#50'))}"
github_pull(CHART, 50, "b" * 40)
outcomes["q3"] = event(payload(CHART, 50, "b" * 40)) + ":" + keys(f"{CHART}#50")
# A resent event for the replaced commit changes nothing.
outcomes["q8"] = event(payload(CHART, 50, "a" * 40)) + ":" + keys(f"{CHART}#50")
# Only the PR's head is queued: a resent event for an older commit that was never queued (it was
# coalesced away) doesn't replace the newer one; nor is a closed PR, or one GitHub doesn't have.
github_pull(CHART, 54, "b" * 40)
event(payload(CHART, 54, "b" * 40))
outcomes["q9"] = event(payload(CHART, 54, "a" * 40)) + ":" + keys(f"{CHART}#54")
github_pull(CHART, 55, "a" * 40, state="closed")
outcomes["q10"] = f"{event(payload(CHART, 55, 'a' * 40))}:{len(tasks(f'{CHART}#55'))}"
outcomes["q11"] = f"{event(payload(CHART, 56, 'a' * 40))}:{len(tasks(f'{CHART}#56'))}"
# A newer commit archives a review that runs (its status as the dispatcher sets it).
running = queue(CHART, 58, "a" * 40)
conn = connect()
with conn:
    conn.execute("UPDATE tasks SET status = 'running' WHERE id = ?", (running,))
conn.close()
github_pull(CHART, 58, "b" * 40)
outcomes["q12"] = event(payload(CHART, 58, "b" * 40)) + ":" + keys(f"{CHART}#58")
outcomes["q4"] = f"{event(payload('openmrs/openmrs-module-fhir2', 51, 'a' * 40))}:{len(tasks('openmrs/openmrs-module-fhir2#51'))}"
outcomes["q5"] = f"{event({'repository': {'full_name': CHART}})}:{len(tasks(f'{CHART}#None'))}"
outcomes["q6"] = event(payload(CHART, 52, "a" * 40), route="other")
outcomes["q7"] = event(payload(CHART, 53, "a" * 40), platform="slack")
outcomes["q-other"] = str(len(tasks(f"{CHART}#52")) + len(tasks(f"{CHART}#53")))

# (a) A review posts for its task's PR and commit, whatever the parameters say, as COMMENT.
task_11 = queue(CHART, 11, "a" * 40)
worker(task_11)
outcomes["a"] = post(dict(review, repo=CORE, pr_number=99, commit_id="9" * 40, event="APPROVE"))
# (b) Once per commit: a second call, and the same task run again in a new worker.
outcomes["b"] = post(review)
worker(task_11)
outcomes["b2"] = post(review)
# (c) Only a dispatched worker of the plugin's own task.
worker(None)
outcomes["c"] = post(review)
conn = connect()
foreign = kanban_db.create_task(conn, title="planted", assignee="default", created_by="someone",
                                idempotency_key=f"{CORE}#12@{'c' * 40}")
conn.close()
worker(foreign)
outcomes["d"] = post(review)
# (f) GitHub's 422 for a line outside the diff leaves a retry possible.
worker(queue(CHART, 14, "1" * 40))
outcomes["f1"] = post({"body": "x", "comments": [{"path": "not-in-diff.txt", "line": 1, "body": "y"}]})
outcomes["f2"] = post(review)
# (g) Any other 422: don't retry.
worker(queue(CHART, 30, "2" * 40))
outcomes["g1"] = post(review)
outcomes["g2"] = post(review)
# (h) A 500, and a 200 that isn't JSON: unknown outcomes, recorded as posted.
worker(queue(CHART, 15, "3" * 40))
outcomes["h1"] = post(review)
outcomes["h2"] = post(review)
worker(queue(CHART, 16, "4" * 40))
outcomes["h3"] = post(review)
outcomes["h4"] = post(review)
# (i) GitHub refuses the connection: nothing was sent, so a retry posts.
worker(queue(CHART, 17, "5" * 40))
api = os.environ.get("GITHUB_API_URL")
os.environ["GITHUB_API_URL"] = "http://127.0.0.1:9"
outcomes["i1"] = post(review)
os.environ["GITHUB_API_URL"] = api
outcomes["i2"] = post(review)
# (k) Two calls at once for one commit: one posts. Each thread gets this thread's context (the
# secret scope), as Hermes' tool threads do.
worker(queue(CORE, 18, "6" * 40))
results = []
threads = [threading.Thread(target=contextvars.copy_context().run, args=(lambda: results.append(post(review)),))
           for _ in range(2)]
for t in threads:
    t.start()
for t in threads:
    t.join()
outcomes["k"] = ",".join(sorted(results))
# (l) An unsafe review: the reason goes in the body and the PR gets the label, created the first
# time. Without a reason, or with a non-boolean unsafe, nothing is posted. A refused label still
# leaves the review posted.
unsafe = dict(review, unsafe=True, unsafe_reason="The test setup file starts a shell.")
worker(queue(CHART, 20, "8" * 40))
outcomes["l1"] = post(unsafe)
worker(queue(CHART, 22, "9" * 40))
outcomes["l2"] = post(dict(review, unsafe=True))
outcomes["l3"] = post(dict(review, unsafe="yes", unsafe_reason="x"))
worker(queue(CHART, 21, "e" * 40))
outcomes["l4"] = post(unsafe)
worker(queue(CHART, 23, "f" * 40))
outcomes["l5"] = post(unsafe)

# (j) A worker can only show or finish its own task; its terminal and file tools run in its own
# directory, which the first of them creates in the workspace.
task_19 = queue(CHART, 19, "7" * 40)
worker(task_19)
outcomes["j-create"] = guard("kanban_create")
outcomes["j-unblock"] = guard("kanban_unblock")
outcomes["j-complete"] = guard("kanban_complete")
outcomes["j-dir-before"] = in_workspace(f"test -d /work/kanban/{task_19} && echo present || echo absent")
outcomes["j-pwd"] = json.loads(handle_function_call("terminal", {"command": "pwd"}, task_id="review-j"))["output"].strip() \
    .replace(task_19, "<task>")
outcomes["j-write"] = json.loads(handle_function_call("write_file", {"path": "j.txt", "content": "j"}, task_id="review-j")) \
    .get("resolved_path", "").replace(task_19, "<task>")
outcomes["j-dir"] = in_workspace(f"test -f /work/kanban/{task_19}/j.txt && echo present || echo absent")
worker(task_19, workspace="/work/home/../../etc")
outcomes["j-bad-dir"] = guard("terminal")
worker(None)
outcomes["j-other"] = guard("kanban_create")

print(" ".join(f"{k}={v}" for k, v in outcomes.items()))
