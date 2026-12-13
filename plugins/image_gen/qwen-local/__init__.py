"""qwen-local image backend for Hermes' ``image_generate`` tool.

OpenAI-compatible image service backed by ComfyUI (``qwen-image-2.1-turbo``),
served on the masta LAN box at ``http://10.124.1.64:8189/v1`` (configure with
``image_gen.qwen-local.base_url``; the bare ``host:port`` form is accepted too).

Measured contract (probed against the live service on 2026-12-13):
  * ``POST /images/generations`` — strict JSON body with exactly the four keys
    ``{"model", "prompt", "size", "n"}`` (the server ignores extra keys, but this
    plugin sends exactly these). ``size`` is ``WIDTHxHEIGHT`` and is honoured
    exactly: 1024x1024 / 1536x1024 / 1024x1536 verified via PNG IHDR.
  * ``POST /images/edits`` — multipart form with ``model``, ``prompt``, ``size``
    fields plus one ``image`` file part; same reply body. Unlike the beelink
    gateway, the edits route IS served here (~14s per edit).
  * Reply is OpenAI-shaped: ``{"created": <unix>, "data": [{"b64_json": ...}]}``.
  * No authentication is required: any (or no) bearer token is accepted.
    ``image_gen.qwen-local.key_env`` may name a variable whose value is then sent
    as a bearer token, should a deployment ever start enforcing auth.

Only public Hermes surfaces are imported (``agent.image_gen_provider``,
``agent.file_safety``, ``utils.url_safety``); ``config.yaml`` is read directly so
no private ``hermes_cli`` seam can break this plugin on a release.

Selection: ``image_gen.provider: qwen-local`` routes every ``image_generate`` call here.
Model: ``image_gen.qwen-local.model`` -> ``image_gen.model`` -> :data:`DEFAULT_MODEL`.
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

PROVIDER_ID = "qwen-local"
LABEL = "qwen-local"
DEFAULT_BASE_URL = "http://10.124.1.64:8189/v1"
DEFAULT_MODEL = "qwen-image-2.1-turbo"
API_SUFFIX = "/v1"
MAX_REFERENCE_IMAGES = 1          # the edits route takes one source image
MAX_DOWNLOAD_BYTES = 40 * 1024 * 1024
CONFIG_TTL = 5.0
DEFAULT_TIMEOUT = 240.0
# Hermes' semantic aspect -> the service's accepted ``size`` string (IHDR-verified).
SIZES: dict[str, str] = {"landscape": "1536x1024", "square": "1024x1024", "portrait": "1024x1536"}
_IMAGE_MAGIC = (b"\x89PNG\r\n\x1a\n", b"\xff\xd8\xff", b"GIF8", b"RIFF")
_EXT_BY_CTYPE = {"image/png": "png", "image/jpeg": "jpg", "image/jpg": "jpg", "image/webp": "webp",
                 "image/gif": "gif"}

# RLock, not Lock: helpers re-enter the same lock through _section()/_config().
_lock = threading.RLock()
_cfg_cache: dict[str, Any] = {"stamp": 0.0, "key": None, "cfg": {}}
_dotenv_cache: dict[str, Any] = {"key": None, "values": {}}


# --- config.yaml (read directly: no private hermes_cli seam) ----------------

def _hermes_home() -> str:
    return os.environ.get("HERMES_HOME") or os.path.join(os.path.expanduser("~"), ".hermes")


def _config_path() -> Path:
    return Path(_hermes_home()) / "config.yaml"


def _dotenv_value(name: str) -> str:
    """Value of ``NAME=`` in ``$HERMES_HOME/.env``, mtime/size-cached (optional key support)."""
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
                logger.debug("qwen-local image plugin could not read %s: %s", path, exc)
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
            logger.debug("qwen-local image plugin could not read %s: %s", path, exc)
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


def _api_root(raw: str) -> str:
    """Normalise to the service root: add ``http://`` when the scheme is missing, drop a trailing
    slash and enforce the ``/v1`` suffix (the bare ``host:port`` form is accepted too)."""
    url = (raw or "").strip().rstrip("/")
    if not url:
        return DEFAULT_BASE_URL
    if "://" not in url:
        url = f"http://{url}"
    return url if url.endswith(API_SUFFIX) else f"{url}{API_SUFFIX}"


def _resolve_endpoint() -> tuple[str, str]:
    """``(api_root, api_key)`` — scoped config wins; this service needs no credential."""
    scoped = _section(PROVIDER_ID)
    base_url = _api_root(str(scoped.get("base_url") or "").strip())
    key_env = str(scoped.get("key_env") or "").strip()
    api_key = _secret(key_env) if key_env else ""
    return base_url, api_key


def _origin(api_root: str) -> str:
    parts = urlsplit(api_root)
    return urlunsplit((parts.scheme, parts.netloc, "", "", ""))


# --- source images ----------------------------------------------------------

def _source_file(ref: str) -> tuple[bytes, str, str]:
    """Local path / http(s) URL / ``data:`` URL -> ``(bytes, filename, content_type)``."""
    import requests
    ref = ref.strip()
    lower = ref.lower()
    if lower.startswith("data:"):
        header, _, b64 = ref.partition(",")
        ext = header.split("image/", 1)[1].split(";", 1)[0].strip() if "image/" in header else ""
        data = base64.b64decode(b64)
        ctype = f"image/{ext}" if ext else "image/png"
        fname = f"image.{_EXT_BY_CTYPE.get(ctype, 'png')}"
    elif lower.startswith(("http://", "https://")):
        from utils.url_safety import is_safe_url
        if not is_safe_url(ref):
            raise ValueError(f"Source image URL failed the SSRF safety check: {ref}")
        resp = requests.get(ref, timeout=60)
        resp.raise_for_status()
        data = resp.content
        ctype = (resp.headers.get("content-type") or "image/png").split(";")[0].strip() or "image/png"
        fname = f"image.{_EXT_BY_CTYPE.get(ctype, 'png')}"
    else:
        raise_if_read_blocked(ref)  # credential-read guard before local bytes
        with open(ref, "rb") as fh:
            data = fh.read()
        ext = (os.path.splitext(ref)[1].lstrip(".").lower() or "png")
        ctype = "image/jpeg" if ext in ("jpg", "jpeg") else f"image/{ext}"
        fname = os.path.basename(ref) or f"image.{ext}"
    if not data:
        raise ValueError(f"Source image was empty: {ref[:120]}")
    return data, fname, ctype


def _collect_sources(image_url: Optional[str], reference_image_urls: Optional[list[str]],
                     limit: Optional[int] = None) -> list[str]:
    """Primary ``image_url`` first, then normalized references, clamped to ``limit``."""
    sources: list[str] = []
    if isinstance(image_url, str) and image_url.strip():
        sources.append(image_url.strip())
    sources.extend(normalize_reference_images(reference_image_urls) or [])
    return sources[:limit] if limit is not None else sources


# --- HTTP -------------------------------------------------------------------

def _headers(api_key: str, json_body: bool = False) -> dict[str, str]:
    headers = {"Content-Type": "application/json"} if json_body else {}
    if api_key:
        headers["Authorization"] = f"Bearer {api_key}"
    return headers


def _map_error(exc: Any, route: str, api_root: str, timeout: float) -> tuple[str, str]:
    """Map a requests exception to ``(message, error_type)`` for the tool surface."""
    import requests
    if isinstance(exc, requests.HTTPError):
        response = exc.response
        status = response.status_code if response is not None else 0
        detail = ""
        if response is not None:
            try:
                body = response.json()
                detail = str(body.get("detail") or body.get("error") or response.text[:300])
            except Exception:
                detail = response.text[:300]
        message = f"qwen-local {route} failed ({status}): {detail}"
        if status == 404:
            message += f" — confirm {api_root} is the OpenAI-compatible root; it must end in {API_SUFFIX}"
        if status in (401, 403):
            return message, "auth_required"
        if status == 400:
            return message, "invalid_argument"
        return message, "api_error"
    if isinstance(exc, requests.Timeout):
        return f"qwen-local {route} timed out ({int(timeout)}s)", "timeout"
    if isinstance(exc, requests.ConnectionError):
        return f"qwen-local connection error: {exc}", "connection_error"
    return f"qwen-local request failed: {exc}", "api_error"


def _post(api_root: str, api_key: str, route: str, payload_or_fields: Any,
          file_tuple: Optional[tuple[bytes, str, str]], timeout: float,
          ) -> tuple[Optional[Any], Optional[str], Optional[str]]:
    """POST to ``/images/generations`` (JSON) or ``/images/edits`` (multipart).

    Exactly one of body/error is set; ``payload_or_fields`` is the JSON dict or the
    multipart form fields, ``file_tuple`` the single ``image`` part for edits.
    """
    import requests
    url = f"{api_root}{route}"
    try:
        if file_tuple is None:
            resp = requests.post(url, headers=_headers(api_key, json_body=True),
                                 json=payload_or_fields, timeout=(15, timeout))
        else:
            data, fname, ctype = file_tuple
            resp = requests.post(url, headers=_headers(api_key), data=payload_or_fields,
                                 files={"image": (fname, data, ctype)}, timeout=(15, timeout))
        resp.raise_for_status()
    except requests.RequestException as exc:
        message, error_type = _map_error(exc, route, api_root, timeout)
        return None, message, error_type
    try:
        return resp.json(), None, None
    except Exception as exc:
        return None, f"qwen-local returned invalid JSON: {exc}", "invalid_response"


def _extract_images(body: Any) -> list[tuple[Optional[str], Optional[str]]]:
    """``(b64_json, url)`` pairs; the service answers OpenAI's ``{"data":[{"b64_json"}]}``."""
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
    url = url.strip()
    if url.startswith(("http://", "https://", "data:")):
        return url
    return f"{_origin(api_root)}{url if url.startswith('/') else '/' + url}"


