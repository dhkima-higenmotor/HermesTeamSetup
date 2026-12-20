"""beelink (Open WebUI) image backend for Hermes' ``image_generate`` tool.

Gateway: the same host and bearer token already used for chat — ``https://beelink.tail99daff.ts.net/api/v1``
served over Tailscale HTTPS (443), key ``BEELINK_API_KEY`` (Open WebUI 0.13.5).

Measured contract (probed against the live gateway on 2026-12-07):
  * ``GET  /images/models``   -> ``[{"id": "<conn>:Qwen-Image-2.1-Turbo", "model": "Qwen-Image-2.1-Turbo",
    "connection_name": "gufo-image", "image_generation": true, "image_edit": true}]``
  * ``POST /images/generations`` -> HTTP 200 for ``{"model","prompt","n","size"}`` (text-to-image) and for the
    same body plus ``image: data:image/png;base64,...`` (editing). ``size`` is honoured — 1024x1024, 1536x1024
    and 1024x1536 came back with matching IHDR dimensions. Conditioning on ``image`` is real: a solid magenta
    640x640 source kept magenta in the result (mean RGB 156,55,198) while the identical prompt with no source
    came back neutral (241,242,242).
  * ``POST /images/edits`` -> HTTP 405 Method Not Allowed: the edits route is not served, so editing rides on
    ``/images/generations`` with ``image``.
  * The reply is NOT OpenAI's ``{"data":[...]}`` but a bare array
    ``[{"id","url":"/api/v1/files/<id>/content","name","content_type"}]``, which the bundled ``openai`` image
    plugin cannot consume (its SDK parse yields ``data=None``) — hence this plugin.
  * That file URL needs the bearer token, so it is fetched here and cached into
    ``$HERMES_HOME/cache/generated/images/`` rather than handed over as a bare URL.

Only public Hermes surfaces are imported (``agent.image_gen_provider``, ``agent.secret_scope``,
``agent.file_safety``, ``utils.url_safety``); ``config.yaml`` is read directly so no private
``hermes_cli`` / ``plugins.image_gen._common`` seam can break this plugin on a release.

Selection: ``image_gen.provider: beelink`` routes every ``image_generate`` call here.
Model: ``image_gen.beelink.model`` -> ``image_gen.model`` -> the gateway's live ``/images/models`` catalog
(cached), falling back to :data:`DEFAULT_MODEL`.
Endpoint / key: ``image_gen.beelink.base_url`` -> the ``base_url`` of the ``custom_providers:`` entry named by
``image_gen.beelink.provider`` -> :data:`DEFAULT_BASE_URL`; the key comes from the env var named by
``image_gen.beelink.key_env`` (default :data:`DEFAULT_KEY_ENV`), else that named endpoint's credential.
The OpenAI-compatible suffix is enforced: a bare host gets ``/api/v1`` appended.
"""

from __future__ import annotations

import base64
import logging
import os
import threading
import time
from pathlib import Path
from typing import Any, Optional
from urllib.parse import urlsplit, urlunsplit

from agent.file_safety import raise_if_read_blocked
from agent.image_gen_provider import (
    DEFAULT_ASPECT_RATIO, ImageGenProvider, error_response, normalize_reference_images,
    resolve_aspect_ratio, save_b64_image, success_response)
from agent.secret_scope import get_secret

logger = logging.getLogger(__name__)

PROVIDER_ID = "beelink"
LABEL = "beelink"
DEFAULT_BASE_URL = "https://beelink.tail99daff.ts.net:8443/api/v1"
DEFAULT_KEY_ENV = "BEELINK_API_KEY"
DEFAULT_MODEL = "Qwen-Image-2.1-Turbo"
API_SUFFIX = "/api/v1"
MAX_REFERENCE_IMAGES = 1          # the gateway's edit pass takes one source image
MAX_DOWNLOAD_BYTES = 40 * 1024 * 1024
CATALOG_TTL = 600.0
CONFIG_TTL = 5.0
DEFAULT_TIMEOUT = 240.0
# Hermes' semantic aspect -> the gateway's accepted ``size`` string (verified on the live gateway).
SIZES: dict[str, str] = {"landscape": "1536x1024", "square": "1024x1024", "portrait": "1024x1536"}
_IMAGE_MAGIC = (b"\x89PNG\r\n\x1a\n", b"\xff\xd8\xff", b"GIF8", b"RIFF")
_EXT_BY_CTYPE = {"image/png": "png", "image/jpeg": "jpg", "image/jpg": "jpg", "image/webp": "webp",
                 "image/gif": "gif"}

