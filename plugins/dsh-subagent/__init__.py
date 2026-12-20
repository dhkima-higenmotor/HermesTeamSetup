"""dsh-subagent — DeepSeek Harness as a Hermes subagent tool.

DeepSeek Harness (Electron app + bundled ``dsh`` CLI) speaks no ACP, so it cannot be a
model route. Instead this plugin exposes ``dsh_delegate``: it runs

    dsh.cmd --profile headless --json [--session-id ...] [--permission-mode ...] <goal>

and returns the terminal ``final`` event's text. The CLI is the agent (its own tools,
skills, sandbox); Hermes supervises it and keeps the transcript.

Verified with deepseek-harness 0.2.2-rc.1 on Windows:
  - the launcher prints a fastfetch banner on **stdout** before the JSON, so only lines
    starting with ``{`` are parsed, and success comes from the ``final`` event, never the
    exit code (dsh exits 0 even when the run failed at the model step);
  - ``.cmd`` cannot be started by CreateProcess, so the spawn goes through COMSPEC;
  - the child needs the provider key in its own environment: Hermes keeps keys out of
    tool subprocesses, so they are re-read here through ``hermes_cli.config.get_env_value``.
"""

from __future__ import annotations

import asyncio
import json
import logging
import os
import subprocess
import time
from pathlib import Path
from typing import Any

logger = logging.getLogger(__name__)

DSH_CMD = r"C:/Users/dhkima/scoop/apps/deepseek-harness-pre/current/resources/runtime/cli/bin/dsh.cmd"
PROFILE = "headless"
LOG_DIR = Path(os.environ.get("HERMES_HOME", r"C:/Users/dhkima/AppData/Local/hermes")) / "cache" / "dsh-runs"
# Keys dsh's own credential service cannot see: it resolves env vars, and Hermes keeps
# provider keys out of the tool subprocess environment on purpose.
PASS_THROUGH_KEYS = (
    "OPENCODE_GO_API_KEY",
    "BEELINK_API_KEY",
    "DEEPSEEK_API_KEY",
    "EXA_API_KEY",
    "HMCWMASTA_STRATA_API_KEY",
    "DESKTOP_STRATA_API_KEY",
)

SCHEMA: dict[str, Any] = {
    "name": "dsh_delegate",
    "description": (
        "Hand a task to DeepSeek Harness (the dsh CLI, headless profile) and get its final answer back. "
        "Use it for work that wants DeepSeek Harness's own toolset (office documents: docx/xlsx/pptx/pdf, "
        "its own web search, its sandbox) rather than Hermes tools. The CLI runs as an independent agent "
        "in `cwd`; only its final text returns. Long tasks are fine (default timeout 600s)."
    ),
    "parameters": {
        "type": "object",
        "properties": {
            "goal": {
                "type": "string",
                "description": "The task, in full. dsh sees nothing from this conversation, so paste every "
                               "path, constraint and acceptance criterion it needs.",
            },
            "cwd": {
                "type": "string",
                "description": "Absolute working directory for the run (defaults to the current directory).",
            },
            "session_id": {
                "type": "string",
                "description": "Resume a persisted dsh session by id (from an earlier dsh_delegate result).",
            },
            "permission_mode": {
                "type": "string",
                "enum": ["read-only", "workspace-write", "danger-full-access"],
                "description": "dsh sandbox preset. Default: workspace-write (writes inside cwd only).",
            },
            "timeout": {
                "type": "integer",
                "description": "Seconds before the run is killed (default 600, max 1800).",
            },
        },
        "required": ["goal"],
    },
}


def _child_env() -> dict[str, str]:
    env = dict(os.environ)
    try:
        from hermes_cli.config import get_env_value
    except Exception:  # pragma: no cover — plugin imported outside Hermes
        return env
    for key in PASS_THROUGH_KEYS:
        if env.get(key):
            continue
        try:
            value = get_env_value(key)
        except Exception:
            value = None
        if value:
            env[key] = value
    return env


