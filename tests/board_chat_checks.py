"""Checks the board chat's tools, used by tests/run.sh.

Runs in the board page container (on stdin, as the Hermes user), with hermes/board.yaml as its config.
Resolves the toolsets of the board chat (the API server's platform, `api_server`) and their tools.
Prints one `name: value` line per check.
"""

from hermes_cli.config import load_config
from hermes_cli.tools_config import _get_platform_tools
from model_tools import get_tool_definitions

# Tools the chat must never have: running commands or code, files, the web, other agents, schedules,
# memory, and skills.
FORBIDDEN = {"terminal", "process_manage", "read_file", "write_file", "patch", "search_files", "execute_code",
             "browser_navigate", "web_search", "web_extract", "delegate_task", "cronjob_manage", "memory",
             "skill_manage", "skill_view", "image_generate", "text_to_speech", "vision_analyze"}

config = load_config()
toolsets = sorted(_get_platform_tools(config, "api_server", include_default_mcp_servers=True))
disabled = config["agent"]["disabled_toolsets"]
tools = {d["function"]["name"] for d in get_tool_definitions(enabled_toolsets=toolsets, disabled_toolsets=disabled,
                                                               quiet_mode=True)}
print(f"toolsets: {' '.join(sorted(toolsets))}")
print(f"forbidden: {' '.join(sorted(tools & FORBIDDEN)) or 'none'}")
print(f"kanban: {'kanban_create' in tools and 'kanban_list' in tools and 'kanban_comment' in tools}")

