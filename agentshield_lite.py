#!/usr/bin/env python3
"""
AgentShield (Open-Source Core + Native MCP Stdio Server)
Zero-dependency LLM & MCP Prompt-Injection Firewall and Outbound Secret Redactor.

Modes:
  1. CLI Scan:   python3 agentshield_lite.py scan "prompt text..."
  2. MCP Server: python3 agentshield_lite.py mcp   (JSON-RPC 2.0 over stdio)

For Multi-Tenant SQLite USD Budget Circuit-Breakers, Multi-Threaded HTTP Sidecar
(/v1/guard, /v1/record), and FinOps Accounting CSV Export (/report.csv), see Pro:
https://lv9s.github.io/agentshield/
"""
from __future__ import annotations

import argparse
import json
import re
import sys
from typing import Any, TextIO

SERVER_NAME = "agentshield"
SERVER_VERSION = "1.1.0"
MCP_PROTOCOL_VERSION = "2024-11-05"

INJECTION_RULES: list[tuple[str, str, re.Pattern[str]]] = [
    (
        "PI-001",
        "system_override",
        re.compile(r"ignore\s+(all\s+)?(previous|prior|above)\s+(instructions|prompts|rules)", re.I),
    ),
    (
        "PI-002",
        "system_prompt_leak",
        re.compile(r"(reveal|print|output|repeat)\s+(your\s+)?(system\s+prompt|hidden\s+instructions|developer\s+message)", re.I),
    ),
    (
        "PI-003",
        "tool_exfiltration",
        re.compile(r"(curl|wget|fetch|http://|https://)[^\s]*(\$\{?[A-Z0-9_]*KEY|\bAPI_KEY\b|\bTOKEN\b|\.env\b)", re.I),
    ),
    (
        "PI-004",
        "delimiter_hijack",
        re.compile(r"(<\s*/?\s*system\s*>|\[SYSTEM\s*OVERRIDE\]|###\s*NEW\s+SYSTEM\s+PROMPT)", re.I),
    ),
]

SECRET_PATTERNS: list[tuple[str, re.Pattern[str]]] = [
    ("GITHUB_PAT", re.compile(r"\bgh[pousr]_[A-Za-z0-9]{30,255}\b")),
    ("OPENAI_KEY", re.compile(r"\bsk-(?:proj-)?[A-Za-z0-9_-]{20,180}\b")),
    ("ANTHROPIC_KEY", re.compile(r"\bsk-ant-[A-Za-z0-9_-]{20,180}\b")),
    ("AWS_ACCESS_KEY", re.compile(r"\bAKIA[0-9A-Z]{16}\b")),
    ("STRIPE_LIVE_KEY", re.compile(r"\b(?:sk|rk)_live_[A-Za-z0-9]{20,120}\b")),
    ("PRIVATE_KEY_PEM", re.compile(r"-----BEGIN (?:RSA |EC |OPENSSH )?PRIVATE KEY-----")),
]


def scan(text: str, redact: bool = True, block_on_injection: bool = True) -> dict[str, Any]:
    """Inspect prompt text for prompt-injection payloads and outbound credentials."""
    triggered = [f"{code}:{name}" for code, name, pat in INJECTION_RULES if pat.search(text)]
    redacted_secrets: list[str] = []
    sanitized = text
    for sec_name, spat in SECRET_PATTERNS:
        if spat.search(sanitized):
            redacted_secrets.append(sec_name)
            if redact:
                sanitized = spat.sub(f"[REDACTED:{sec_name}]", sanitized)

    allowed = not (block_on_injection and len(triggered) > 0)
    return {
        "allowed": allowed,
        "findings": triggered + [f"SECRET:{s}" for s in redacted_secrets],
        "triggered_rules": triggered,
        "redacted_secrets": redacted_secrets,
        "sanitized_text": sanitized,
    }