def _parse_events(stdout: str) -> tuple[list[dict[str, Any]], list[str]]:
    """JSON events (lines starting with '{') plus the non-JSON banner lines."""
    events: list[dict[str, Any]] = []
    banner: list[str] = []
    for line in stdout.splitlines():
        line = line.strip()
        if not line:
            continue
        if line.startswith("{"):
            try:
                events.append(json.loads(line))
            except json.JSONDecodeError:
                banner.append(line)
        else:
            banner.append(line)
    return events, banner


def _run(goal: str, cwd: str, session_id: str | None, permission_mode: str, timeout: int) -> str:
    LOG_DIR.mkdir(parents=True, exist_ok=True)
    stamp = time.strftime("%Y%m%d_%H%M%S")
    log_path = LOG_DIR / f"{stamp}_{os.getpid()}.ndjson"

    argv = [os.environ.get("COMSPEC", "cmd.exe"), "/c", DSH_CMD, "--profile", PROFILE, "--json"]
    if session_id:
        argv += ["--session-id", session_id]
    if permission_mode:
        argv += ["--permission-mode", permission_mode, "--approval-policy", "never"]
    argv.append(goal)

    started = time.time()
    try:
        proc = subprocess.run(
            argv, cwd=cwd, env=_child_env(), capture_output=True, text=True,
            encoding="utf-8", errors="replace", timeout=timeout,
        )
        stdout, stderr, rc = proc.stdout or "", proc.stderr or "", proc.returncode
    except subprocess.TimeoutExpired as exc:
        stdout = (exc.stdout or "") if isinstance(exc.stdout, str) else ""
        stderr = (exc.stderr or "") if isinstance(exc.stderr, str) else ""
        log_path.write_text(stdout + "\n---STDERR---\n" + stderr, encoding="utf-8")
        return (f"DSH_TIMEOUT after {timeout}s (argv: {Path(DSH_CMD).name} --profile {PROFILE} --json). "
                f"Partial log: {log_path}")
    except FileNotFoundError:
        return f"DSH_NOT_FOUND: no dsh CLI at {DSH_CMD}"

    log_path.write_text(stdout + "\n---STDERR---\n" + stderr, encoding="utf-8")
    events, _banner = _parse_events(stdout)
    final = next((e for e in reversed(events) if e.get("type") == "final"), None)
    elapsed = time.time() - started

    if final is None:
        tail = (stderr.strip() or stdout.strip())[-700:]
        return f"DSH_NO_RESULT (rc={rc}, {elapsed:.1f}s, log={log_path}): {tail}"

    reason = final.get("reason") or {}
    text = (final.get("text") or "").strip()
    sid = final.get("sessionId") or ""
    if isinstance(reason, dict) and reason.get("kind") == "error":
        err = (reason.get("error") or {}).get("message") or reason.get("error") or "unknown error"
        return f"DSH_ERROR (session={sid}, {elapsed:.1f}s, log={log_path}): {err}"
    if not text:
        return f"DSH_EMPTY (session={sid}, {elapsed:.1f}s, log={log_path}): final event carried no text"

    return f"DSH_OK (session={sid}, {elapsed:.1f}s, log={log_path})\n\n{text}"


async def handle_dsh_delegate(args: dict[str, Any], **_kw) -> str:
    args = args or {}
    goal = str(args.get("goal") or "").strip()
    if not goal:
        return "DSH_ERROR: 'goal' is required."
    cwd = str(args.get("cwd") or os.getcwd())
    if not Path(cwd).is_dir():
        return f"DSH_ERROR: cwd does not exist: {cwd}"
    session_id = args.get("session_id") or None
    permission_mode = str(args.get("permission_mode") or "workspace-write")
    try:
        timeout = int(args.get("timeout") or 600)
    except (TypeError, ValueError):
        timeout = 600
    timeout = max(30, min(timeout, 1800))
    return await asyncio.to_thread(_run, goal, cwd, session_id, permission_mode, timeout)


def _check() -> bool:
    return Path(DSH_CMD).is_file()


def register(ctx) -> None:
    ctx.register_tool(
        name="dsh_delegate",
        toolset="dsh",
        schema=SCHEMA,
        handler=handle_dsh_delegate,
        check_fn=_check,
        is_async=True,
        description="Run a DeepSeek Harness headless task and return its final answer.",
        emoji="[DSH]",
    )
