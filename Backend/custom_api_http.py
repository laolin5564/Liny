"""Single-endpoint JSON/SSE transport. Only HTTP headers carry the profile key."""

from __future__ import annotations

import contextlib
import http.client
import json
import os
import queue
import socket
import ssl
import threading
from urllib.parse import quote, urlsplit

from provider_stream import PublicError

_SYSTEM_CA = "/etc/ssl/cert.pem"


def tls_context():
    """The bundled OpenSSL may point into a Homebrew tree absent on another Mac."""
    context = ssl.create_default_context()
    if (
        not context.cert_store_stats()["x509_ca"]
        and not os.environ.get("SSL_CERT_FILE")
        and not os.environ.get("SSL_CERT_DIR")
        and os.path.isfile(_SYSTEM_CA)
    ):
        context.load_verify_locations(cafile=_SYSTEM_CA)
    context.set_alpn_protocols(["http/1.1"])
    return context


class Steered(Exception):
    """A newer instruction is pending in the worker's durable inbox."""


def _headers(profile, writing):
    headers = {"Accept": "application/json"}
    if writing:
        headers["Content-Type"] = "application/json"
        if profile["stream"]:
            headers["Accept"] = "text/event-stream, application/json"
    protocol = profile["protocol"]
    if protocol == "anthropic":
        headers["anthropic-version"] = "2023-06-01"
    if key := profile["apiKey"]:
        if protocol == "anthropic":
            headers["x-api-key"] = key
        elif protocol == "gemini":
            headers["x-goog-api-key"] = key
        else:
            headers["Authorization"] = "Bearer " + key
    return headers


def _failure(status):
    if 300 <= status < 400:
        detail = "接口返回重定向，请填写最终的 API 地址。"
    elif status in (401, 403):
        detail = "请检查 API 密钥和模型访问权限。"
    elif status == 404:
        detail = "找不到接口，请核对 API 地址、版本前缀和模型 ID。"
    elif status in (400, 422):
        detail = "请检查协议、模型 ID、附件和工具调用设置。"
    elif status == 429:
        detail = "请求过于频繁或额度不足，请检查账户。"
    else:
        detail = "请检查接口服务状态。"
    return PublicError(f"模型接口请求失败（HTTP {status}）。{detail}")


@contextlib.contextmanager
def request(profile, path, body=None, connected=None):
    url = urlsplit(profile["baseURL"])
    target = quote(url.path, safe="/%:@!$&'()*+,;=-._~") + path
    transport = http.client.HTTPSConnection if url.scheme == "https" else http.client.HTTPConnection
    try:
        tls = {"context": tls_context()} if url.scheme == "https" else {}
        # Explicitly pass the default port for unbracketed IPv6 hostnames.
        port = url.port or (443 if tls else 80)
        with contextlib.closing(transport(url.hostname, port, timeout=180 if body else 20, **tls)) as client:
            if connected:
                client.connect()
                connected(client.sock)
            # HTTPConnection never follows redirects with the original credentials.
            client.request("POST" if body else "GET", target, body, _headers(profile, bool(body)))
            with client.getresponse() as response:
                if response.status != 200:
                    raise _failure(response.status)
                yield response
    except ssl.SSLCertVerificationError:
        raise PublicError("无法验证模型接口的 TLS 证书，请检查域名和信任证书。") from None
    except (OSError, http.client.HTTPException):
        raise PublicError("无法连接模型接口，请检查地址、网络和服务状态。") from None


def _packets(response):
    # A compatible local server may ignore stream=true and return ordinary JSON.
    # Inspect the first nonempty line rather than trusting its content type.
    streaming = False
    pending = b""
    for raw in response:
        line = raw.strip().removeprefix(b"\xef\xbb\xbf")
        if not line:
            if pending:
                raise ValueError
            continue
        if not streaming and line.startswith((b"{", b"[")):
            packet = json.loads(line + response.read())
            yield from packet if isinstance(packet, list) else (packet,)
            return
        streaming = True
        if not line.startswith(b"data:"):
            continue
        data = pending + line[5:].strip()
        if not data:
            continue
        if data == b"[DONE]":
            return
        try:
            event = json.loads(data)
        except ValueError:
            # An SSE frame can contain multiple data lines.
            pending = data + b"\n"
            continue
        pending = b""
        yield event
    if pending:
        raise ValueError


def events(profile, path, payload, cancelled, steered):
    """Keep stop and steering responsive during DNS, headers and idle streams."""
    body = json.dumps(payload, ensure_ascii=False, separators=(",", ":"), allow_nan=False).encode()
    packets = queue.SimpleQueue()
    closed = threading.Event()
    sock = None

    def connected(connection):
        nonlocal sock
        sock = connection
        if closed.is_set():
            raise Steered

    def read():
        try:
            with request(profile, path, body, connected) as response:
                for packet in _packets(response):
                    if closed.is_set():
                        return
                    if not isinstance(packet, dict) or packet.get("error") or packet.get("type") == "error":
                        raise ValueError
                    packets.put(packet)
        except PublicError as exc:
            packets.put(exc)
        except Steered:
            pass
        except (TypeError, ValueError, RecursionError):
            packets.put(PublicError("模型接口返回了无法解析的数据，请检查协议。"))
        finally:
            packets.put(None)

    try:
        if not cancelled() and not steered():
            threading.Thread(target=read, name="model-api-reader", daemon=True).start()
            while not cancelled() and not steered():
                try:
                    packet = packets.get(timeout=0.08)
                except queue.Empty:
                    continue
                if packet is None:
                    return
                if isinstance(packet, PublicError):
                    raise packet
                yield packet
        if cancelled():
            raise PublicError("本轮已停止。")
        raise Steered
    finally:
        # The reader owns close(), including when blocked in getresponse().
        closed.set()
        if sock is not None:
            with contextlib.suppress(OSError):
                sock.shutdown(socket.SHUT_RDWR)