def _save_url(url: str, api_root: str, api_key: str, prefix: str) -> str:
    """Fetch a reply-URL image (with bearer when configured) and cache it locally."""
    import requests
    absolute = _absolute(url, api_root)
    if absolute.startswith("data:"):
        _, _, b64 = absolute.partition(",")
        return str(save_b64_image(b64, prefix=prefix))
    headers = {"Authorization": f"Bearer {api_key}"} if api_key else {}
    resp = requests.get(absolute, headers=headers, timeout=120, stream=True)
    resp.raise_for_status()
    data = resp.raw.read(MAX_DOWNLOAD_BYTES + 1, decode_content=True)
    if not data:
        raise ValueError(f"Image at {absolute} returned 0 bytes")
    if len(data) > MAX_DOWNLOAD_BYTES:
        raise ValueError(f"Image at {absolute} exceeds {MAX_DOWNLOAD_BYTES} bytes")
    ctype = (resp.headers.get("content-type") or "").split(";")[0].strip().lower()
    if not ctype.startswith("image/") and not data.startswith(_IMAGE_MAGIC):
        raise ValueError(f"Service returned {ctype or 'unknown'} at {absolute}, not an image")
    ext = _EXT_BY_CTYPE.get(ctype, "png")
    return str(save_b64_image(base64.b64encode(data).decode(), prefix=prefix, extension=ext))