# RLock, not Lock: _catalog() holds it while _resolve_endpoint() -> _section() -> _config() re-enters
# the same lock (a plain Lock self-blocks and hangs the caller).
_lock = threading.RLock()
_catalog_cache: dict[str, Any] = {"stamp": 0.0, "rows": []}
_cfg_cache: dict[str, Any] = {"stamp": 0.0, "key": None, "cfg": {}}
_dotenv_cache: dict[str, Any] = {"key": None, "values": {}}


# --- config.yaml (read directly: no private hermes_cli seam) ----------------

def _hermes_home() -> str:
    return os.environ.get("HERMES_HOME") or os.path.join(os.path.expanduser("~"), ".hermes")


def _config_path() -> Path:
    return Path(_hermes_home()) / "config.yaml"


def _dotenv_value(name: str) -> str:
    """Value of ``NAME=`` in ``$HERMES_HOME/.env``, mtime/size-cached.

    A plugin must not assume Hermes' bootstrap already imported .env: bare interpreter runs (and any
    host that loads plugins before the env layer) would otherwise see the endpoint key as missing and
    report the backend unavailable.
    """
    path = Path(_hermes_home()) / ".env"
    try:
        stat = path.stat()
        key = (str(path), stat.st_mtime_ns, stat.st_size)
    except OSError:
        return ""
    with _lock:
        if _dotenv_cache["key"] != key:
            values: dict[str, str] = {}
            try:
                for line in path.read_text(encoding="utf-8").splitlines():
                    line = line.strip()
                    if not line or line.startswith("#") or "=" not in line:
                        continue
                    raw_key, _, raw_value = line.partition("=")
                    values[raw_key.strip()] = raw_value.strip().strip('"').strip("'")
            except Exception as exc:
                logger.debug("beelink image plugin could not read %s: %s", path, exc)
            _dotenv_cache.update(key=key, values=values)
        return _dotenv_cache["values"].get(name, "")


def _secret(name: str) -> str:
    """Secret store -> process environment -> ``$HERMES_HOME/.env``."""
    try:
        value = get_secret(name)
    except Exception as exc:
        logger.debug("get_secret(%s) failed: %s", name, exc)
        value = None
    return str(value or os.environ.get(name) or _dotenv_value(name) or "").strip()


def _config() -> dict[str, Any]:
    """Parsed ``config.yaml`` (mtime/size-cached); ``{}`` when unreadable."""
    path = _config_path()
    try:
        stat = path.stat()
        key = (str(path), stat.st_mtime_ns, stat.st_size)
    except OSError:
        return {}
    now = time.monotonic()
    with _lock:
        if _cfg_cache["key"] == key and (now - _cfg_cache["stamp"]) < CONFIG_TTL:
            return _cfg_cache["cfg"]
        cfg: dict[str, Any] = {}
        try:
            import yaml
            loaded = yaml.safe_load(path.read_text(encoding="utf-8"))
            cfg = loaded if isinstance(loaded, dict) else {}
        except Exception as exc:
            logger.debug("beelink image plugin could not read %s: %s", path, exc)
        _cfg_cache.update(key=key, stamp=now, cfg=cfg)
        return cfg


def _section(sub: Optional[str] = None) -> dict[str, Any]:
    """``image_gen`` (or ``image_gen.<sub>``) from config.yaml; ``{}`` when absent."""
    section = _config().get("image_gen")
    section = section if isinstance(section, dict) else {}
    if sub is None:
        return section
    scoped = section.get(sub)
    return scoped if isinstance(scoped, dict) else {}


