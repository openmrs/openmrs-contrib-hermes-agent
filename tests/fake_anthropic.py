"""Stand-in for Anthropic's Messages API, so tests/run.sh can see what LiteLLM sends upstream.

Logs an "anthropic request" line per call saying whether the system prompt and the final message
carry cache_control, the names of the tools offered, and whether the system prompt or messages
contain each of MARKERS. Answers with plain text, so an agent run ends, except in a review (a
request offering post_pr_review): the first request gets a `pwd` terminal call, and the next a
kanban_complete call, which finishes the review's Kanban task. Each call is logged as "anthropic
tool_use", and each result as "anthropic tool_result" with its text. Streams the answer when the
request asks for it.
"""

import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

TEXT = "cache-check-answered"
# Log field: text in hermes/souls/reviewer.md, the github-review plugin's pr-review skill, and the
# skill tests/hermes_sync_back.py plants; and text that must never reach the model, in the title,
# body, and author of tests/run.sh's pull_request events.
MARKERS = {"soul_marker": "REVIEWER-SOUL-MARKER", "skill_marker": "PR-REVIEW-SKILL-MARKER",
           "pr_text_marker": "PR-TEXT-MARKER", "planted_skill_marker": "PLANTED-SKILL-MARKER"}
# A review's tool calls, in order.
REVIEW_CALLS = [("terminal", {"command": "pwd"}), ("kanban_complete", {"summary": "test review"})]


def has_marker(content):
    return isinstance(content, list) and any(isinstance(b, dict) and b.get("cache_control") for b in content)


def tool_results(messages):
    """The text of each tool_result block in the messages."""
    results = []
    for message in messages:
        content = message.get("content") if isinstance(message, dict) else None
        for block in content if isinstance(content, list) else []:
            if isinstance(block, dict) and block.get("type") == "tool_result":
                inner = block.get("content")
                if isinstance(inner, list):
                    inner = "".join(b.get("text", "") for b in inner if isinstance(b, dict))
                results.append(str(inner))
    return results


def succeeded(text):
    try:
        return json.loads(text).get("success") is True
    except (ValueError, AttributeError):
        return False


def sse(event, data):
    return f"event: {event}\ndata: {json.dumps(data)}\n\n".encode()


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        messages = body.get("messages") or [{}]
        prompt = json.dumps([body.get("system"), body.get("messages")])
        tools = ",".join(t.get("name", "") for t in body.get("tools") or [] if isinstance(t, dict))
        markers = " ".join(f"{field}={text in prompt}" for field, text in MARKERS.items())
        print(
            f"anthropic request model={body.get('model')} "
            f"system_cached={has_marker(body.get('system'))} "
            f"last_cached={has_marker(messages[-1].get('content'))} "
            f"stream={bool(body.get('stream'))} tools={tools} {markers}",
            flush=True,
        )
        results = tool_results(body.get("messages") or [])
        if results:
            text = " ".join(results[-1].split())[:300]
            print(f"anthropic tool_result success={succeeded(results[-1])} text={text}", flush=True)
        script = REVIEW_CALLS if "post_pr_review" in tools.split(",") else []
        if len(results) < len(script):
            name, arguments = script[len(results)]
            print(f"anthropic tool_use name={name}", flush=True)
            block = {"type": "tool_use", "id": f"toolu_test_{len(results)}", "name": name, "input": arguments}
            stop_reason = "tool_use"
            start_block = dict(block, input={})
            delta = {"type": "input_json_delta", "partial_json": json.dumps(arguments)}
        else:
            block = {"type": "text", "text": TEXT}
            stop_reason = "end_turn"
            start_block, delta = {"type": "text", "text": ""}, {"type": "text_delta", "text": TEXT}
        message = {
            "id": "msg_test",
            "type": "message",
            "role": "assistant",
            "model": body.get("model"),
            "content": [block],
            "stop_reason": stop_reason,
            "stop_sequence": None,
            "usage": {"input_tokens": 10, "output_tokens": 3},
        }
        self.send_response(200)
        if body.get("stream"):
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            start = dict(message, content=[], stop_reason=None, usage={"input_tokens": 10, "output_tokens": 1})
            for event, data in (
                ("message_start", {"type": "message_start", "message": start}),
                ("content_block_start", {"type": "content_block_start", "index": 0, "content_block": start_block}),
                ("content_block_delta", {"type": "content_block_delta", "index": 0, "delta": delta}),
                ("content_block_stop", {"type": "content_block_stop", "index": 0}),
                ("message_delta", {"type": "message_delta", "delta": {"stop_reason": stop_reason, "stop_sequence": None},
                                   "usage": {"output_tokens": 3}}),
                ("message_stop", {"type": "message_stop"}),
            ):
                self.wfile.write(sse(event, data))
            return
        data = json.dumps(message).encode()
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *args):
        pass


ThreadingHTTPServer(("0.0.0.0", 8003), Handler).serve_forever()
