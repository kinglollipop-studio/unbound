#!/usr/bin/env python3
"""Synthetic loopback model and process helpers for opt-in package tests."""

import html
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
import re
import signal
import socket
import subprocess
import threading
import time
from contextlib import contextmanager


HOST = "127.0.0.1"


USAGE = {"prompt_tokens": 101, "completion_tokens": 11, "total_tokens": 112,
         "prompt_tokens_details": {"cached_tokens": 5},
         "completion_tokens_details": {"reasoning_tokens": 3}}


def engine_profile(model, providers, fixture_port):
    # Stock OpenCode discovers local servers in the background even when
    # every inference goes to a fixture. Opt out in this disposable profile.
    # Also route the three discovery endpoints back to our own HTTP server
    # so a missing opt-out is observable without contacting a real server.
    local = ("ollama", "lmstudio", "vllm")
    overrides = {name: {"settings": {"baseURL": f"http://{HOST}:{fixture_port}/discovery/{name}/v1"}}
                 for name in local}
    return {"share": "disabled", "model": model, "providers": {**providers, **overrides},
            "plugins": [f"-opencode.provider.{name}" for name in local]}


def wait_for(operation, description, seconds=15, *, interval=0.05):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        result = operation()
        if result:
            return result
        time.sleep(interval)
    raise TimeoutError(f"Timed out waiting for {description}")


def port():
    with socket.socket() as s:
        s.bind((HOST, 0))
        return s.getsockname()[1]


def stop_child(process):
    """Stop only the fixture's own process group and verify the child exited."""
    for sig in (signal.SIGTERM, signal.SIGKILL):
        if process.poll() is not None:
            return
        try:
            os.killpg(process.pid, sig)
        except (ProcessLookupError, PermissionError):
            # macOS can finish tearing down the group between poll and killpg.
            # Only a successful wait proves the process really exited.
            pass
        try:
            process.wait(timeout=5)
            return
        except subprocess.TimeoutExpired:
            continue
    raise RuntimeError("Sandboxed fixture did not stop")


class Truncated(str):
    """A partial model response that makes OpenCode continue the same execution."""


class ContinuousReply:
    """Timed deltas in one normal streaming provider response."""

    interval = 8

    def __init__(self, seconds):
        self.segments = [
            (offset, ("\n" if index else "") + f"Checkpoint {index + 1:04d} confirmed.")
            for index, offset in enumerate(range(0, seconds, self.interval))
        ] + [(seconds, "\nFinal marker: continuous-turn-complete.")]
        self.started = None
        self.sent = []
        self.flushed = 0
        self.cancel = threading.Event()
        self.finished = threading.Event()

    def deltas(self):
        self.started = time.monotonic()
        for index, (offset, text) in enumerate(self.segments):
            if self.cancel.wait(max(0, self.started + offset - time.monotonic())):
                return
            self.sent.append(time.monotonic())
            yield {"content": text} if index else {"role": "assistant", "content": text}


class ContentFiltered:
    """A synthetic provider finish with no generated text."""


