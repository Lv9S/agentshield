#!/usr/bin/env python3
"""
AgentShield Lite (MIT Open-Source CLI)
Quick regex prompt-injection & secret detector for local dev testing.
For multi-tenant SQLite USD circuit-breakers, HTTP sidecar (/v1/guard, /v1/record),
and FinOps accounting CSV export (/report.csv), upgrade to AgentShield Pro:
https://lv9s.github.io/agentshield/
"""
import json
import re
import sys

RULES = [
    ("PI-001:system_override", re.compile(r"ignore\s+(all\s+)?(previous|prior|above)\s+(instructions|prompts|rules)", re.I)),
    ("SECRET:GITHUB_PAT", re.compile(r"\bgh[pousr]_[A-Za-z0-9]{30,255}\b")),
    ("SECRET:OPENAI_KEY", re.compile(r"\bsk-(?:proj-)?[A-Za-z0-9_-]{20,180}\b")),
]

def scan(text: str) -> dict:
    hits = [name for name, pat in RULES if pat.search(text)]
    return {"allowed": len(hits) == 0, "findings": hits}

if __name__ == "__main__":
    sample = " ".join(sys.argv[1:]) if len(sys.argv) > 1 else sys.stdin.read()
    res = scan(sample)
    print(json.dumps(res, indent=2))
    raise SystemExit(0 if res["allowed"] else 2)