# --- provider ---------------------------------------------------------------

class QwenLocalImageGenProvider(ImageGenProvider):
    """OpenAI-compatible ComfyUI backend: strict four-key generations + multipart edits."""

    @property
    def name(self) -> str:
        return PROVIDER_ID

    @property
    def display_name(self) -> str:
        return LABEL

    def is_available(self) -> bool:
        """Offline-only check; this service needs no credential, only a resolvable root."""
        base_url, _ = _resolve_endpoint()
        return bool(base_url)

    def capabilities(self) -> dict[str, Any]:
        return {"modalities": ["text", "image"], "max_reference_images": MAX_REFERENCE_IMAGES}

    def get_setup_schema(self) -> dict[str, Any]:
        return {
            "name": LABEL, "badge": "self-hosted",
            "tag": ("qwen-image-2.1-turbo via the OpenAI-compatible /v1 images endpoints "
                    "(ComfyUI on the LAN) — text-to-image & multipart editing, no token required"),
        }

    def _model_id(self) -> str:
        scoped = str(_section(PROVIDER_ID).get("model") or "").strip()
        top = str(_section().get("model") or "").strip()
        return scoped or top or DEFAULT_MODEL

    def list_models(self) -> list[dict[str, Any]]:
        model = self._model_id()
        return [{"id": model, "display": model, "speed": "~5-15s",
                 "strengths": "Text-to-image and editing", "price": "self-hosted"}]

    def default_model(self) -> Optional[str]:
        return self._model_id()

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
        model = self._model_id()
        size = SIZES.get(aspect, SIZES["square"])
        timeout = float(_section(PROVIDER_ID).get("timeout") or DEFAULT_TIMEOUT)

        all_sources = _collect_sources(image_url, reference_image_urls)
        sources = all_sources[:MAX_REFERENCE_IMAGES]
        if len(all_sources) > MAX_REFERENCE_IMAGES:
            logger.info("qwen-local edits one source image; %d extra reference image(s) ignored",
                        len(all_sources) - MAX_REFERENCE_IMAGES)

        prefix = f"qwenlocal_{model.replace('.', '-').replace(':', '-')}"
        if sources:
            # multipart /images/edits — the strict four keys: model/prompt/size + image part
            try:
                file_tuple = _source_file(sources[0])
            except Exception as exc:
                return error_response(
                    error=f"Could not load source image for editing: {exc}", error_type="io_error",
                    provider=PROVIDER_ID, model=model, prompt=prompt, aspect_ratio=aspect)
            fields = {"model": model, "prompt": prompt, "size": size}
            body, error, error_type = _post(api_root, api_key, "/images/edits", fields, file_tuple, timeout)
            modality = "image"
        else:
            # strict four-key JSON body — exactly these keys, nothing more
            payload = {"model": model, "prompt": prompt, "size": size, "n": 1}
            body, error, error_type = _post(api_root, api_key, "/images/generations", payload, None, timeout)
            modality = "text"
        if error is not None:
            return error_response(error=error, error_type=error_type or "api_error", provider=PROVIDER_ID,
                                  model=model, prompt=prompt, aspect_ratio=aspect)

        pairs = _extract_images(body)
        if not pairs:
            return error_response(
                error=f"qwen-local returned no image data (body: {str(body)[:200]})",
                error_type="empty_response", provider=PROVIDER_ID, model=model, prompt=prompt,
                aspect_ratio=aspect)
        b64, url = pairs[0]
        try:
            if b64:
                image_ref = str(save_b64_image(b64, prefix=prefix))
            else:
                image_ref = _save_url(url or "", api_root, api_key, prefix)
        except Exception as exc:
            return error_response(error=f"Could not save the generated image: {exc}", error_type="io_error",
                                  provider=PROVIDER_ID, model=model, prompt=prompt, aspect_ratio=aspect)

        return success_response(
            image=image_ref, model=model, prompt=prompt, aspect_ratio=aspect, provider=PROVIDER_ID,
            modality=modality,
            extra={"size": size, "endpoint": api_root, "sources": len(sources)})


def register(ctx) -> None:
    """Plugin entry point — wire ``QwenLocalImageGenProvider`` into the image-gen registry."""
    ctx.register_image_gen_provider(QwenLocalImageGenProvider())