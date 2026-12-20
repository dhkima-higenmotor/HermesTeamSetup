"""OpenCode CLI as a Hermes model route over ACP stdio.

Registers provider ``opencode-acp`` with ``auth_type=external_process``. The CLI
supplies the model (``opencode acp``), Hermes keeps tools/approvals/lifecycle
through ``agent.acp_client.ACPClient``.

Model ids are ``<provider>/<model>`` exactly as the ACP ``session/new`` ``model``
config option advertises (the only ids ``session/set_config_option`` accepts; the
CLI's own ``opencode models`` output is the same set). The config file pins an
``opencode-go/`` model so an unlocked default (OpenRouter 256k) never takes over.
Verified with OpenCode 2.4.3 on Windows.

The list below mirrors the session's direct-provider ids (beelink, hmcwmasta,
opencode, opencode-go). The ``openrouter/*`` passthrough ids the session also
advertises are left out on purpose: Hermes already has a dedicated ``openrouter``
provider row for that catalog. Refresh after an opencode update with
``ACPClient.list_models()`` on this client class.
"""

from __future__ import annotations

import contextlib
import logging
from typing import Any

from agent.acp_client import ACPClient
from providers import register_provider
from providers.base import ProviderProfile

logger = logging.getLogger(__name__)

COMMAND = r"C:/Users/dhkima/scoop/shims/opencode.exe"
ARGS = ("acp",)
MODELS = (
    "opencode-go/muse-spark-1.3-contributor",
    "opencode-go/beam-contributor",
    "opencode-go/claude-haiku-5-5",
    "opencode-go/deepseek-v4-pro",
    "opencode-go/deepseek-v4.1-flash",
    "opencode-go/gemini-4-argon",
    "opencode-go/glm-5.3",
    "opencode-go/glm-5.3-flash",
    "opencode-go/gpt-5.6-luna",
    "opencode-go/gpt-6-luna",
    "opencode-go/grok-4.7",
    "opencode-go/hy3",
    "opencode-go/hy4",
    "opencode-go/hy4-flash",
    "opencode-go/hy4-preview",
    "opencode-go/iceman-contributor-free",
    "opencode-go/kimi-k3",
    "opencode-go/kimi-k3.1-pro",
    "opencode-go/longcat-2.5",
    "opencode-go/mimo-v2.6-flash",
    "opencode-go/mimo-v2.6-pro",
    "opencode-go/minimax-m3.1-flash",
    "opencode-go/minimax-m3",
    "opencode-go/muse-spark-1.2-contributor",
    "opencode-go/qwen3.7-plus",
    "opencode-go/qwen3.8-flash",
    "opencode-go/qwen3.8-max",
    "opencode-go/qwen4-max",
    "opencode-go/step-5",
    "opencode/big-pickle",
    "opencode/claude-fable-5-2",
    "opencode/deepseek-v4.1-flash-free",
    "opencode/flint-40b-free",
    "opencode/gemini-4-carbon",
    "opencode/gemini-4-hydrogen",
    "opencode/gemini-4-neon",
    "opencode/gpt-6.2-astra",
    "opencode/gpt-6.2-sol",
    "opencode/hy4-flash-free",
    "opencode/iceman-free",
    "opencode/kimi-k3.1-pro",
    "opencode/mimo-v2.6-flash-free",
    "opencode/muse-ember-1.0",
    "opencode/nemotron-3.5-lightning-free",
    "opencode/nemotron-3.5-super-vl-free",
    "opencode/seaglass-alpha-free",
    "opencode/tidepool-alpha-free",
    "beelink/mymodel",
    "hmcwmasta/gemma4:26b-a4b-it-q4_K_M",
    "hmcwmasta/gemma4:26b-a4b-it-q8_0",
    "hmcwmasta/gemma4:31b-it-q4_K_M",
    "hmcwmasta/qwen3.6:27b",
    "hmcwmasta/qwen3.6:latest",
)


class OpenCodeACPClient(ACPClient):
    """Launch defaults, labels and reasoning effort for the OpenCode ACP server."""

    default_command = COMMAND
    default_args = ARGS
    placeholder_model = "opencode-acp"
    marker_base_url = "acp://opencode"
    label = "OpenCode (ACP)"

    # The effort vocabulary is per model (deepseek-v4.1-flash: low|high|max|default,
    # muse-spark-1.3-contributor: minimal|low|medium|high|xhigh|default) and the server refuses
    # ids the model does not list, so the candidates are tried in order: xhigh first, then the
    # model's own ceiling. Measured: muse-spark accepts xhigh, deepseek refuses it and takes max.
    EFFORT_CONFIG_ID = "effort"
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


class OpenCodeProfile(ProviderProfile):
    def create_client(self, **client_kwargs: Any) -> Any:
        return OpenCodeACPClient(command=client_kwargs.get("command"), args=client_kwargs.get("args"))


register_provider(OpenCodeProfile(
    name="opencode-acp",
    aliases=("open-code",),
    display_name="OpenCode (ACP)",
    description="OpenCode CLI over ACP, using its configured provider/model",
    auth_type="external_process",
    api_mode="chat_completions",
    base_url="acp://opencode",
    process_command=COMMAND,
    process_args=ARGS,
    supports_streaming=False,
    supports_health_check=False,
    supports_model_listing=False,
    fallback_models=MODELS,
))
