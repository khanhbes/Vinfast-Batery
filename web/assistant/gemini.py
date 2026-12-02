"""Minimal Gemini REST client (generateContent + function calling).

Plain ``requests`` keeps the API image free of the google-genai SDK. The key
travels only in the ``x-goog-api-key`` header (never in a URL or a log).
"""
from __future__ import annotations

import contextvars
import json
import os
import time
from contextlib import contextmanager

import requests

_ENDPOINT = "https://generativelanguage.googleapis.com/v1beta/models/{model}:generateContent"
_STREAM_ENDPOINT = ("https://generativelanguage.googleapis.com/v1beta/models/"
                    "{model}:streamGenerateContent?alt=sse")
# QA 164: a relay without the stream operation (404/405) is asked the old way
# for this long before trying the stream again.
STREAM_RETRY_SECONDS = 600.0

# QA 173 (GĐ2): the tokens of each model call of a chat turn, from Gemini's
# usageMetadata, for the turn's [assistant] log line.
_USAGE_KEYS = (("promptTokenCount", "prompt"), ("candidatesTokenCount", "output"),
               ("thoughtsTokenCount", "thoughts"), ("cachedContentTokenCount", "cached"),
               ("toolUsePromptTokenCount", "toolPrompt"), ("totalTokenCount", "total"))
_usage_sink: contextvars.ContextVar = contextvars.ContextVar("gemini_usage", default=None)


@contextmanager
def collect_usage():
    """Sums the tokens of every model call made in the block (same thread)
    into the dict it yields; outside such a block nothing is collected."""
    sink: dict = {}
    token = _usage_sink.set(sink)
    try:
        yield sink
    finally:
        _usage_sink.reset(token)


def _record_usage(meta) -> None:
    sink = _usage_sink.get()
    if sink is None or not isinstance(meta, dict):
        return
    for wire, key in _USAGE_KEYS:
        value = meta.get(wire)
        if isinstance(value, int) and not isinstance(value, bool) and value >= 0:
            sink[key] = sink.get(key, 0) + value


class GeminiUnavailable(RuntimeError):
    """Not configured, quota, network or a malformed answer: use the fallback."""