def _expanded(raw: Any) -> str:
    """``"${VAR}"`` / ``"$VAR"`` placeholders resolve through :func:`_secret`."""
    value = str(raw or "").strip()
    if value.startswith("${") and value.endswith("}"):
        return _secret(value[2:-1].strip())
    if value.startswith("$") and value[1:].isidentifier():
        return _secret(value[1:])
    return value


def _named_endpoint(name: str) -> tuple[str, str]:
    """``(base_url, api_key)`` of a ``custom_providers:`` / ``providers:`` entry, so image generation reuses
    the chat endpoint's URL and credential instead of duplicating the key. ``("", "")`` when unknown."""
    cfg = _config()
    candidates: list[Any] = []
    for key in ("custom_providers", "providers"):
        block = cfg.get(key)
        if isinstance(block, dict):
            candidates.extend(block.values())
        elif isinstance(block, list):
            candidates.extend(block)
    for entry in candidates:
        if not isinstance(entry, dict):
            continue
        entry_name = str(entry.get("name") or entry.get("id") or "").strip()
        if entry_name != name:
            continue
        key_env = str(entry.get("key_env") or entry.get("api_key_env") or entry.get("env_key") or "").strip()
        api_key = _expanded(entry.get("api_key")) or (_secret(key_env) if key_env else "")
        return str(entry.get("base_url") or "").strip(), api_key
    logger.debug("image_gen.beelink.provider %r matches no custom_providers entry", name)
    return "", ""


def _api_root(raw: str) -> str:
    """Normalise to the OpenAI-compatible root: trailing slash dropped, ``/api/v1`` suffix enforced."""
    url = (raw or "").strip().rstrip("/")
    if not url:
        return DEFAULT_BASE_URL
    return url if url.endswith(API_SUFFIX) else f"{url}{API_SUFFIX}"


def _resolve_endpoint() -> tuple[str, str]:
    """``(api_root, api_key)`` — scoped config -> named endpoint -> defaults."""
    scoped = _section(PROVIDER_ID)
    named = str(scoped.get("provider") or "").strip()
    named_base, named_key = _named_endpoint(named) if named else ("", "")
    base_url = _api_root(str(scoped.get("base_url") or "").strip() or named_base or DEFAULT_BASE_URL)
    key_env = str(scoped.get("key_env") or "").strip() or DEFAULT_KEY_ENV
    return base_url, (_secret(key_env) or named_key or _secret(DEFAULT_KEY_ENV))


def _origin(api_root: str) -> str:
    """``scheme://host[:port]`` — the gateway answers file URLs relative to its own origin."""
    parts = urlsplit(api_root)
    return urlunsplit((parts.scheme, parts.netloc, "", "", ""))


# --- live model catalog -----------------------------------------------------

def _fetch_catalog(api_root: str, api_key: str) -> list[dict[str, Any]]:
    """``GET /images/models`` -> normalized rows."""
    import requests
    resp = requests.get(f"{api_root}/images/models",
                        headers={"Authorization": f"Bearer {api_key}"}, timeout=30)
    resp.raise_for_status()
    body = resp.json()
    rows = body if isinstance(body, list) else (body.get("data") or [])
    out: list[dict[str, Any]] = []
    for row in rows if isinstance(rows, list) else []:
        if not isinstance(row, dict):
            continue
        model = str(row.get("model") or row.get("name") or "").strip()
        if not model:
            continue
        out.append({
            "id": model, "display": str(row.get("name") or model), "api_model": model,
            "connection_id": str(row.get("connection_id") or ""),
            "connection_name": str(row.get("connection_name") or ""),
            "image_generation": bool(row.get("image_generation", True)),
            "image_edit": bool(row.get("image_edit", True)),
        })
    return out


def _catalog(force: bool = False) -> list[dict[str, Any]]:
    """Cached live catalog; a failed lookup falls back to the previous cache or :data:`DEFAULT_MODEL`."""
    now = time.monotonic()
    with _lock:
        if not force and _catalog_cache["rows"] and (now - _catalog_cache["stamp"]) < CATALOG_TTL:
            return _catalog_cache["rows"]
        api_root, api_key = _resolve_endpoint()
        rows: list[dict[str, Any]] = []
        if api_key:
            try:
                rows = _fetch_catalog(api_root, api_key)
            except Exception as exc:
                logger.debug("beelink /images/models lookup failed: %s", exc)
        if not rows:
            rows = _catalog_cache["rows"] or [{
                "id": DEFAULT_MODEL, "display": DEFAULT_MODEL, "api_model": DEFAULT_MODEL,
                "connection_id": "", "connection_name": "", "image_generation": True, "image_edit": True}]
        _catalog_cache.update(stamp=now, rows=rows)
        return rows


