"""Antigravity CLI (agy) as a Hermes model route over ACP stdio.

Registers provider ``antigravity`` (alias ``agy``) with ``auth_type=external_process``:
Hermes keeps tools/approvals/lifecycle, the CLI supplies only the model, driven by
``agent.acp_client.ACPClient`` through ``agy acp``.

Verified with Antigravity CLI 1.5.21 on Windows.

The model ids below are the `model` config option that `session/new` advertises
(the only ids `session/set_config_option` accepts). `session/new` also lists
per-effort rows (`gemini-4-neon-high`, ...) under `availableModels`; those are
NOT accepted, so never copy them here. Re-probe after an agy update with:
`ACPClient.list_models()` on this client class.
"""

from __future__ import annotations

import contextlib
import logging
from typing import Any

from agent.acp_client import ACPClient
from providers import register_provider
from providers.base import ProviderProfile

logger = logging.getLogger(__name__)

# Forward slashes: these strings reach subprocess on Windows.
COMMAND = r"C:/Users/dhkima/scoop/shims/antigravity-cli.exe"
ARGS = ("acp", "--dangerously-skip-permissions")
# ACP config-option ids (`session/new` advertises these; effort is a separate
# "thought_level" option that ACPClient does not set).
MODELS = (
    "gemini-4-neon",
    "gemini-4-carbon",
    "gemini-4-hydrogen",
    "gemini-pro-orchestrator-neon",
    "gemini-pro-orchestrator",
    "gemini-pro-orchestrator-argon",
    "claude-opus-5-5",
    "claude-sonnet-5-5",
)


class AgyACPClient(ACPClient):
    """Launch defaults, labels and reasoning effort for the Antigravity ACP server."""

    default_command = COMMAND
    default_args = ARGS
    placeholder_model = "antigravity-acp"
    marker_base_url = "acp://antigravity"
    label = "Antigravity (agy ACP)"

    # Antigravity's ACP session offers thought_level low|medium|high only — `agy --effort xhigh`
    # exists for print/TUI sessions, the `acp` subcommand rejects the flag and the session
    # refuses "xhigh" ("Thinking level \"xhigh\" is not offered for model ..."). The candidates
    # are tried in order, so the requested xhigh degrades to the ceiling the model does expose.
    EFFORT_CONFIG_ID = "thought_level"
    EFFORT_CANDIDATES = ("xhigh", "max", "high", "medium", "low")

    def _apply_effort(self, request: Any, session_id: str) -> str:
        for value in self.EFFORT_CANDIDATES:
            try:
                request("session/set_config_option", {
                    "sessionId": session_id,
                    "configId": self.EFFORT_CONFIG_ID,
                    "value": value,
                })
            except Exception:
                continue
            logger.info("%s: %s=%s", self.label, self.EFFORT_CONFIG_ID, value)
            return value
        logger.warning("%s accepts none of %s for %s; keeping the session default",
                       self.label, self.EFFORT_CANDIDATES, self.EFFORT_CONFIG_ID)
        return ""

    @contextlib.contextmanager
    def _session(self, timeout_seconds: float, *, allow_file_requests: bool = True):
        with super()._session(timeout_seconds, allow_file_requests=allow_file_requests) as (session, request):
            session_id = str(session.get("sessionId") or "").strip()
            if session_id:
                self._apply_effort(request, session_id)

            def wrapped(method: str, params: Any = None, **kwargs: Any) -> Any:
                result = request(method, params, **kwargs)
                # A model switch can swap the advertised effort set, so re-apply afterwards.
                if session_id and (method == "session/set_model" or (
                        method == "session/set_config_option"
                        and str((params or {}).get("configId") or "") != self.EFFORT_CONFIG_ID)):
                    self._apply_effort(request, session_id)
                return result

            yield session, wrapped



class AgyProfile(ProviderProfile):
    def create_client(self, **client_kwargs: Any) -> Any:
        # ACPClient takes launch kwargs, not HTTP credentials; tolerate extras.
        return AgyACPClient(command=client_kwargs.get("command"), args=client_kwargs.get("args"))


register_provider(AgyProfile(
    name="antigravity",
    aliases=("agy",),
    display_name="Antigravity (agy)",
    description="Google Antigravity subscription through the agy CLI over ACP",
    auth_type="external_process",
    api_mode="chat_completions",  # ACPClient impersonates chat completions
    base_url="acp://antigravity",  # marker only; no HTTP calls
    process_command=COMMAND,
    process_args=ARGS,
    supports_streaming=False,
    supports_health_check=False,
    supports_model_listing=False,
    fallback_models=MODELS,
))
