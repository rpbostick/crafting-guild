"""Reading a builder's run log (runs/<slug>/<name>.jsonl), Claude's stream-json or OpenCode's events; used by audit.py
and bench.py."""
import json


def events(path):
    """Each JSON event of a run log. A line cut off mid-write (a killed run) is skipped."""
    with open(path, errors="replace") as fh:
        for line in fh:
            try:
                event = json.loads(line)
            except ValueError:
                continue
            if isinstance(event, dict):
                yield event


def context_tokens(usage):
    return sum(usage.get(k) or 0 for k in ("input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"))


def step_usage(tokens):
    """An OpenCode step_finish's tokens in the shape of a Claude message's usage."""
    cache = tokens.get("cache") or {}
    return {"input_tokens": tokens.get("input"), "output_tokens": tokens.get("output"),
            "cache_read_input_tokens": cache.get("read"), "cache_creation_input_tokens": cache.get("write")}


def run_metrics(path):
    """Turns, tool calls, context, tokens, cost, minutes and denied calls of one run.

    A message is logged once per content block, each copy with its usage, so context is counted once per message
    id (the last copy's). OpenCode logs one step_finish per model call, and each is one turn. Without a result event
    (a killed run) the totals come from the messages, and cost, minutes and denials are unknown (empty). A token
    class no message carries is empty too, so a measured 0 (the class is present with value 0) stays distinguishable
    from a class the log never recorded. OpenCode writes each call as a top-level record, e.g.
    {"type":"tool_use","timestamp":1792716127784,"sessionID":"ses_e99cae651ffeLnfw9ZJxzMm0rv","part":{"type":"tool","tool":"write","callID":"call_00_s6b61si1fy87srf12jrinsuo","state":{"status":"completed","input":{"filePath":"/tmp/demo/repo/inside.txt","content":"hi"},"output":"Wrote file successfully.","metadata":{"diagnostics":{},"filepath":"/tmp/demo/repo/inside.txt","exists":false,"truncated":false},"title":"inside.txt","time":{"start":1792716127759,"end":1792716127782}},"id":"prt_166353de80012SyK2EWchv7iuF","sessionID":"ses_e99cae651ffeLnfw9ZJxzMm0rv","messageID":"msg_166353892001sy8EdDdXTOWRN8"}}
    Claude's stream-json nests each one in an assistant event's message.content, e.g.
    {"type":"assistant","message":{"id":"m1","content":[{"type":"tool_use","id":"toolu_1","name":"Bash","input":{"command":"ls"}}],"usage":{"input_tokens":10,"output_tokens":5,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}}}
    Each client writes one shape only (OpenCode logs carry no assistant events, Claude logs no top-level tool_use
    record), so counting both cannot double count: a log with events but no call in either shape reads 0, an empty
    log reads empty, so a run that used no tools stays distinguishable from one that recorded nothing."""
    per_message, result, calls, logged = {}, None, 0, False
    for event in events(path):
        logged = True
        if event.get("type") == "assistant":
            message = event.get("message") or {}
            if message.get("usage"):
                per_message[message.get("id") or f"anonymous-{len(per_message)}"] = message["usage"]
            content = message.get("content")
            if isinstance(content, list):
                calls += sum(1 for block in content
                             if isinstance(block, dict) and block.get("type") == "tool_use")
        elif event.get("type") == "step_finish":
            part = event.get("part") or {}
            if part.get("tokens"):
                per_message[part.get("id") or f"anonymous-{len(per_message)}"] = step_usage(part["tokens"])
        elif event.get("type") == "tool_use":
            calls += 1
        elif event.get("type") == "result":
            result = event
    contexts = [context_tokens(u) for u in per_message.values()]
    usages = list(per_message.values())
    measured_output = any("output_tokens" in usage and usage["output_tokens"] is not None for usage in usages)
    measured_cache = any("cache_read_input_tokens" in usage and usage["cache_read_input_tokens"] is not None
                         for usage in usages)
    out = {
        "turns": len(per_message) if per_message else "",
        "peak_context": max(contexts) if contexts else "",
        "mean_context": round(sum(contexts) / len(contexts)) if contexts else "",
        "output_tokens": sum(u.get("output_tokens") or 0 for u in usages) if measured_output else "",
        "cache_reads": (sum(u.get("cache_read_input_tokens") or 0 for u in usages)
                        if measured_cache else ""),
        "cost": "", "minutes": "", "denied": "",
        "calls": calls if logged else "",
    }
    if result is not None:
        usage = result.get("usage") or {}
        if result.get("num_turns") is not None:
            out["turns"] = result["num_turns"]
        if usage.get("output_tokens") is not None:
            out["output_tokens"] = usage["output_tokens"]
        if usage.get("cache_read_input_tokens") is not None:
            out["cache_reads"] = usage["cache_read_input_tokens"]
        if result.get("total_cost_usd") is not None:
            out["cost"] = round(result["total_cost_usd"], 4)
        if result.get("duration_ms") is not None:
            out["minutes"] = round(result["duration_ms"] / 60000, 1)
        out["denied"] = len(result.get("permission_denials") or [])
    return out