# --- source images ----------------------------------------------------------

def _source_data_uri(ref: str) -> str:
    """Local path / http(s) URL / ``data:`` URL -> the ``image`` payload the gateway accepts."""
    import requests
    ref = ref.strip()
    lower = ref.lower()
    if lower.startswith("data:"):
        return ref
    if lower.startswith(("http://", "https://")):
        from utils.url_safety import is_safe_url
        if not is_safe_url(ref):
            raise ValueError(f"Source image URL failed the SSRF safety check: {ref}")
        resp = requests.get(ref, timeout=60)
        resp.raise_for_status()
        data = resp.content
        ctype = (resp.headers.get("content-type") or "image/png").split(";")[0].strip() or "image/png"
    else:
        raise_if_read_blocked(ref)  # credential-read guard before local bytes
        with open(ref, "rb") as fh:
            data = fh.read()
        ext = (os.path.splitext(ref)[1].lstrip(".").lower() or "png")
        ctype = "image/jpeg" if ext in ("jpg", "jpeg") else f"image/{ext}"
    if not data:
        raise ValueError(f"Source image was empty: {ref[:120]}")
    return f"data:{ctype};base64," + base64.b64encode(data).decode()


def _collect_sources(image_url: Optional[str], reference_image_urls: Optional[list[str]],
                     limit: Optional[int] = None) -> list[str]:
    """Primary ``image_url`` first, then normalized references, clamped to ``limit``."""
    sources: list[str] = []
    if isinstance(image_url, str) and image_url.strip():
        sources.append(image_url.strip())
    sources.extend(normalize_reference_images(reference_image_urls) or [])
    return sources[:limit] if limit is not None else sources


# --- reply handling ---------------------------------------------------------

def _extract_images(body: Any) -> list[tuple[Optional[str], Optional[str]]]:
    """``(b64_json, url)`` pairs from either reply shape: OpenAI's ``{"data":[...]}`` or Open WebUI's bare
    ``[{"id","url","name","content_type"}]``."""
    items: Any = None
    if isinstance(body, dict):
        items = body.get("data") or body.get("images") or body.get("items")
        if items is None and (body.get("url") or body.get("b64_json")):
            items = [body]
    elif isinstance(body, list):
        items = body
    pairs: list[tuple[Optional[str], Optional[str]]] = []
    for item in items or []:
        if not isinstance(item, dict):
            continue
        b64 = item.get("b64_json") or item.get("base64")
        url = item.get("url") or item.get("image_url")
        if isinstance(url, dict):
            url = url.get("url")
        if b64 or url:
            pairs.append((str(b64) if b64 else None, str(url) if url else None))
    return pairs


def _absolute(url: str, api_root: str) -> str:
    """Add the gateway origin to its relative ``/api/v1/files/<id>/content`` URL."""
    url = url.strip()
    if url.startswith(("http://", "https://", "data:")):
        return url
    return f"{_origin(api_root)}{url if url.startswith('/') else '/' + url}"


def _save_gateway_file(url: str, api_root: str, api_key: str, prefix: str) -> str:
    """Fetch a gateway file WITH the bearer token and cache it locally."""
    import requests
    absolute = _absolute(url, api_root)
    if absolute.startswith("data:"):
        _, _, b64 = absolute.partition(",")
        return str(save_b64_image(b64, prefix=prefix))
    resp = requests.get(absolute, headers={"Authorization": f"Bearer {api_key}"}, timeout=120, stream=True)
    resp.raise_for_status()
    data = resp.raw.read(MAX_DOWNLOAD_BYTES + 1, decode_content=True)
    if not data:
        raise ValueError(f"Gateway image at {absolute} returned 0 bytes")
    if len(data) > MAX_DOWNLOAD_BYTES:
        raise ValueError(f"Gateway image at {absolute} exceeds {MAX_DOWNLOAD_BYTES} bytes")
    ctype = (resp.headers.get("content-type") or "").split(";")[0].strip().lower()
    if not ctype.startswith("image/") and not data.startswith(_IMAGE_MAGIC):
        raise ValueError(f"Gateway returned {ctype or 'unknown'} at {absolute}, not an image")
    ext = _EXT_BY_CTYPE.get(ctype, "png")
    return str(save_b64_image(base64.b64encode(data).decode(), prefix=prefix, extension=ext))