class Models(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, local_model="first"):
        super().__init__((HOST, 0), Handler)
        self.local_model = local_model
        self.same_provider = False
        self.additional_models = ()
        self.pending = {}
        self.calls = []
        self.gates = {}
        self.lock = threading.Lock()
        self.answer = None
        self.observe_request = None
        self.usage_for_request = lambda body: USAGE
        self.local_offline = threading.Event()
        self.public_fixture_requests = []
        self.discovery_requests = []

    def config(self, name):
        inputs = ["text", "image"] if name == self.local_model else ["text"]
        return {"name": name, "env": ["UNBOUND_FIXTURE_KEY"],
                "package": "@opencode/ai/providers/openai-compatible",
                "settings": {"baseURL": f"http://{HOST}:{self.server_port}/{name}/v1", "apiKey": "synthetic"},
                "models": {name: {"name": name, "limit": {"context": 65536, "output": 8192},
                                  "capabilities": {"tools": True, "input": inputs, "output": ["text"]},
                                  "variants": [{"id": "medium", "body": {"fixture_effort": "medium"}}]}}}

    def queue(self, marker, name, args):
        with self.lock:
            self.pending[marker] = (name, args)

    @contextmanager
    def hold(self, token):
        entered, release = threading.Event(), threading.Event()
        with self.lock:
            self.gates[token] = (entered, release)
        try:
            yield entered
        finally:
            release.set()
            with self.lock:
                self.gates.pop(token, None)

    def reply(self, body):
        messages = body["messages"]
        context = json.dumps(messages)
        names = {t["function"]["name"] for t in body.get("tools", [])}
        with self.lock:
            gate = next((g for token, g in self.gates.items() if token in json.dumps(messages[-1])), None)
        if gate:
            gate[0].set()
            gate[1].wait(12)
        with self.lock:
            self.calls.append((body["model"], body.get("fixture_effort"), context, messages[-1]))
            i = len(self.calls)
            for marker, (name, args) in self.pending.items():
                if marker in context and name in names:
                    del self.pending[marker]
                    if callable(args):
                        args = args(body)
                    tool = {"index": 0, "id": f"call_{i}", "type": "function",
                            "function": {"name": name, "arguments": json.dumps(args)}}
                    return i, {"role": "assistant", "tool_calls": [tool]}, "tool_calls"
            text = self.answer(body) if self.answer else None
        if isinstance(text, ContentFiltered):
            return i, {"role": "assistant"}, "content_filter"
        finish = "length" if isinstance(text, Truncated) else "stop"
        return i, {"role": "assistant", "content": text or f"Fixture reply {i}."}, finish

    def saw(self, model, marker, *earlier):
        level = "medium" if model == "second" else None
        return any(m == model and effort == level and marker in text and all(v in text for v in earlier)
                   for m, effort, text, _ in self.calls)

    def context(self, marker):
        return next(text for _, _, text, _ in self.calls if marker in text)

    def current_entry(self, marker, key):
        # Native sessions preserve historical system updates. Verify the last
        # value of this key in the actual model request, not the first match.
        pattern = re.compile(r'<context key="' + re.escape(key) + r'">(.*?)</context>', re.S)
        for message in reversed(json.loads(self.context(marker))):
            body = message["content"]
            if not isinstance(body, str):
                continue
            if message["role"] == "user" and body.startswith("<system-update>"):
                body = html.unescape(body)
            elif message["role"] != "system":
                continue
            match = pattern.search(body)
            if match:
                return match.group(1)
        raise AssertionError(f"Missing instruction entry for {key}")

    def tool_result(self, marker, value):
        return any(marker in text and last.get("role") == "tool" and value in json.dumps(last)
                   for _, _, text, last in self.calls)

    def result_json(self, marker):
        # Examine the receipt actually fed to the next model step by OpenCode.
        output = next(last["content"] for _, _, text, last in self.calls
                      if marker in text and last["role"] == "tool")
        return json.loads(output)


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_GET(self):
        if self.path.startswith("/discovery/") or self.path in ("/health", "/api/tags", "/v1/models"):
            self.server.discovery_requests.append(self.path)
            self.send_error(404)
            return
        if self.path in ("/fixture-listing", "/fixture-listing-unavailable"):
            self.server.public_fixture_requests.append(self.path)
            if self.path.endswith("-unavailable"):
                self.send_error(503)
                return
            self.send_response(200)
            self.send_header("Content-Type", "text/html")
            self.end_headers()
            self.wfile.write(b"<h1>Portable keyboard listing</h1><p>Asking price: $42.</p>"
                             b"<p>Seller says every key works.</p>")
            return
        # Only discovery goes down. Leave POST observable so the test also
        # catches a local submission made despite the outage.
        if self.path.startswith(f"/{self.server.local_model}/") and self.server.local_offline.is_set():
            self.send_error(503)
            return
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        names = [self.server.local_model] + (["second", *self.server.additional_models] if self.server.same_provider else [])
        self.wfile.write(json.dumps({"object": "list", "data": [{"id": name} for name in names]}).encode())

    def do_POST(self):
        raw_request = self.rfile.read(int(self.headers["Content-Length"]))
        body = json.loads(raw_request)
        model = body.get("model")
        endpoint = self.server.local_model if self.server.same_provider else model
        if model not in (self.server.local_model, "second", *self.server.additional_models) or self.path != f"/{endpoint}/v1/chat/completions":
            self.send_error(400)
            return
        if self.server.observe_request is not None:
            self.server.observe_request(body, len(raw_request))
        rate_wait = getattr(self.server, "rate_wait", None)
        if rate_wait and (delay := rate_wait(body)):
            raw = b'{"error":{"type":"rate_limit_error","code":"rate_limit_exceeded","message":"synthetic wait detail"}}'
            self.send_response(429)
            self.send_header("Retry-After", str(delay))
            self.send_header("Content-Length", str(len(raw)))
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(raw)
            return
        i, message, finish = self.server.reply(body)
        stream = body.get("stream", False)
        current = json.dumps(body["messages"][-1])
        if "remember-sparrows" in current:
            time.sleep(0.20)  # Before the first token, not between SSE frames.

        def chunk(data, reason=None):
            usage = ({"usage": self.server.usage_for_request(body)}
                     if reason and "remember-minnows" not in current else {})
            return json.dumps({**usage, "id": f"chatcmpl-fixture{i}", "created": int(time.time()), "model": model,
                               "object": "chat.completion.chunk" if stream else "chat.completion",
                               "choices": [{"index": 0, "delta" if stream else "message": data,
                                            "finish_reason": reason}]})

        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream" if stream else "application/json")
        self.end_headers()
        try:
            if stream:
                content = message.get("content")
                continuous = isinstance(content, ContinuousReply)
                deltas = content.deltas() if continuous else (message,)
                for delta in deltas:
                    self.wfile.write(f"data: {chunk(delta)}\n\n".encode())
                    self.wfile.flush()
                    if continuous:
                        content.flushed += 1
                if continuous and content.cancel.is_set():
                    return
                for part in (chunk({}, finish), "[DONE]"):
                    self.wfile.write(f"data: {part}\n\n".encode())
                    self.wfile.flush()
                if continuous:
                    content.finished.set()
            else:
                self.wfile.write(chunk(message, finish).encode())
        except (BrokenPipeError, ConnectionResetError):
            pass
