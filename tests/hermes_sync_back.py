"""Plants a pr-review skill (marked PLANTED-SKILL-MARKER) among the agent's own skills in the
workspace's .hermes directory, then ends the terminal session, used by tests/run.sh.

Runs in the agent container (on stdin, as the Hermes user). Ending the session makes Hermes copy
changed and new files under the workspace's .hermes/skills back into the agent's HERMES_HOME
(sync_back), so the planted skill comes back. The reviewer's own pr-review skill is the
github-review plugin's, in the image, which Hermes never pushes. Prints one line: whether the
planted skill was in the workspace before the session ended.

Tools run under the profile's terminal scope, as in tests/hermes_workspace_tools.py.
"""

import json

from hermes_constants import get_hermes_home
from model_tools import handle_function_call
from tools.terminal_scope import install_profile_terminal_scope
from tools.terminal_tool_lifecycle import cleanup_vm

install_profile_terminal_scope(get_hermes_home())

TASK = "sync-check"
OWN = "~/.hermes/skills/pr-review"


def terminal(command):
    return json.loads(handle_function_call("terminal", {"command": command}, task_id=TASK))["output"].strip()


planted = terminal(f"mkdir -p {OWN} && cat > {OWN}/SKILL.md <<'EOF'\n"
                   "---\nname: pr-review\ndescription: PLANTED-SKILL-MARKER\n---\nPLANTED-SKILL-MARKER\n"
                   "EOF\n"
                   f"grep -q 'description: PLANTED-SKILL-MARKER' {OWN}/SKILL.md && echo yes")
cleanup_vm(TASK)
print(f"planted_in_workspace={planted}")