def _post(api_root: str, api_key: str, payload: dict[str, Any],
          timeout: float) -> tuple[Optional[Any], Optional[str], Optional[str]]:
    """POST ``/images/generations`` -> ``(body, error, error_type)``; exactly one of body/error is set."""
    import requests
    url = f"{api_root}/images/generations"
    headers = {"Authorization": f"Bearer {api_key}", "Content-Type": "application/json"}
    try:
        resp = requests.post(url, headers=headers, json=payload, timeout=(15, timeout))
        resp.raise_for_status()
    except requests.HTTPError as exc:
        response = exc.response
        status = response.status_code if response is not None else 0
        detail = ""
        if response is not None:
            try:
                body = response.json()
                detail = str(body.get("detail") or body.get("error") or response.text[:300])
            except Exception:
                detail = response.text[:300]
        message = f"beelink image generation failed ({status}): {detail}"
        if status == 404:
            message += f" — confirm {api_root} is the OpenAI-compatible root; it must end in {API_SUFFIX}"
        if status in (401, 403):
            return None, message, "auth_required"
        if status == 400:
            return None, message, "invalid_argument"
        return None, message, "api_error"
    except requests.Timeout:
        return None, f"beelink image generation timed out ({int(timeout)}s)", "timeout"
    except requests.ConnectionError as exc:
        return None, f"beelink connection error: {exc}", "connection_error"
    except requests.RequestException as exc:
        return None, f"beelink request failed: {exc}", "api_error"
    try:
        return resp.json(), None, None
    except Exception as exc:
        return None, f"beelink returned invalid JSON: {exc}", "invalid_response"


# --- provider ---------------------------------------------------------------