class GeminiClient:
    def __init__(self, api_key: str | None = None, model: str | None = None, *, session=None,
                 timeout: float = 25.0):
        self.api_key = (api_key if api_key is not None else
                        os.environ.get("GEMINI_API_KEY") or os.environ.get("GOOGLE_API_KEY") or "").strip()
        self.model = (model or os.environ.get("GEMINI_CHAT_MODEL") or "gemini-3.5-flash-lite").strip()
        self.http = session or requests.Session()
        self.timeout = timeout
        # Gemini refuses Azure East Asia (Hong Kong); production calls go
        # through the Japan East relay (web/gemini_relay), which holds the
        # key and accepts only the shared relay token (Task 124).
        self.relay_url = (os.environ.get("GEMINI_RELAY_URL") or "").strip().rstrip("/")
        self.relay_token = (os.environ.get("GEMINI_RELAY_TOKEN") or "").strip()
        self._no_stream_until = 0.0

    @property
    def configured(self) -> bool:
        if self.relay_url:
            return bool(self.relay_token and self.model)
        return bool(self.api_key and self.model)

    def _request(self, body: dict, timeout: float):
        if self.relay_url:
            return self.http.post(f"{self.relay_url}/v1/generate/{self.model}",
                                  headers={"X-Relay-Token": self.relay_token}, json=body,
                                  timeout=timeout)
        return self.http.post(_ENDPOINT.format(model=self.model),
                              headers={"x-goog-api-key": self.api_key}, json=body,
                              timeout=timeout)

    @staticmethod
    def _body(system: str, contents: list[dict], tools: list[dict] | None, temperature: float,
              max_tokens: int, tool_mode: str) -> dict:
        body = {
            "systemInstruction": {"parts": [{"text": system}]},
            "contents": contents,
            "generationConfig": {"temperature": temperature, "maxOutputTokens": max_tokens},
        }
        if tools:
            body["tools"] = [{"functionDeclarations": tools}]
            body["toolConfig"] = {"functionCallingConfig": {"mode": tool_mode}}
        return body

    def stream(self, *, system: str, contents: list[dict], tools: list[dict] | None = None,
               temperature: float = 0.4, max_tokens: int = 1024, tool_mode: str = "AUTO",
               timeout: float | None = None):
        """QA 164: the answer as the model writes it. Yields ``("text", delta)``
        and ends with ``("parts", parts)``: the same parts ``generate`` returns
        (one text part, then each functionCall part verbatim, thoughtSignature
        included, as Gemini 3 needs them echoed back).

        A relay without the stream operation, or a stream that fails before
        any text, falls back to ``generate`` (the whole text in one delta). A
        relay that buffers simply delivers every delta at the end."""
        if not self.configured:
            raise GeminiUnavailable("notConfigured")
        budget = self.timeout if timeout is None else max(1.0, min(self.timeout, timeout))
        started = time.monotonic()
        if time.monotonic() < self._no_stream_until:
            yield from self._whole(system, contents, tools, temperature, max_tokens, tool_mode, budget)
            return
        body = self._body(system, contents, tools, temperature, max_tokens, tool_mode)
        try:
            if self.relay_url:
                response = self.http.post(f"{self.relay_url}/v1/stream/{self.model}",
                                          headers={"X-Relay-Token": self.relay_token}, json=body,
                                          timeout=(min(10.0, budget), budget), stream=True)
            else:
                response = self.http.post(_STREAM_ENDPOINT.format(model=self.model),
                                          headers={"x-goog-api-key": self.api_key}, json=body,
                                          timeout=(min(10.0, budget), budget), stream=True)
        except requests.RequestException:
            yield from self._whole(system, contents, tools, temperature, max_tokens, tool_mode,
                                   budget - (time.monotonic() - started))
            return
        if response.status_code in (404, 405):
            response.close()
            self._no_stream_until = time.monotonic() + STREAM_RETRY_SECONDS
            yield from self._whole(system, contents, tools, temperature, max_tokens, tool_mode,
                                   budget - (time.monotonic() - started))
            return
        if response.status_code != 200:
            response.close()
            if response.status_code == 429:
                raise GeminiUnavailable("rateLimited")
            if response.status_code in (500, 503):
                yield from self._whole(system, contents, tools, temperature, max_tokens, tool_mode,
                                       budget - (time.monotonic() - started))
                return
            raise GeminiUnavailable(f"http{response.status_code}")
        text, signature, calls, sent = [], None, [], False
        # QA 173: every chunk carries the running totals; the last one counts.
        usage = None
        # QA 170 R-01: an event stream without a charset is decoded as ISO-8859-1
        # by requests, which garbled Vietnamese and hid the "GỢI Ý:" line.
        response.encoding = "utf-8"
        try:
            for raw in response.iter_lines(decode_unicode=True):
                if time.monotonic() - started > budget:
                    raise GeminiUnavailable("timeout")
                if not raw or not raw.startswith("data:"):
                    continue
                try:
                    chunk = json.loads(raw[5:].strip())
                    if isinstance(chunk.get("usageMetadata"), dict):
                        usage = chunk["usageMetadata"]
                    candidate = (chunk.get("candidates") or [{}])[0]
                    parts = (candidate.get("content") or {}).get("parts") or []
                except (ValueError, AttributeError, IndexError):
                    continue
                for part in parts:
                    if not isinstance(part, dict) or part.get("thought"):
                        continue
                    if isinstance(part.get("functionCall"), dict):
                        calls.append(part)
                    elif "text" in part:
                        if part.get("thoughtSignature") and not signature:
                            signature = part["thoughtSignature"]
                        delta = str(part.get("text") or "")
                        if delta:
                            text.append(delta)
                            sent = True
                            yield ("text", delta)
        except requests.RequestException as error:
            if not sent and not calls:
                yield from self._whole(system, contents, tools, temperature, max_tokens, tool_mode,
                                       budget - (time.monotonic() - started))
                return
            raise GeminiUnavailable("network") from error
        finally:
            response.close()
        _record_usage(usage)
        merged = []
        if text or signature:
            part = {"text": "".join(text)}
            if signature:
                part["thoughtSignature"] = signature
            merged.append(part)
        yield ("parts", merged + calls)

    def _whole(self, system, contents, tools, temperature, max_tokens, tool_mode, left):
        parts = self.generate(system=system, contents=contents, tools=tools, temperature=temperature,
                              max_tokens=max_tokens, tool_mode=tool_mode, timeout=max(1.0, left))
        text = "".join(str(p.get("text") or "") for p in parts if "text" in p)
        if text:
            yield ("text", text)
        yield ("parts", parts)

    def generate(self, *, system: str, contents: list[dict], tools: list[dict] | None = None,
                 temperature: float = 0.4, max_tokens: int = 1024, tool_mode: str = "AUTO",
                 timeout: float | None = None, response_mime_type: str | None = None) -> list[dict]:
        """Return the first candidate's parts ({"text"} / {"functionCall"}).

        ``timeout`` is what is left of the chat turn's overall budget;
        ``tool_mode="NONE"`` forces a text answer (last round)."""
        if not self.configured:
            raise GeminiUnavailable("notConfigured")
        budget = self.timeout if timeout is None else max(1.0, min(self.timeout, timeout))
        started = time.monotonic()
        body = {
            "systemInstruction": {"parts": [{"text": system}]},
            "contents": contents,
            "generationConfig": {"temperature": temperature, "maxOutputTokens": max_tokens},
        }
        if response_mime_type:
            # QA 135: the dashboard reader asks for a JSON answer.
            body["generationConfig"]["responseMimeType"] = response_mime_type
        if tools:
            body["tools"] = [{"functionDeclarations": tools}]
            body["toolConfig"] = {"functionCallingConfig": {"mode": tool_mode}}
        response = None
        for attempt in range(2):
            left = budget - (time.monotonic() - started)
            if left < 1.0:
                if response is None:
                    raise GeminiUnavailable("timeout")
                break
            try:
                response = self._request(body, left)
            except requests.RequestException as error:
                if attempt:
                    raise GeminiUnavailable("network") from error
                continue
            # A model call has no side effects: one retry on a busy backend.
            if response.status_code not in (500, 503) or attempt:
                break
            time.sleep(0.8)
        if response.status_code == 429:
            raise GeminiUnavailable("rateLimited")
        if response.status_code != 200:
            raise GeminiUnavailable(f"http{response.status_code}")
        try:
            data = response.json()
            candidate = (data.get("candidates") or [])[0]
            parts = (candidate.get("content") or {}).get("parts") or []
        except (ValueError, IndexError, AttributeError) as error:
            raise GeminiUnavailable("malformed") from error
        if not isinstance(parts, list):
            raise GeminiUnavailable("malformed")
        _record_usage(data.get("usageMetadata"))
        return [part for part in parts if isinstance(part, dict)]
