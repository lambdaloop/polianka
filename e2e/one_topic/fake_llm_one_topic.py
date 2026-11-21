#!/usr/bin/env python3
"""Scripted LLM for e2e/one_topic: test/support/fake_llm.py with a topic script.

  root  user "... E2E-SPAWN ..."  -> hub_spawn worker (task "E2E-ASK ...", jcode, fresh) -> text "root saw spawn"
  child user "... E2E-ASK ..."    -> hub_ask (takeaway "E2E pick one", options yes/no) -> text "asked"
  any   user "... E2E-ANSWER ..." -> text "child got answer E2E-DONE"
anything else falls back to fake_llm.plan. Usage: fake_llm_one_topic.py [port]; prints the port.
"""
import os, sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "../../test/support"))
import fake_llm  # noqa: E402

_base_plan = fake_llm.plan


def _last_tool_name(messages):
    for m in reversed(messages):
        if m.get("role") == "assistant" and m.get("tool_calls"):
            return m["tool_calls"][-1].get("function", {}).get("name")
    return None


def plan(messages):
    latest = messages[-1] if messages else {}
    if latest.get("role") == "tool":
        name = _last_tool_name(messages)
        if name == "hub_spawn":
            return ("text", ["root", "saw", "spawn"], 0)
        if name == "hub_ask":
            return ("text", ["asked"], 0)
    if latest.get("role") == "user":
        t = fake_llm.text_of(latest)
        if "E2E-ANSWER" in t:
            return ("text", ["child", "got", "answer", "E2E-DONE"], 0)
        if "E2E-SPAWN" in t:
            return ("tool", "hub_spawn", {"name": "worker", "task": "E2E-ASK: ask Lili one question with hub_ask.",
                                          "context": "fresh", "harness": "jcode"})
        if "E2E-ASK" in t:
            return ("tool", "hub_ask", {"takeaway": "E2E pick one", "body": "e2e question",
                                        "options": [{"id": "yes", "label": "Yes"}, {"id": "no", "label": "No"}]})
    return _base_plan(messages)


fake_llm.plan = plan

if __name__ == "__main__":
    fake_llm.main()