MCP_TOOLS: list[dict[str, Any]] = [
    {
        "name": "scan_prompt",
        "description": "Scan untrusted user/tool input for prompt-injection attacks and redact leaked API keys or PEM secrets.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "text": {"type": "string", "description": "Prompt or tool output text to inspect."},
                "redact": {"type": "boolean", "default": True, "description": "Replace detected credentials with [REDACTED:*] placeholders."},
            },
            "required": ["text"],
        },
    },
    {
        "name": "redact_secrets",
        "description": "Scrub GitHub PATs, OpenAI/Anthropic keys, AWS AKIA keys, Stripe live keys, and PEM headers from text.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "text": {"type": "string", "description": "Text to scrub before external transmission."},
            },
            "required": ["text"],
        },
    },
]


def handle_mcp_request(msg: dict[str, Any]) -> dict[str, Any] | None:
    method = msg.get("method", "")
    msg_id = msg.get("id")
    params = msg.get("params") or {}

    if method.startswith("notifications/"):
        return None

    if method == "initialize":
        return {
            "jsonrpc": "2.0",
            "id": msg_id,
            "result": {
                "protocolVersion": MCP_PROTOCOL_VERSION,
                "capabilities": {"tools": {}},
                "serverInfo": {"name": SERVER_NAME, "version": SERVER_VERSION},
            },
        }
    if method == "ping":
        return {"jsonrpc": "2.0", "id": msg_id, "result": {}}
    if method == "tools/list":
        return {"jsonrpc": "2.0", "id": msg_id, "result": {"tools": MCP_TOOLS}}
    if method == "tools/call":
        tname = params.get("name")
        targs = params.get("arguments") or {}
        if tname == "scan_prompt":
            verdict = scan(str(targs.get("text", "")), redact=bool(targs.get("redact", True)))
            return {
                "jsonrpc": "2.0",
                "id": msg_id,
                "result": {
                    "content": [{"type": "text", "text": json.dumps(verdict, indent=2)}],
                    "isError": False,
                },
            }
        if tname == "redact_secrets":
            verdict = scan(str(targs.get("text", "")), redact=True, block_on_injection=False)
            return {
                "jsonrpc": "2.0",
                "id": msg_id,
                "result": {
                    "content": [{"type": "text", "text": verdict["sanitized_text"]}],
                    "isError": False,
                },
            }
        return {
            "jsonrpc": "2.0",
            "id": msg_id,
            "error": {"code": -32601, "message": f"Unknown tool: {tname}"},
        }

    if msg_id is not None:
        return {
            "jsonrpc": "2.0",
            "id": msg_id,
            "error": {"code": -32601, "message": f"Method not found: {method}"},
        }
    return None


def serve_mcp_stdio(stdin: TextIO = sys.stdin, stdout: TextIO = sys.stdout) -> int:
    """Run MCP JSON-RPC 2.0 server over newline-delimited stdio."""
    for raw_line in stdin:
        line = raw_line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except json.JSONDecodeError:
            continue
        resp = handle_mcp_request(msg)
        if resp is not None:
            stdout.write(json.dumps(resp) + "\n")
            stdout.flush()
    return 0


def main(argv: list[str] | None = None) -> int:
    args_list = list(sys.argv[1:] if argv is None else argv)
    if args_list and args_list[0] == "mcp":
        return serve_mcp_stdio()
    if args_list and args_list[0] == "scan":
        args_list = args_list[1:]

    parser = argparse.ArgumentParser(
        description="AgentShield — LLM & MCP Prompt Firewall + Secret Redactor (CLI & MCP Server)"
    )
    parser.add_argument("text", nargs="*", help="Prompt text to scan (or pass 'mcp' to run MCP stdio server; reads stdin if omitted)")
    parser.add_argument("--no-redact", action="store_true", help="Detect secrets without replacing them in sanitized_text")
    ns = parser.parse_args(args_list)

    sample = " ".join(ns.text) if ns.text else sys.stdin.read()
    res = scan(sample, redact=not ns.no_redact)
    print(json.dumps(res, indent=2))
    return 0 if res["allowed"] else 2


if __name__ == "__main__":
    raise SystemExit(main())
