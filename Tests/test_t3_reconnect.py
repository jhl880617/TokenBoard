"""用本机 HTTP 和 WebSocket 模拟短暂故障及握手卡住，不需要真实 T3。"""
import base64
import hashlib
import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import time
from contextlib import ExitStack
import unittest


def answered_question(key, run, ordinal):
    return {"id": f"card-{key}", "type": "user_input_request", "ordinal": ordinal,
            "status": "completed", "runId": run, "requestId": key,
            "questions": [{"id": "kind", "question": "Which fixture?"}],
            "questionAnswer": {"requestId": key, "answers": {"kind": "sample"}}}


def answer_bubble(key, run, ordinal):
    return {"id": f"bubble-{key}", "type": "user_message", "ordinal": ordinal,
            "status": "completed", "runId": run, "messageId": f"async-answer:{key}", "text": "sample"}


class Host(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        self.server.attempts += 1
        if self.server.mode == "silent" and self.server.attempts == 2:
            self.server.silent_retry_at = time.monotonic()
        if self.server.mode == "warmShellPermission" and self.server.attempts > 1:
            self.send_error(403)
            return
        if self.server.mode in ("healthy", "handover") and self.server.attempts == 2:
            time.sleep(0.16)
        if self.server.mode == "stall" and self.server.attempts == 2:
            self.server.hedge_requested.set()
        if self.server.mode == "backup":
            if self.server.attempts == 1 and not self.server.primary_shell_waiting.wait(3):
                self.send_error(503, "fixture did not observe the stalled primary shell")
                return
            if (self.server.attempts == 2 and self.server.race_late
                    and not self.server.hedge_requested.wait(3)):
                self.send_error(503, "fixture did not observe the delayed hedge")
                return
        if self.server.mode == "normal" and self.server.attempts in (1, 2, 3, 8):
            self.send_error(503)
            return
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b'{"ticket":"test"}')

    def send_frame(self, reply):
        data = json.dumps(reply, separators=(",", ":")).encode()
        size = len(data)
        header = bytes([129, size]) if size < 126 else b"\x81\x7e" + size.to_bytes(2, "big")
        self.wfile.write(header + data)

    def do_GET(self):
        key = self.headers.get("Sec-WebSocket-Key")
        if not key:
            if self.server.mode == "asyncAnswers" and self.path.startswith("/api/orchestration/threads/focused/history?"):
                assert self.path.endswith("cursor=before-cards")
                assert self.headers.get("Authorization") == "Bearer test"
                self.server.history_reads += 1
                body = json.dumps({"items": [{"item": answered_question("older", "run-5", 0)}],
                                   "hasMoreHistory": False, "nextCursor": None}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return
            if self.server.mode == "protocol" and self.path.startswith("/api/orchestration/threads/focused/history?"):
                assert self.path.endswith("cursor=before-answer")
                if self.headers.get("Authorization") != "Bearer test":
                    self.send_error(401)
                    return
                body = json.dumps({"items": [
                    {"item": {"id": "older", "type": "user_message", "text": "earlier", "ordinal": 0}},
                    {"item": {"id": "answer", "type": "assistant_message", "text": "stale", "ordinal": 1}},
                ], "hasMoreHistory": False, "nextCursor": None}).encode()
                self.server.history_reads += 1
                time.sleep(0.12)  # Keep the first read in flight while the other asks for the same cursor.
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return
            if self.server.mode == "protocol" and self.path == "/api/assets/fixture.pdf":
                if self.headers.get("Authorization") != "Bearer test":
                    self.send_error(401)
                    return
                body = b"%PDF-1.7 mock file"
                self.send_response(200)
                self.send_header("Content-Type", "application/pdf")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return
            self.send_error(404)
            return
        digest = hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode())
        self.protocol_version = "HTTP/1.1"
        self.send_response(101)
        self.send_header("Upgrade", "websocket")
        self.send_header("Connection", "Upgrade")
        self.send_header("Sec-WebSocket-Accept", base64.b64encode(digest.digest()).decode())
        self.end_headers()
        mode = self.server.mode
        attempt = self.server.attempts
        stalled = mode == "stall" or (mode == "normal" and attempt == 5)
        subscriptions = {}
        try:
            while True:
                header = self.rfile.read(2)
                if len(header) != 2 or header[0] & 15 == 8:
                    return
                size = header[1] & 127
                if size == 126:
                    size = int.from_bytes(self.rfile.read(2), "big")
                mask = self.rfile.read(4)
                payload = bytes(b ^ mask[i % 4] for i, b in enumerate(self.rfile.read(size)))
                msg = json.loads(payload)
                if mode.startswith("warmShell") and msg.get("_tag") == "Request":
                    tag, req, value = msg["tag"], msg["id"], msg["payload"]
                    def chunk(*values):
                        self.send_frame({"_tag": "Chunk", "requestId": req, "values": values})
                    if tag == "orchestration.subscribeShell":
                        cursor = value.get("afterSequence")
                        self.server.resume_cursors.append(cursor)
                        asked_for_marker = value.get("requestCompletionMarker") is True
                        self.server.resume_marker_requests.append(asked_for_marker)
                        if mode == "warmShellOld" and asked_for_marker:
                            self.send_frame({"_tag":"Exit","requestId":str(req),"exit":{
                                "_tag":"Failure","cause":[{"_tag":"Fail","error":{"message":"Unknown marker argument"}}]}})
                            continue
                        if cursor is None:
                            title = "Original" if attempt == 1 else "Fresh"
                            snapshot = {"kind": "snapshot", "snapshot": {"snapshotSequence": 10 if attempt == 1 else 31,
                                        "threads": [{"id": "focused", "title": title}], "projects": []}}
                            if asked_for_marker:
                                chunk(snapshot, {"kind": "synchronized"})
                            else:
                                chunk(snapshot)
                            continue
                        assert asked_for_marker and cursor == 10 and attempt == 2
                        if mode == "warmShellRejected":
                            self.send_frame({"_tag": "Exit", "requestId": str(req), "exit": {
                                "_tag":"Failure", "cause":[{"_tag":"Fail", "error":{"message":"Replay not available"}}]}})
                            continue
                        if mode == "warmShellUnchanged":
                            time.sleep(0.45)
                            chunk({"kind":"synchronized"})
                            continue
                        patch = {"kind":"thread.patched","sequence":13,"location":"active",
                                 "threadId":"missing" if mode == "warmShellFallback" else "focused",
                                 "patch":{"title":"Replayed"}}
                        chunk(patch)
                        if mode == "warmShellReplay":
                            time.sleep(0.45)
                            chunk({"kind":"synchronized","throughSequence":15})
                    elif tag == "subscribeServerConfig":
                        chunk({"config":{"providers":[]}})
                    elif tag == "server.getUsageSummary":
                        assert attempt == 1
                        self.send_frame({"_tag":"Exit","requestId":str(req),
                                         "exit":{"_tag":"Success","value":{"result":"drop"}}})
                        time.sleep(0.1)
                        return
                    continue
                if mode == "bulk" and msg.get("_tag") == "Request":
                    tag, req = msg["tag"], msg["id"]
                    def chunk(value):
                        self.send_frame({"_tag": "Chunk", "requestId": req, "values": [value]})
                    def ok(value):
                        self.send_frame({"_tag": "Exit", "requestId": str(req),
                                         "exit": {"_tag": "Success", "value": value}})
                    if tag == "orchestration.subscribeShell":
                        rows = [{"id":"ready","status":"idle"}, {"id":"held","status":"idle"},
                                {"id":"busy","status":"running","activeRunId":"already-running"}]
                        chunk({"kind":"snapshot","snapshot":{"threads":rows,"projects":[]}})
                    elif tag == "subscribeServerConfig":
                        chunk({"config":{"providers":[]}})
                    elif tag == "orchestration.getThreadProjection":
                        id = msg["payload"]["threadId"]
                        assert id in ("ready", "held") and msg["payload"]["fields"] == ["runs","runtimeRequests"]
                        self.server.projection_reads.append(id)
                        ok({"runs": [] if id == "ready" else [{"id":"waiting","status":"queued"}], "runtimeRequests":[]})
                    elif tag == "orchestration.dispatchCommand":
                        value = msg["payload"]
                        assert value["threadId"] == "ready" and value["type"] == "thread.settle"
                        self.server.mutations.append(value)
                        ok({"sequence": 1})
                    continue
                if mode == "shellDeltas" and msg.get("_tag") == "Request":
                    tag, req = msg["tag"], msg["id"]
                    def chunk(sub, value):
                        self.send_frame({"_tag": "Chunk", "requestId": sub, "values": [value]})
                    if tag == "orchestration.subscribeShell":
                        assert msg["payload"].get("acceptShellDeltas") is True
                        self.server.shell_count += 1
                        subscriptions["shell"] = req
                        recovered = self.server.shell_count > 1
                        chunk(req, {"kind": "snapshot", "snapshot": {"snapshotSequence": 30 if recovered else 10,
                              "threads": [{"id": "focused", "title": "Recovered" if recovered else "Original",
                                           "projectId": "root", "snoozedUntil": "2026-12-15T00:00:00Z",
                                           "modelSelection": {"instanceId":"codex", "model":"fixture"}}],
                              "projects": [{"id": "root", "workspaceRoot": "/fixture"}]}})
                    elif tag == "subscribeServerConfig":
                        chunk(req, {"config": {"providers": []}})
                    elif tag == "server.getUsageSummary":
                        self.send_frame({"_tag": "Exit", "requestId": str(req),
                                         "exit": {"_tag": "Success", "value": {"result": "ok"}}})
                        self.server.shell_stage += 1
                        sub = subscriptions["shell"]
                        if self.server.shell_stage == 1:
                            chunk(sub, {"kind": "thread.patched", "sequence": 12, "location": "active", "threadId": "focused",
                                        "patch": {"title": "Patched", "snoozedUntil": None}})
                            chunk(sub, {"kind": "cursor", "sequence": 15})
                            chunk(sub, {"kind": "thread.patched", "sequence": 13, "location": "active", "threadId": "focused",
                                        "patch": {"title": "Stale"}})
                        else:
                            chunk(sub, {"kind": "thread.patched", "sequence": 21, "location": "active", "threadId": "missing",
                                        "patch": {"title": "No base"}})
                            chunk(sub, {"kind": "thread.patched", "sequence": 22, "location": "active", "threadId": "focused",
                                        "patch": {"title": "Invalidated generation"}})
                    continue
                if mode == "queue" and msg.get("_tag") == "Request":
                    tag, request_id = msg["tag"], msg["id"]
                    thread = {"id": "focused", "title": "Queue fixture"}
                    def chunk(request, value):
                        self.send_frame({"_tag": "Chunk", "requestId": request, "values": [value]})
                    def ok(value):
                        self.send_frame({"_tag": "Exit", "requestId": str(request_id),
                                         "exit": {"_tag": "Success", "value": value}})
                    def event(kind, payload):
                        self.server.queue_seq += 1
                        chunk(subscriptions["thread"], {"kind": "event", "sequence": self.server.queue_seq,
                              "event": {"type": kind, "payload": payload}})
                    def run(letter, position, status="queued"):
                        return {"id": letter, "userMessageId": "message-" + letter,
                                "status": status, "queuePosition": position, "ordinal": ord(letter)}
                    def message(letter, text):
                        return {"id": "message-" + letter, "runId": letter, "role": "user", "text": text}
                    def item(letter):
                        return {"id": "item-" + letter, "messageId": "message-" + letter,
                                "runId": letter, "type": "user_message", "inputIntent": "queued_turn",
                                "text": "same prompt", "ordinal": ord(letter)}
                    if tag == "orchestration.subscribeShell":
                        chunk(request_id, {"kind": "snapshot", "snapshot": {"threads": [thread], "projects": []}})
                    elif tag == "subscribeServerConfig":
                        chunk(request_id, {"config": {"providers": []}})
                    elif tag == "orchestration.subscribeThread":
                        subscriptions["thread"] = request_id
                        chunk(request_id, {"kind": "snapshot", "snapshotSequence": 1, "projection": {
                            "thread": thread, "runs": [run("a", 1)], "messages": [message("a", "same prompt")],
                            "turnItems": [item("a")]}})
                    elif tag == "server.getUsageSummary":
                        if not self.server.mutations:
                            event("run.created", run("b", 2))
                            event("message.updated", {**message("b", "same prompt"),
                                  "attachments": [{"kind": "image", "name": "fixture.png", "mimeType": "image/png"}]})
                            event("turn-item.updated", item("b"))
                        else:
                            event("run.updated", run("b", 2, "running"))
                        ok({"result": "ok"})
                    elif tag == "orchestration.dispatchCommand":
                        fields = msg["payload"]
                        assert fields["runId"] == "b"
                        self.server.mutations.append(fields)
                        if fields["type"] == "queued-run.start":
                            assert len(self.server.mutations) == 3 and "beforeRunId" not in fields
                            ok({"sequence": self.server.queue_seq + 1})
                            event("run.updated", run("b", 1, "running"))
                        else:
                            assert fields["type"] == "queued-run.reorder"
                            expected = "a" if len(self.server.mutations) == 1 else None
                            assert fields["beforeRunId"] == expected
                            ok({"sequence": self.server.queue_seq + 2})
                            time.sleep(0.12)
                            positions = (2, 1) if expected == "a" else (1, 2)
                            event("run.updated", run("a", positions[0]))
                            event("run.updated", run("b", positions[1]))
                    continue
                if mode == "hydrateRace" and msg.get("_tag") == "Request":
                    tag, req = msg["tag"], msg["id"]
                    thread = {"id": "focused", "status": "idle"}
                    tool = {"type": "command_execution", "status": "completed", "outputOmitted": True,
                            "updatedAt": "2026-12-17T01:00:00.000Z"}
                    def chunk(sub, value):
                        self.send_frame({"_tag": "Chunk", "requestId": sub, "values": [value]})
                    def finish(sub, value):
                        self.send_frame({"_tag": "Exit", "requestId": str(sub),
                                         "exit": {"_tag": "Success", "value": value}})
                    if tag == "orchestration.subscribeShell":
                        chunk(req, {"kind": "snapshot", "snapshot": {"threads": [thread], "projects": []}})
                    elif tag == "subscribeServerConfig":
                        chunk(req, {"config": {"providers": []}})
                    elif tag == "orchestration.subscribeThread":
                        subscriptions["thread"] = req
                        chunk(req, {"kind": "snapshot", "snapshotSequence": 1, "projection": {"thread": thread,
                              "turnItems": [{**tool, "id": "racing", "ordinal": 1},
                                            {**tool, "id": "settled", "ordinal": 2},
                                            {**tool, "id": "new-snapshot", "ordinal": 3},
                                            {**tool, "id": "omitted-update", "ordinal": 4}]}})
                    elif tag == "orchestration.getTurnItem":
                        item_id = msg["payload"]["itemId"]
                        self.server.hydrate_reads.append(item_id)
                        if item_id == "racing":
                            subscriptions["hydration"] = req
                            payload = {**tool, "id": "racing", "ordinal": 1, "outputOmitted": False,
                                       "output": "fresh live output", "updatedAt": "2026-12-17T01:00:01.000Z"}
                            chunk(subscriptions["thread"], {"kind": "event", "sequence": 2,
                                  "event": {"type": "turn-item.updated", "payload": payload}})
                            subscriptions["hydrated-id"] = "racing"
                        elif item_id == "settled":
                            finish(req, {"item": {**tool, "id": "settled", "ordinal": 2,
                                                  "outputOmitted": False, "output": "complete settled output"}})
                        elif item_id == "omitted-update":
                            subscriptions["hydration"] = req
                            updated = {**tool, "id": item_id, "ordinal": 4, "outputOmitted": True,
                                       "updatedAt": "2026-12-17T01:00:01.000Z"}
                            chunk(subscriptions["thread"], {"kind": "event", "sequence": 3,
                                  "event": {"type": "turn-item.updated", "payload": updated}})
                            subscriptions["hydrated-id"] = item_id
                        else:
                            assert item_id == "new-snapshot"
                            subscriptions["hydration"] = req
                            subscriptions["hydrated-id"] = item_id
                            current = {**tool, "id": item_id, "ordinal": 3, "outputOmitted": False,
                                       "updatedAt": "2026-12-17T01:00:02.000Z", "output": "new baseline output"}
                            chunk(subscriptions["thread"], {"kind": "snapshot", "snapshotSequence": 3, "projection": {
                                  "thread": thread, "turnItems": [current]}})
                    elif tag == "server.getUsageSummary":
                        assert "hydration" in subscriptions
                        item_id = subscriptions.pop("hydrated-id")
                        if item_id == "omitted-update":
                            finish(subscriptions.pop("hydration"), {"item": {**tool, "id": item_id,
                                   "ordinal": 4, "outputOmitted": False, "output": "complete after omitted update",
                                   "updatedAt": "2026-12-17T01:00:01.000Z"}})
                        else:
                            finish(subscriptions.pop("hydration"), {"item": {**tool, "id": item_id,
                                   "ordinal": 1 if item_id == "racing" else 3, "outputOmitted": False,
                                   "output": "old result captured before the event"}})
                        finish(req, {"result": "ok"})
                    continue
                if mode == "asyncAnswers" and msg.get("_tag") == "Request":
                    tag, req = msg["tag"], msg["id"]
                    thread = {"id": "focused", "status": "idle"}
                    def report(sub, value):
                        self.send_frame({"_tag": "Chunk", "requestId": sub, "values": [value]})
                    if tag == "orchestration.subscribeShell":
                        report(req, {"kind": "snapshot", "snapshot": {"threads": [thread], "projects": []}})
                    elif tag == "subscribeServerConfig":
                        report(req, {"config": {"providers": []}})
                    elif tag == "orchestration.subscribeThread":
                        subscriptions["thread"] = req
                        rows = [
                            answered_question("same", "run-1", 1), answer_bubble("same", "run-1", 2),
                            answered_question("later", "run-2", 3), answer_bubble("later", "run-3", 4),
                            answered_question("unbound", None, 5), answer_bubble("unbound", None, 6),
                            answer_bubble("late", "run-4", 8), answer_bubble("older", "run-5", 9),
                        ]
                        report(req, {"kind": "snapshot", "snapshotSequence": 1, "historyCursor": "before-cards",
                                     "hasMoreHistory": True, "projection": {"thread": thread, "turnItems": rows}})
                    elif tag == "server.getUsageSummary":
                        self.server.async_answer_stage += 1
                        stage = self.server.async_answer_stage
                        item = [answered_question("late", "run-4", 7), answered_question("late", "run-6", 7),
                                answer_bubble("late", "run-6", 8)][stage - 1]
                        report(subscriptions["thread"], {"kind": "event", "sequence": stage + 1,
                               "event": {"type": "turn-item.updated", "payload": item}})
                        self.send_frame({"_tag": "Exit", "requestId": str(req),
                                         "exit": {"_tag": "Success", "value": {"result": "ok"}}})
                    elif tag == "orchestration.dispatchCommand":
                        self.server.mutations.append(msg)
                    continue
                if mode == "legacyUnicode" and msg.get("_tag") == "Request":
                    tag, req = msg["tag"], msg["id"]
                    thread = {"id": "focused", "status": "idle"}
                    text = {"id": "answer", "type": "assistant_message", "ordinal": 1, "text": "👩",
                            "streaming": True, "status": "running"}
                    thinking = {"id": "thinking", "type": "reasoning", "ordinal": 2, "text": "e",
                                "streaming": True, "status": "running"}

                    def send_chunk(sub, value):
                        self.send_frame({"_tag": "Chunk", "requestId": sub, "values": [value]})

                    if tag == "orchestration.subscribeShell":
                        send_chunk(req, {"kind": "snapshot", "snapshot": {"threads": [thread], "projects": []}})
                    elif tag == "subscribeServerConfig":
                        send_chunk(req, {"config": {"providers": []}})
                    elif tag == "orchestration.subscribeThread":
                        subscriptions["thread"] = req
                        send_chunk(req, {"kind": "snapshot", "snapshotSequence": 1, "projection": {
                            "thread": thread, "turnItems": [text, thinking]}})
                    elif tag == "server.getUsageSummary":
                        self.server.legacy_unicode_stage += 1
                        stage = self.server.legacy_unicode_stage
                        with_file = {**text, "attachments": [{"type": "file", "id": "test-file",
                                     "name": "fixture.txt", "mimeType": "text/plain", "sizeBytes": 12}]}
                        with_reference = {**with_file, "ordinal": 3, "context": {
                            "records": [{"contextId": "code-reference", "kind": "file",
                                         "label": "Code reference", "filePath": "/fixture/file.swift"}]}}
                        value = [{**text, "text": "👩\u200d💻"}, {**thinking, "text": "e\u0301"},
                                 {**thinking, "text": "é!"},
                                 {**with_file, "text": "👩\u200d💻 ready"},
                                 {**with_file, "text": "👩\u200d💻 ready."},
                                 {**with_file, "text": "👩\u200d💻 ready. Again", "ordinal": 3},
                                 {**with_reference, "text": "👩\u200d💻 ready. Again, see"},
                                 {**with_reference, "text": "👩\u200d💻 ready. Again, see below"}][stage - 1]
                        value["updatedAt"] = f"2026-12-16T01:00:0{stage}.000Z"
                        send_chunk(subscriptions["thread"], {"kind": "event", "sequence": stage + 1,
                                   "event": {"type": "turn-item.updated", "payload": value}})
                        self.send_frame({"_tag": "Exit", "requestId": str(req),
                                         "exit": {"_tag": "Success", "value": {"result": "ok"}}})
                    continue
                if mode == "approvalRows" and msg.get("_tag") == "Request":
                    tag, req = msg["tag"], msg["id"]
                    thread = {"id": "focused", "title": "Fixture"}
                    request = {"id": "pending", "kind": "permission", "status": "pending"}
                    def chunk(sub, value):
                        self.send_frame({"_tag": "Chunk", "requestId": sub, "values": [value]})
                    if tag == "orchestration.subscribeShell":
                        chunk(req, {"kind": "snapshot", "snapshot": {"threads": [thread], "projects": []}})
                    elif tag == "subscribeServerConfig":
                        chunk(req, {"config": {"providers": []}})
                    elif tag == "orchestration.subscribeThread":
                        subscriptions["thread"] = req
                        chunk(req, {"kind": "snapshot", "snapshotSequence": 1, "projection": {
                              "thread": thread, "runtimeRequests": [request], "turnItems": []}})
                    elif tag == "server.getUsageSummary":
                        self.server.approval_stage += 1
                        stage = self.server.approval_stage
                        assert 1 <= stage <= 4
                        if stage == 4:
                            payload = {**request, "status": "resolved"}
                            kind = "runtime-request.updated"
                        else:
                            payload = {"id": "approval-item", "type": "approval_request", "ordinal": 1,
                                       "requestId": "pending" if stage < 3 else "another",
                                       "options": [{"decision": "decline" if stage == 1 else "acceptForSession"}]}
                            kind = "turn-item.updated"
                        chunk(subscriptions["thread"], {"kind": "event", "sequence": stage + 1,
                                                       "event": {"type": kind, "payload": payload}})
                        self.send_frame({"_tag": "Exit", "requestId": str(req),
                                         "exit": {"_tag": "Success", "value": {"result": "ok"}}})
                    elif tag == "orchestration.dispatchCommand":
                        self.server.mutations.append(msg)
                        raise AssertionError("read-only fixture must not send an approval")
                    continue
                if mode == "controls" and msg.get("_tag") == "Request":
                    tag = msg["tag"]
                    thread = {"id": "focused", "title": "Fixture", "projectId": "project",
                              "providerInstanceId": "gateway", "modelSelection": {
                                  "instanceId": "gateway", "model": "openai/gpt-fixture",
                                  "options": {"reasoningEffort": "high", "speed": "fast"}}}
                    gateway = {"instanceId": "gateway", "enabled": True, "status": "ready",
                               "models": [{"slug": "openai/gpt-fixture", "capabilities": {
                                   "optionDescriptors": [{"id": "reasoningEffort", "type": "select",
                                                          "role": "reasoning",
                                                          "options": [{"id": "low"}, {"id": "high"}]}]}}]}
                    def chunk(value):
                        self.send_frame({"_tag": "Chunk", "requestId": msg["id"], "values": [value]})

                    def ok(value):
                        self.send_frame({"_tag": "Exit", "requestId": str(msg["id"]),
                                         "exit": {"_tag": "Success", "value": value}})

                    if tag == "orchestration.subscribeShell":
                        chunk({"kind": "snapshot", "snapshot": {"threads": [thread], "projects": [
                            {"id": "project", "title": "Fixture", "workspaceRoot": "/workspace/app"}]}})
                    elif tag == "subscribeServerConfig":
                        chunk({"type": "snapshot", "config": {"providers": [gateway, {
                            "instanceId": "openai", "enabled": True, "status": "ready", "models": [
                                {"slug": "gpt-fixture"}]}]}})
                    elif tag == "orchestration.subscribeThread":
                        chunk({"kind": "snapshot", "snapshotSequence": 1, "projection": {"thread": thread,
                            "runtimeRequests": [{"id": "fixture-request", "kind": "permission", "status": "pending",
                                                 "responseCapability": {"type": "live", "supportsFeedback": True}}],
                            "turnItems": [{"id": "fixture-item", "type": "approval_request", "requestId": "fixture-request",
                                           "ordinal": 1, "options": [{"decision": "decline"}]}]}})
                    elif tag == "orchestration.getThreadProjection":
                        assert msg["payload"]["fields"] == []
                        ok({"thread": thread})
                    elif tag == "scheduledTasks.subscribe":
                        chunk({"timeZone": "Asia/Shanghai", "tasks": [{
                            "id": "fixture-task", "title": "Before", "prompt": "Neutral fixture",
                            "projectId": "project", "enabled": False, "creationSource": "web",
                            "schedule": {"type": "fixed_time", "timeOfDay": "9:00"},
                            "workspaceStrategy": {"type": "root"}, "modelSelection": thread["modelSelection"],
                            "runtimeMode": "approval-required", "interactionMode": "default",
                            "threadId": "desktop-binding", "threadMode": "continue", "gateScript": "untouched"
                        }]})
                    elif tag == "vcs.refreshStatus":
                        assert msg["payload"]["localOnly"] is True
                        self.server.worktree_reads.append(msg["payload"]["cwd"])
                        ok({"workingTree": {"insertions": 5, "deletions": 2}})
                    elif tag in ("orchestration.dispatchCommand", "scheduledTasks.upsert"):
                        payload = msg["payload"]
                        self.server.mutations.append(payload)
                        if payload.get("type") == "thread.model-selection.set":
                            selection = payload["modelSelection"]
                            assert selection["instanceId"] == "gateway" and selection["model"] == "openai/gpt-fixture"
                            assert {option["id"]: option["value"] for option in selection["options"]} == {
                                "reasoningEffort": "low", "speed": "fast"}
                        elif payload.get("type") == "runtime-request.respond":
                            assert payload["decision"] == "decline" and payload["feedback"] == "fixture only"
                        elif payload.get("type") == "message.dispatch":
                            context = payload["context"]
                            assert context["version"] == 1 and len(context["records"]) == 1
                            record = context["records"][0]
                            assert record["kind"] == "review-comment" and record["filePath"] == "src/fixture.txt"
                            assert record["diff"] == "neutral line" and record["startIndex"] == record["endIndex"] == 1
                            assert f"t3-context://v1/review-comment/{record['contextId']}" in payload["text"]
                            assert payload["attachments"] == []
                        elif tag == "scheduledTasks.upsert":
                            assert payload["requireExisting"] and not payload["enabled"] and payload["creationSource"] == "web"
                            assert payload["modelSelection"]["instanceId"] == "gateway"
                            assert all(key not in payload for key in ("threadId", "threadMode", "gateScript"))
                        ok({"sequence": 2})
                    continue
                if mode == "protocol" and msg.get("_tag") == "Request":
                    tag = msg["tag"]
                    request_id = msg["id"]

                    def emit(value):
                        self.send_frame({"_tag": "Chunk", "requestId": request_id, "values": [value]})

                    def finish(value):
                        self.send_frame({"_tag": "Exit", "requestId": str(request_id),
                                         "exit": {"_tag": "Success", "value": value}})

                    if tag == "orchestration.subscribeShell":
                        emit({"kind": "snapshot", "snapshot": {"projects": [
                            {"id": "project", "workspaceRoot": "/workspace/app", "title": "Fixture"}],
                            "threads": [{"id": "focused", "title": "Focused", "projectId": "project"}]}})
                    elif tag == "subscribeServerConfig":
                        emit({"type": "snapshot", "config": {"providers": []}})
                    elif tag == "orchestration.subscribeThread":
                        compressed = msg["payload"]["acceptTextDeltas"]
                        if compressed:
                            subscriptions["thread"] = request_id
                        emit({"kind": "snapshot", "snapshotSequence": 1 if compressed else 4,
                              "historyCursor": "before-answer" if compressed else None,
                              "hasMoreHistory": compressed,
                              "projection": {"thread": {"id": "focused"},
                                             "turnItems": [{"id": "answer", "type": "assistant_message",
                                               "text": "🧪" if compressed else "🧪 connected",
                                               "streaming": compressed, "status": "running" if compressed else "completed",
                                               "ordinal": 1, "createdAt": "2026-12-15T00:00:00.000Z"}]}})
                    elif tag == "assets.createUrl":
                        resource = msg["payload"]["resource"]
                        assert (resource["_tag"], resource["cwd"], resource["path"]) == (
                            "draft-workspace-file", "/workspace/app", "fixture.pdf")
                        finish({"relativeUrl": "/api/assets/fixture.pdf"})
                    elif tag == "server.getUsageSummary":
                        finish({"result": "ok"})
                        for sequence, offset, chunk in [(2, 2, " connected"), (3, 44, "incorrect")]:
                            self.send_frame({"_tag": "Chunk", "requestId": subscriptions["thread"], "values": [
                                {"kind": "text-delta", "sequence": sequence, "target": "turn-item", "id": "answer",
                                 "offset": offset, "chunk": chunk, "occurredAt": "2026-12-15T00:00:00.000Z"}]})
                    continue
                if mode == "inflight" and msg.get("tag") == "server.getUsageSummary":
                    time.sleep(0.45)
                    self.send_frame({"_tag": "Exit", "requestId": msg["id"],
                                     "exit": {"_tag": "Success", "value": {"result": "ok"}}})
                    continue
                if mode == "threadTimeout" and msg.get("tag") == "orchestration.subscribeThread":
                    if "first" not in subscriptions:
                        subscriptions["first"] = msg["id"]
                        continue
                    self.send_frame({"_tag": "Chunk", "requestId": msg["id"], "values": [
                        {"kind": "snapshot", "projection": {"thread": {"id": "focused"}}}]})
                    continue
                if mode == "parallel" and msg.get("_tag") == "Request":
                    subscriptions[msg["tag"]] = msg["id"]
                    if len(subscriptions) == 3:
                        for tag, value in [
                            ("orchestration.subscribeThread", {"kind": "snapshot", "projection": {"thread": {"id": "focused"}}}),
                            ("subscribeServerConfig", {"config": {"providers": []}}),
                            ("orchestration.subscribeShell", {"kind": "snapshot", "snapshot": {"threads": [], "projects": []}}),
                            ("orchestration.subscribeShell", {"kind": "thread.updated", "thread": {"id": "focused", "title": "updated"}}),
                        ]:
                            self.send_frame({"_tag": "Chunk", "requestId": subscriptions[tag], "values": [value]})
                    continue
                if msg.get("_tag") == "Ping":
                    if mode == "silent" and attempt == 1:
                        self.server.silent_pings += 1
                    if mode in ("silent", "handover") and attempt == 1:
                        continue
                    reply = {"_tag": "Pong"}
                elif msg.get("tag") == "orchestration.subscribeShell" and mode == "stall":
                    self.server.primary_shell_waiting.set()
                    continue
                elif msg.get("tag") == "orchestration.subscribeShell" and not stalled:
                    reply = {"_tag": "Chunk", "requestId": msg["id"],
                             "values": [{"kind": "snapshot", "snapshot": {"threads": [], "projects": []}}]}
                else:
                    continue
                if mode == "healthy" and reply["_tag"] == "Chunk":
                    reply["values"][0]["snapshot"]["threads"] = [
                        {"id": "focused", "title": "original" if attempt == 1 else "replacement"}]
                if mode == "silent" and attempt == 1 and reply["_tag"] == "Chunk":
                    self.server.silent_snapshot_at = time.monotonic()
                self.send_frame(reply)
                # 第六次在前台探活成功后主动断开，第七次自动恢复。
                if mode == "drops" and attempt <= 100 and reply["_tag"] == "Chunk":
                    time.sleep(0.04)
                    return
                if mode == "normal" and attempt == 6 and reply["_tag"] == "Pong":
                    return
        except ConnectionError:
            return


