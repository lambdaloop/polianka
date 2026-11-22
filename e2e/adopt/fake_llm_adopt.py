#!/usr/bin/env python3
"""Scripted LLM for e2e/adopt: test/support/fake_llm.py with an adopt script.

  root  user "E2E-SPAWN"  -> hub_spawn worker (task "E2E-FIRST ... PINEAPPLE") -> text "root saw spawn"
  child user "E2E-FIRST"  -> text "noted PINEAPPLE"          (turn under the TS host)
  child user "E2E-SECOND" -> text "elixir turn done history [PINEAPPLE]"       (turn under Elixir)
  child user "E2E-THIRD"  -> text "ts turn again"            (turn after the hand-back)
  root  user "E2E-BOSS"   -> text "manager answers [ROOTHIST]" (adopted manager under Elixir; ROOTHIST: saw E2E-SPAWN)
  root  user "E2E-BACK"   -> text "root back [BOSSHIST]"      (TS root after the hand-back; BOSSHIST: saw E2E-BOSS)
Usage: fake_llm_adopt.py [port]; prints the port. FAKE_LLM_LOG logs each request.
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
    if latest.get("role") == "tool" and _last_tool_name(messages) == "hub_spawn":
        return ("text", ["root", "saw", "spawn"], 0)
    if latest.get("role") == "user":
        t = fake_llm.text_of(latest)
        hist = " ".join(fake_llm.text_of(m) for m in messages[:-1])
        seen = ["history"] + [w for w in ("PINEAPPLE", "SECOND") if w in hist and ("E2E-" + w if w == "SECOND" else w) in hist]
        if "E2E-BACK" in t:
            return ("text", ["root", "back"] + (["BOSSHIST"] if "E2E-BOSS" in hist else []), 0)
        if "E2E-BOSS" in t:
            return ("text", ["manager", "answers"] + (["ROOTHIST"] if "E2E-SPAWN" in hist else []), 0)
        if "E2E-THIRD" in t:
            return ("text", ["ts", "turn", "again"] + seen, 0)
        if "E2E-SECOND" in t:
            return ("text", ["elixir", "turn", "done"] + seen, 0)
        if "E2E-FIRST" in t:
            return ("text", ["noted", "PINEAPPLE"], 0)
        if "E2E-SPAWN" in t:
            return ("tool", "hub_spawn", {"name": "worker", "task": "E2E-FIRST: the secret word is PINEAPPLE. Reply noted.",
                                          "context": "fresh", "harness": "jcode"})
    return _base_plan(messages)


fake_llm.plan = plan

if __name__ == "__main__":
    fake_llm.main()
