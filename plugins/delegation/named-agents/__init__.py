"""named-agents — pick the subagent's agent by name, per task.

``delegation.backend: named_agents`` adds one parameter to ``delegate_task``:

    agent: "antigravity" | "opencode"   (omit = the delegation.* default route)

so a plain instruction like "analyze this source code with the opencode agent" becomes
``delegate_task(tasks=[{agent: "opencode", goal: ...}])`` instead of a global
provider pin that reroutes every child.

Each named agent is an ACP model route (see the sibling model-provider plugins):

    antigravity -> provider antigravity   (agy ACP, model gemini-4-hydrogen)
    opencode    -> provider opencode-acp  (OpenCode ACP, opencode-go/deepseek-v4.1-flash)

DeepSeek Harness is deliberately absent: it speaks no ACP, so it stays the
separate ``dsh_delegate`` tool rather than a route this backend cannot build.

Schema parameters are built once per session and cached in the prompt prefix, so
this file's ``task_parameters`` must stay deterministic for a given config.
"""

from __future__ import annotations

from typing import Any, Mapping

from agent.delegation_provider import ROUTE_KEYS, DelegationProvider, DelegationRouteError

#: canonical name -> route. Models are the ids the CLI's ACP session actually offers.
AGENTS: dict[str, dict[str, str]] = {
    "antigravity": {
        "label": "Antigravity (agy)",
        "provider": "antigravity",
        "model": "gemini-4-hydrogen",
    },
    "opencode": {
        "label": "OpenCode",
        "provider": "opencode-acp",
        "model": "opencode-go/muse-spark-1.3-contributor",
    },
}

#: What a user (or the model) may say instead of the canonical name.
ALIASES: dict[str, str] = {
    "antigravity": "antigravity",
    "agy": "antigravity",
    "gemini": "antigravity",
    "google": "antigravity",
    "opencode": "opencode",
    "open-code": "opencode",
    "open_code": "opencode",
    "oc": "opencode",
}

AGENT_ENUM = tuple(AGENTS)


def _default_route(config: Mapping[str, Any]) -> dict[str, Any]:
    """The delegation.* route for unnamed tasks: only keys the route vocabulary accepts."""
    route: dict[str, Any] = {}
    for key in ROUTE_KEYS:
        if key == "service_tier":
            continue
        value = config.get(key)
        if value in (None, "", {}, []):
            continue
        route[key] = value
    return route


class NamedAgentsProvider(DelegationProvider):
    @property
    def name(self) -> str:
        return "named_agents"

    @property
    def display_name(self) -> str:
        return "Named agents"

    @property
    def summary(self) -> str:
        return "Each task may name its agent (antigravity | opencode); unnamed tasks use the default route."

    def is_available(self) -> bool:
        return True

    def task_parameters(self, config: Mapping[str, Any]) -> dict[str, dict[str, Any]]:
        names = ", ".join(f"{n} ({AGENTS[n]['model']})" for n in AGENT_ENUM)
        return {
            "agent": {
                "type": "string",
                "enum": list(AGENT_ENUM),
                "description": (
                    "Which external CLI agent must run this task: "
                    f"{names}. Omit it to use the configured default route. "
                    "DeepSeek Harness is not an ACP agent — for 'dsh' / 'deepseek harness' "
                    "use the dsh_delegate tool instead."
                ),
            }
        }

    def description(self, config: Mapping[str, Any]) -> str:
        return (
            "Set each task's `agent` to the CLI the user named in the request "
            "(antigravity / agy for the Google Antigravity CLI, opencode for OpenCode). "
            "When the user names no agent, omit `agent`. DeepSeek Harness requests go to the "
            "dsh_delegate tool, not to this tool."
        )

    def route_task(self, task: Mapping[str, Any], config: Mapping[str, Any]) -> dict[str, Any]:
        raw = str(task.get("agent") or "").strip().lower()
        if not raw:
            return _default_route(config)
        key = ALIASES.get(raw)
        if key is None:
            raise DelegationRouteError(
                f"Unknown agent {raw!r}. Use one of: {', '.join(AGENT_ENUM)} "
                "(or omit `agent` for the default route). For DeepSeek Harness use the dsh_delegate tool."
            )
        entry = AGENTS[key]
        return {"provider": entry["provider"], "model": entry["model"], "label": entry["label"]}


def register(ctx) -> None:
    ctx.register_delegation_provider(NamedAgentsProvider())
