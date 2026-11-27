"""JSON-RPC stdio transport for native CLI adapters."""
from __future__ import annotations

import itertools
import json
import queue
import subprocess
import threading


class RPCError(RuntimeError):
    def __init__(self, code):
        self.code = code
        super().__init__(f"CLI 协议请求失败（{code}）。")


class StdioRPC:
    def __init__(self, command, on_message):
        self._ids = itertools.count(1)
        self._pending = {}
        self._lock = threading.Lock()
        self._process = subprocess.Popen(
            command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            text=True, encoding="utf-8", errors="replace", bufsize=1,
        )
        self._reader = threading.Thread(target=self._read, args=(on_message,), daemon=True)
        self._reader.start()

    @property
    def alive(self):
        return self._process.poll() is None

    def _read(self, on_message):
        try:
            for line in self._process.stdout:
                try:
                    message = json.loads(line)
                except ValueError:
                    continue
                if not isinstance(message, dict):
                    continue
                if "method" in message:
                    try:
                        on_message(message)
                    except (TypeError, ValueError, KeyError, RuntimeError, OSError):
                        if "id" in message:
                            try:
                                self.reject(message["id"])
                            except (RuntimeError, OSError):
                                pass
                elif "id" in message:
                    with self._lock:
                        pending = self._pending.get(message["id"])
                    if pending is not None:
                        pending.put(message)
        finally:
            with self._lock:
                for pending in self._pending.values():
                    pending.put({"error": {"code": "disconnected"}})
            self._process.stdout.close()
            on_message({"method": "tokenboard/transportClosed"})

    def _write(self, message):
        with self._lock:
            if not self.alive:
                raise RuntimeError("CLI 进程已退出。")
            try:
                self._process.stdin.write(json.dumps({"jsonrpc": "2.0", **message}, ensure_ascii=False) + "\n")
                self._process.stdin.flush()
            except (OSError, ValueError) as exc:
                raise RuntimeError("CLI 连接已关闭。") from exc

    def request(self, method, params, *, timeout=10):
        key = next(self._ids)
        pending = queue.Queue()
        with self._lock:
            self._pending[key] = pending
        try:
            self._write({"id": key, "method": method, "params": params})
            try:
                response = pending.get(timeout=timeout)
            except queue.Empty as exc:
                raise RuntimeError("CLI 响应超时。") from exc
            if "error" in response:
                raise RPCError(response["error"].get("code", "unknown"))
            return response.get("result") or {}
        finally:
            with self._lock:
                self._pending.pop(key, None)

    def notify(self, method, params=None):
        self._write({"method": method, "params": params or {}})

    def reply(self, request_id, result):
        self._write({"id": request_id, "result": result})

    def reject(self, request_id):
        self._write({"id": request_id, "error": {"code": -32601, "message": "Unsupported client request"}})

    def close(self):
        if self.alive:
            self._process.terminate()
            try:
                self._process.wait(timeout=2)
            except subprocess.TimeoutExpired:
                self._process.kill()
                self._process.wait()
        self._process.stdin.close()
        self._reader.join(timeout=2)