@unittest.skipUnless(sys.platform == "darwin", "需要 macOS Swift 工具链")
class ReconnectChecks(unittest.TestCase):
    def test_recovery(self):
        root = Path(__file__).resolve().parents[1]
        code = root / "TokenBoard/Features/Code"
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            binary = Path(tmp) / "check"
            subprocess.run(["swiftc", "-D", "DEBUG", "-D", "TOKENBOARD_SNAPSHOT_CHECKS",
                            root / "TokenBoard/Core/DashboardSnapshot.swift",
                            *(code / (name + ".swift") for name in
                              ("CodeModels", "T3GitModels", "T3Mapping", "T3Client", "T3CodeBackend", "T3MessageSubmission", "T3ThreadDelta", "T3WorkspaceFile", "T3RuntimeReply", "T3ScheduledTaskEdit", "T3ShellWire")),
                            root / "Tests/T3ReconnectChecks.swift", "-o", binary], check=True)
            for mode in ("race", "raceLate", "parallel", "protocol", "legacyUnicode", "hydrateRace", "asyncAnswers", "controls", "approvalRows", "queue", "shellDeltas", "bulk", "warmShellReplay", "warmShellUnchanged", "warmShellFallback",
                         "warmShellNoReceipt", "warmShellRejected", "warmShellCredential", "warmShellOld",
                         "warmShellPermission", "handover", "healthy", "inflight", "threadTimeout", "silent", "drops", "normal"):
                with self.subTest(mode=mode):
                    self.run_case(binary, mode)

    def run_case(self, binary, mode):
        with ExitStack() as stack:
            servers = []
            racing = mode in ("race", "raceLate")
            primary_shell_waiting, hedge_requested = threading.Event(), threading.Event()
            for role in (["stall", "backup"] if racing else [mode]):
                host = stack.enter_context(ThreadingHTTPServer(("127.0.0.1", 0), Host))
                host.mode = role
                host.primary_shell_waiting = primary_shell_waiting
                host.hedge_requested = hedge_requested
                host.race_late = mode == "raceLate"
                host.attempts = 0
                host.mutations = []
                host.worktree_reads = []
                host.history_reads = 0
                host.queue_seq = 1
                host.shell_count = 0
                host.shell_stage = 0
                host.projection_reads = []
                host.approval_stage = 0
                host.legacy_unicode_stage = 0
                host.async_answer_stage = 0
                host.hydrate_reads = []
                host.resume_cursors = []
                host.resume_marker_requests = []
                host.silent_pings = 0
                host.silent_snapshot_at = host.silent_retry_at = None
                threading.Thread(target=host.serve_forever, daemon=True).start()
                stack.callback(host.shutdown)
                servers.append(host)
            subprocess.run([binary, mode, *(str(s.server_port) for s in servers)],
                           check=True, timeout=35)
            if mode == "protocol":
                self.assertEqual(servers[0].history_reads, 1)
            if mode == "queue":
                self.assertEqual([p.get("beforeRunId") for p in servers[0].mutations[:2]], ["a", None])
                self.assertEqual(servers[0].mutations[-1].get("type"), "queued-run.start")
            if mode == "shellDeltas":
                self.assertEqual(servers[0].shell_count, 2)
            if mode.startswith("warmShell"):
                cursors = {"warmShellReplay": [None, 10], "warmShellUnchanged": [None, 10],
                           "warmShellFallback": [None, 10, None], "warmShellNoReceipt": [None, 10, None],
                           "warmShellRejected": [None, 10, None], "warmShellCredential": [None, None],
                           "warmShellOld": [None, None, None, None], "warmShellPermission": [None]}
                self.assertEqual(servers[0].resume_cursors, cursors[mode])
                if mode == "warmShellOld":
                    self.assertEqual(servers[0].resume_marker_requests, [True, False, True, False])
                self.assertEqual(servers[0].attempts, 2)
            if mode == "bulk":
                self.assertEqual(servers[0].projection_reads, ["ready", "held"])
                self.assertEqual(len(servers[0].mutations), 1)
            if mode == "hydrateRace":
                self.assertEqual(servers[0].hydrate_reads, ["racing", "settled", "omitted-update", "new-snapshot"])
                self.assertEqual(servers[0].mutations, [])
            if mode == "asyncAnswers":
                self.assertEqual(servers[0].async_answer_stage, 3)
                self.assertEqual(servers[0].history_reads, 1)
                self.assertEqual(servers[0].mutations, [])
            if mode == "legacyUnicode":
                self.assertEqual(servers[0].legacy_unicode_stage, 8)
                self.assertEqual(servers[0].mutations, [])
            if mode == "approvalRows":
                self.assertEqual(servers[0].approval_stage, 4)
                self.assertEqual(servers[0].mutations, [])
            if mode == "controls":
                self.assertEqual(servers[0].worktree_reads, ["/workspace/app"])
                self.assertEqual(len(servers[0].mutations), 4)
                self.assertEqual(sum(p.get("type") == "runtime-request.respond" for p in servers[0].mutations), 1)
            if mode == "silent":
                server = servers[0]
                self.assertGreaterEqual(server.silent_pings, 1)
                self.assertIsNotNone(server.silent_snapshot_at)
                self.assertIsNotNone(server.silent_retry_at)
                self.assertGreaterEqual(server.silent_retry_at - server.silent_snapshot_at, 15)
            if racing:
                self.assertTrue(primary_shell_waiting.is_set())
                self.assertEqual(hedge_requested.is_set(), mode == "raceLate")
                self.assertEqual([s.attempts for s in servers], [2 if mode == "raceLate" else 1, 2])
            elif mode != "healthy" and not mode.startswith("warmShell"):
                expected = {"normal": 9, "drops": 101, "silent": 2, "parallel": 1, "protocol": 1, "legacyUnicode": 1, "hydrateRace": 1, "asyncAnswers": 1, "controls": 1, "approvalRows": 1, "queue": 1, "shellDeltas": 1, "bulk": 1, "handover": 3, "inflight": 2, "threadTimeout": 1}
                self.assertEqual(servers[0].attempts, expected[mode])


if __name__ == "__main__":
    unittest.main()