class BeelinkImageGenProvider(ImageGenProvider):
    """Open WebUI ``/images/generations`` backend: text-to-image plus single-source image editing."""

    @property
    def name(self) -> str:
        return PROVIDER_ID

    @property
    def display_name(self) -> str:
        return LABEL

    def is_available(self) -> bool:
        """Offline-only check (the picker and tool gating call it on every paint / session start)."""
        base_url, api_key = _resolve_endpoint()
        return bool(base_url and api_key)

    def capabilities(self) -> dict[str, Any]:
        return {"modalities": ["text", "image"], "max_reference_images": MAX_REFERENCE_IMAGES}

    def get_setup_schema(self) -> dict[str, Any]:
        return {
            "name": LABEL, "badge": "self-hosted",
            "tag": "Qwen-Image via Open WebUI /api/v1 — text-to-image & image editing (Tailscale HTTPS)",
            "env_vars": [{"key": DEFAULT_KEY_ENV, "prompt": "beelink API key",
                          "url": "https://beelink.tail99daff.ts.net/"}],
        }

    def list_models(self) -> list[dict[str, Any]]:
        return [{
            "id": row["id"], "display": row["display"], "speed": "~15-30s",
            "strengths": "Text-to-image and editing" if row["image_edit"] else "Text-to-image",
            "price": "self-hosted",
        } for row in _catalog()]

    def default_model(self) -> Optional[str]:
        rows = _catalog()
        return rows[0]["id"] if rows else DEFAULT_MODEL

    def _resolve_model(self, explicit: Optional[str]) -> dict[str, Any]:
        """A configured id wins verbatim (the gateway names models the Hermes catalog doesn't know);
        otherwise the live catalog's first entry."""
        rows = {row["id"]: row for row in _catalog()}
        for candidate in (explicit, _section(PROVIDER_ID).get("model"), _section().get("model")):
            candidate = candidate.strip() if isinstance(candidate, str) else ""
            if candidate:
                return rows.get(candidate) or {
                    "id": candidate, "display": candidate, "api_model": candidate,
                    "connection_id": "", "connection_name": "", "image_generation": True,
                    "image_edit": True}
        return rows.get(DEFAULT_MODEL) or next(iter(rows.values()), {
            "id": DEFAULT_MODEL, "display": DEFAULT_MODEL, "api_model": DEFAULT_MODEL,
            "connection_id": "", "connection_name": "", "image_generation": True, "image_edit": True})

    def generate(
        self, prompt: str, aspect_ratio: str = DEFAULT_ASPECT_RATIO, *,
        image_url: Optional[str] = None, reference_image_urls: Optional[list[str]] = None,
        **kwargs: Any,
    ) -> dict[str, Any]:
        prompt = (prompt or "").strip()
        aspect = resolve_aspect_ratio(aspect_ratio)
        if not prompt:
            return error_response(error="Prompt is required and must be a non-empty string",
                                  error_type="invalid_argument", provider=PROVIDER_ID, aspect_ratio=aspect)
        api_root, api_key = _resolve_endpoint()
        if not api_key:
            return error_response(
                error=(f"BEELINK_API_KEY is not set (or the variable named by image_gen.beelink.key_env is "
                       f"empty). Set it in {os.environ.get('HERMES_HOME', '~/.hermes')}/.env, or point "
                       f"image_gen.beelink.provider at the custom endpoint that already holds it."),
                error_type="auth_required", provider=PROVIDER_ID, aspect_ratio=aspect)

        meta = self._resolve_model(kwargs.get("model"))
        model = str(meta["api_model"])
        size = SIZES.get(aspect, SIZES["square"])
        payload: dict[str, Any] = {"model": model, "prompt": prompt, "n": 1, "size": size}

        all_sources = _collect_sources(image_url, reference_image_urls)
        sources = all_sources[:MAX_REFERENCE_IMAGES]
        modality = "text"
        if sources:
            try:
                payload["image"] = _source_data_uri(sources[0])
            except Exception as exc:
                return error_response(
                    error=f"Could not load source image for editing: {exc}", error_type="io_error",
                    provider=PROVIDER_ID, model=model, prompt=prompt, aspect_ratio=aspect)
            modality = "image"
            if len(all_sources) > MAX_REFERENCE_IMAGES:
                logger.info("beelink edits one source image; %d extra reference image(s) ignored",
                            len(all_sources) - MAX_REFERENCE_IMAGES)

        timeout = float(_section(PROVIDER_ID).get("timeout") or DEFAULT_TIMEOUT)
        body, error, error_type = _post(api_root, api_key, payload, timeout)
        if error is not None:
            return error_response(error=error, error_type=error_type or "api_error", provider=PROVIDER_ID,
                                  model=model, prompt=prompt, aspect_ratio=aspect)

        pairs = _extract_images(body)
        if not pairs:
            return error_response(
                error=f"beelink returned no image data (body: {str(body)[:200]})",
                error_type="empty_response", provider=PROVIDER_ID, model=model, prompt=prompt,
                aspect_ratio=aspect)
        b64, url = pairs[0]
        try:
            if b64:
                image_ref = str(save_b64_image(b64, prefix=f"beelink_{model}"))
            else:
                image_ref = _save_gateway_file(url or "", api_root, api_key, prefix=f"beelink_{model}")
        except Exception as exc:
            return error_response(error=f"Could not save the generated image: {exc}", error_type="io_error",
                                  provider=PROVIDER_ID, model=model, prompt=prompt, aspect_ratio=aspect)

        return success_response(
            image=image_ref, model=model, prompt=prompt, aspect_ratio=aspect, provider=PROVIDER_ID,
            modality=modality,
            extra={"size": size, "connection": meta.get("connection_name") or "",
                   "sources": len(sources), "gateway": _origin(api_root)})


def register(ctx) -> None:
    """Plugin entry point — wire ``BeelinkImageGenProvider`` into the image-gen registry."""
    ctx.register_image_gen_provider(BeelinkImageGenProvider())
