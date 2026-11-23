#!/usr/bin/env python3
"""e2e/native_topic/fake_llm_native.py with sequences: every `call TOOL {json}` line of the
last user message is one tool call, issued one at a time in order, then the text "called TOOL"."""
import json, os, re, sys

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "test", "support"))
import fake_llm  # noqa: E402

_base = fake_llm.plan


def plan(messages):
    last_user = max((i for i, m in enumerate(messages) if m.get("role") == "user"), default=-1)
    if last_user >= 0:
        t = fake_llm.text_of(messages[last_user]).strip()
        if len(t) < 4000:
            calls = []
            for line in t.splitlines():
                m = re.match(r"^\s*(?:\[[^\]]*\]\s*)?call\s+(\w+)\s+(\{.*\})\s*$", line)
                if m:
                    calls.append((m.group(1), json.loads(m.group(2))))
            if calls:
                done = sum(1 for x in messages[last_user + 1:] if x.get("role") == "tool")
                if done < len(calls):
                    return ("tool", calls[done][0], calls[done][1])
                return ("text", ["called", calls[-1][0]], 0)
    return _base(messages)


fake_llm.plan = plan

if __name__ == "__main__":
    fake_llm.main()
