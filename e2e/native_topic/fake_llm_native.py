#!/usr/bin/env python3
"""test/support/fake_llm.py plus one directive for the native topic e2e:

  call TOOL {json}   one tool call TOOL(json), then the text "called TOOL"

The directive may be on any line of a short (< 2000 chars) user message, so a task card
("[polianka task] ...\n\n## Task\ncall hub_ask {...}") can carry it.
"""
import json, os, re, sys

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "test", "support"))
import fake_llm  # noqa: E402

_base = fake_llm.plan


def plan(messages):
    last_user = max((i for i, m in enumerate(messages) if m.get("role") == "user"), default=-1)
    if last_user >= 0:
        t = fake_llm.text_of(messages[last_user]).strip()
        if len(t) < 2000:
            for line in t.splitlines():
                m = re.match(r"^\s*(?:\[[^\]]*\]\s*)?call\s+(\w+)\s+(\{.*\})\s*$", line)
                if m:
                    done = sum(1 for x in messages[last_user + 1:] if x.get("role") == "tool")
                    if done == 0:
                        return ("tool", m.group(1), json.loads(m.group(2)))
                    return ("text", ["called", m.group(1)], 0)
    return _base(messages)


fake_llm.plan = plan

if __name__ == "__main__":
    fake_llm.main()
