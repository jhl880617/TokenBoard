import json
import os
import sqlite3
import sys
import tempfile
import threading
import time
import unittest
from contextlib import closing
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from unittest.mock import patch
from urllib.error import HTTPError
from urllib.request import Request, urlopen

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "backend"))
import chat_service
from native_server import make_handler


class StaticSource:
    def read(self):
        return {"isDemo": False, "accounts": []}


def _parse_sse_lines(raw_bytes: bytes):
    events = []
    saw_done = False
    for line in raw_bytes.decode("utf-8").splitlines():
        if not line.startswith("data: "):
            continue
        payload = line[6:]
        if payload == "[DONE]":
            saw_done = True
            continue
        events.append(json.loads(payload))
    return events, saw_done


class ChatStoreTests(unittest.TestCase):
    def test_workspace_import_preserves_legacy_and_reuses_new_database(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            legacy = root / "old" / "chat_sessions.sqlite3"
            old = chat_service.ChatStore(legacy)
            session = old.create_session("旧会话")
            old.append_message(session["id"], "assistant", "旧回复")
            with closing(sqlite3.connect(legacy)) as conn:
                conn.execute("ALTER TABLE messages DROP COLUMN details_json")

            home = root / "Documents" / "TokenBoard Chat"
            home.mkdir(parents=True)
            target = home / legacy.name
            target.symlink_to(legacy)
            new = chat_service.open_workspace(legacy, home)
            self.assertEqual(new.db_path, target)
            self.assertFalse(target.is_symlink())
            self.assertTrue((home / "Projects").is_dir())
            self.assertEqual(new.get_session(session["id"])["messages"][0]["content"], "旧回复")
            new.append_message(session["id"], "user", "新回复")

            reopened = chat_service.open_workspace(legacy, home)
            self.assertEqual(len(reopened.get_session(session["id"])["messages"]), 2)
            with closing(sqlite3.connect(legacy)) as conn:
                self.assertEqual(conn.execute("SELECT COUNT(*) FROM messages").fetchone()[0], 1)

    def test_wal_foreign_keys_and_crud(self):
        with tempfile.TemporaryDirectory() as tmp:
            db_path = Path(tmp) / "nested" / "chat.sqlite3"
            store = chat_service.ChatStore(db_path)

            with closing(sqlite3.connect(db_path)) as conn:
                mode = conn.execute("PRAGMA journal_mode").fetchone()[0]
                self.assertEqual(mode.lower(), "wal")

            s1 = store.create_session("第一会话")
            s2 = store.create_session()
            self.assertEqual(s2["title"], "新对话")

            sessions = store.list_sessions()
            self.assertEqual([s["id"] for s in sessions], [s2["id"], s1["id"]])

            m1 = store.append_message(s1["id"], "user", "你好")
            m2 = store.append_message(s1["id"], "assistant", "你好呀", thinking="想一想")
            self.assertEqual(m1["seq"], 1)
            self.assertEqual(m2["seq"], 2)

            detail = store.get_session(s1["id"])
            self.assertIsNotNone(detail)
            self.assertEqual(detail["session"]["id"], s1["id"])
            self.assertEqual([m["content"] for m in detail["messages"]], ["你好", "你好呀"])
            self.assertEqual(detail["messages"][1]["thinking"], "想一想")

            self.assertIsNone(store.get_session("does-not-exist"))
            self.assertTrue(store.delete_session(s1["id"]))
            self.assertFalse(store.delete_session(s1["id"]))
            self.assertIsNone(store.get_session(s1["id"]))

            with closing(sqlite3.connect(db_path)) as conn:
                remaining_msgs = conn.execute(
                    "SELECT COUNT(*) FROM messages WHERE session_id = ?", (s1["id"],)
                ).fetchone()[0]
                self.assertEqual(remaining_msgs, 0)

            store.clear_sessions()
            self.assertEqual(store.list_sessions(), [])


class ChatHTTPEndpointTests(unittest.TestCase):
    def setUp(self):
        self.env_patch = patch.dict(os.environ, {"TOKENBOARD_CHAT_BACKEND": "http"})
        self.env_patch.start()
        self.tmp_dir = tempfile.TemporaryDirectory()
        self.db_path = Path(self.tmp_dir.name) / "chat_sessions.sqlite3"
        self.store = chat_service.ChatStore(self.db_path)
        self.secret = "test-secret-token-at-least-32-chars"
        self.server = ThreadingHTTPServer(
            ("127.0.0.1", 0),
            make_handler(StaticSource(), self.secret, chat_store=self.store),
        )
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.root = f"http://127.0.0.1:{self.server.server_port}"

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join()
        self.tmp_dir.cleanup()
        self.env_patch.stop()

    def _headers(self, extra=None):
        headers = {"Authorization": f"Bearer {self.secret}"}
        if extra:
            headers.update(extra)
        return headers

    def test_profile_round_trip_and_personalization(self):
        path = self.root + "/api/v1/chat/profile"
        profile = {"fullName": "仅用于显示的全名", "nickname": "星星",
                   "instructions": "第一行\n第二行", "avatar": "/9j/AAH/2Q=="}
        body = json.dumps(profile).encode()
        for request in (Request(path), Request(path, data=body, method="PATCH")):
            with self.assertRaises(HTTPError) as error:
                urlopen(request)
            self.assertEqual(error.exception.code, 401)
            error.exception.close()
        with urlopen(Request(path, headers=self._headers())) as response:
            self.assertEqual(json.load(response), {"fullName": "", "nickname": "", "instructions": "", "avatar": None})
        with urlopen(Request(path, headers=self._headers(), data=body, method="PATCH")) as response:
            self.assertEqual(json.load(response), profile)
        self.assertEqual(chat_service.ChatStore(self.db_path).get_profile(), profile)
        invalid = json.dumps(dict(profile, avatar="broken")).encode()
        with self.assertRaises(HTTPError) as error:
            urlopen(Request(path, headers=self._headers(), data=invalid, method="PATCH"))
        self.assertEqual(error.exception.code, 400)
        error.exception.close()
        self.assertEqual(self.store.get_profile(), profile)

        captured = []

        class MockOpener:
            def open(self, request, timeout):
                from contextlib import nullcontext

                captured.append(json.loads(request.data)["messages"])
                return nullcontext(iter([b'data: {"choices":[{"delta":{"content":"reply"}}]}\n', b"data: [DONE]\n"]))

        with patch.object(chat_service.urllib.request, "build_opener", return_value=MockOpener()):
            events = list(chat_service.stream_chat(self.store, message="正常会话"))
            sid = events[0]["sessionId"]
            user_id = events[0]["userMessageId"]
            list(chat_service.stream_chat(self.store, message="无痕会话", incognito=True))
            list(chat_service.stream_chat(self.store, message="编辑", session_id=sid, editing_message_id=user_id))
            list(chat_service.stream_chat(self.store, message="重试", session_id=sid, retry_message_id=user_id))
            list(chat_service.stream_chat(self.store, message="自动标题", incognito=True, personalize=False))
            self.store.save_profile({"fullName": "", "nickname": "", "instructions": "", "avatar": None})
            list(chat_service.stream_chat(self.store, message="已清空资料", incognito=True))

        for messages in captured[:4]:
            context = messages[0]
            self.assertEqual(context["role"], "system")
            self.assertIn("星星", context["content"])
            self.assertIn("第一行\n第二行", context["content"])
            self.assertNotIn(profile["fullName"], context["content"])
            self.assertNotIn(profile["avatar"], context["content"])
        for messages in captured[4:]:
            self.assertEqual([message["role"] for message in messages], ["user"])
        self.assertEqual([message["role"] for message in self.store.get_session(sid)["messages"]], ["user", "assistant"])
        self.assertEqual(len(self.store.list_sessions()), 2)

    def test_retry_preserves_old_reply_on_failure_and_replaces_it_once_on_success(self):
        sid = self.store.create_session("原会话")["id"]
        user_id = self.store.append_message(sid, "user", "原问题")["id"]
        old_reply = self.store.append_message(sid, "assistant", "原回答")
        captured = []

        class MockOpener:
            complete = False

            def open(self, request, timeout):
                from contextlib import nullcontext

                captured.append(json.loads(request.data)["messages"])
                lines = [b'data: {"choices":[{"delta":{"content":"replacement"}}]}\n']
                if self.complete:
                    lines.append(b"data: [DONE]\n")
                return nullcontext(iter(lines))

        def retry(message_id=user_id):
            body = json.dumps({"sessionId": sid, "retryMessageId": message_id, "message": "ignored"}).encode()
            request = Request(self.root + "/api/v1/chat/completions/retry", data=body, headers=self._headers())
            with urlopen(request) as response:
                events, saw_done = _parse_sse_lines(response.read())
            self.assertTrue(saw_done)
            return events

        opener = MockOpener()
        with patch.object(chat_service.urllib.request, "build_opener", return_value=opener):
            self.assertEqual(retry("missing")[-1]["type"], "error")
            self.assertEqual(retry()[-1]["type"], "error")
            self.assertEqual(self.store.get_session(sid)["messages"][-1]["id"], old_reply["id"])
            opener.complete = True
            events = retry()

        self.assertEqual(events[-1]["type"], "done")
        messages = self.store.get_session(sid)["messages"]
        self.assertEqual([message["id"] for message in messages], [user_id, events[-1]["messageId"]])
        self.assertEqual([message["content"] for message in messages], ["原问题", "replacement"])
        self.assertEqual(captured, [[{"role": "user", "content": "原问题"}]] * 2)

    def test_update_title_after_reply_and_preserve_later_title(self):
        session = self.store.create_session("临时标题")
        sid = session["id"]

        def title_update(title):
            body = json.dumps({"title": title, "previousTitle": "临时标题"}).encode()
            request = Request(
                self.root + f"/api/v1/chat/sessions/{sid}",
                data=body, method="PATCH", headers=self._headers({"Content-Type": "application/json"}),
            )
            with urlopen(request) as response:
                return json.load(response)["title"]

        self.assertEqual(title_update("自动标题"), "临时标题")
        self.store.append_message(sid, "assistant", "第一条回复")
        self.assertEqual(title_update("自动标题"), "自动标题")
        self.assertEqual(title_update("迟到的请求"), "自动标题")

    def test_auth_required_on_all_chat_routes(self):
        cases = [
            ("GET", "/api/v1/chat/health", None),
            ("GET", "/api/v1/chat/sessions", None),
            ("GET", "/api/v1/chat/sessions/missing", None),
            ("PATCH", "/api/v1/chat/sessions/missing", b'{"title":"new","previousTitle":"old"}'),
            ("DELETE", "/api/v1/chat/sessions/missing", None),
            ("DELETE", "/api/v1/chat/sessions", None),
            ("POST", "/api/v1/chat/completions", json.dumps({"message": "hi"}).encode()),
            ("POST", "/api/v1/chat/completions/continue", json.dumps({"message": "hi"}).encode()),
            ("POST", "/api/v1/chat/completions/edit", json.dumps({"message": "hi"}).encode()),
        ]
        for method, path, body in cases:
            req = Request(
                self.root + path,
                data=body,
                method=method,
                headers={"Content-Type": "application/json"} if body else {},
            )
            with self.assertRaises(HTTPError) as ctx:
                urlopen(req)
            self.assertEqual(ctx.exception.code, 401, f"expected 401 for {method} {path}")
            ctx.exception.close()

            bad_req = Request(
                self.root + path,
                data=body,
                method=method,
                headers={"Authorization": "Bearer wrong", "Content-Type": "application/json"},
            )
            with self.assertRaises(HTTPError) as ctx:
                urlopen(bad_req)
            self.assertEqual(ctx.exception.code, 401, f"expected 401 on wrong token for {method} {path}")
            ctx.exception.close()

    def test_health_and_validation(self):
        with urlopen(Request(self.root + "/api/v1/chat/health", headers=self._headers())) as resp:
            self.assertEqual(resp.status, 200)
            data = json.load(resp)
            self.assertEqual(data, {"ok": True, "model": chat_service.DEFAULT_CHAT_MODEL, "titleUpdates": True})

        for payload in (
            {"message": ""},
            {"message": "   \n  "},
            {"message": "x" * 32001},
            {"message": 123},
            {"message": "ok", "incognito": "yes"},
            {"message": "ok", "history": "not-a-list"},
        ):
            req = Request(
                self.root + "/api/v1/chat/completions",
                data=json.dumps(payload).encode("utf-8"),
                method="POST",
                headers=self._headers({"Content-Type": "application/json"}),
            )
            with self.assertRaises(HTTPError) as ctx:
                urlopen(req)
            self.assertEqual(ctx.exception.code, 400)
            ctx.exception.close()

    def test_streaming_delta_thinking_persistence_and_model_forced(self):
        captured_requests = []

        class MockUpstream(BaseHTTPRequestHandler):
            def do_POST(self):
                length = int(self.headers.get("Content-Length") or 0)
                captured_requests.append(json.loads(self.rfile.read(length).decode("utf-8")))
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.end_headers()
                chunks = [
                    {"choices": [{"delta": {"reasoning_content": "先分析", "reasoning_summary": "核对资料。"}}]},
                    {"choices": [{"delta": {"reasoning_content": "再回答"}}]},
                    {"choices": [{"delta": {"content": "你好，"}}]},
                    {"choices": [{"delta": {"content": "我是 DeepSeek。"}}],
                     "search_queries": ["文档"], "citations": ["https://example.com/docs", "file:///private"]},
                ]
                for chunk in chunks:
                    self.wfile.write(f"data: {json.dumps(chunk, ensure_ascii=False)}\n\n".encode("utf-8"))
                    self.wfile.flush()
                self.wfile.write(b"data: [DONE]\n\n")
                self.wfile.flush()

            def log_message(self, *args):
                pass

        upstream = ThreadingHTTPServer(("127.0.0.1", 0), MockUpstream)
        uthread = threading.Thread(target=upstream.serve_forever, daemon=True)
        uthread.start()
        try:
            mock_base = f"http://127.0.0.1:{upstream.server_port}/v1"
            with patch.dict(
                os.environ,
                {
                    "TOKENBOARD_CHAT_BASE_URL": mock_base,
                    "HTTP_PROXY": "http://127.0.0.1:9",
                    "http_proxy": "http://127.0.0.1:9",
                },
            ):
                body = json.dumps({
                    "sessionId": None,
                    "message": "  第一行\n   第二行测试标题自动截断超过二十四个字符的部分会被裁掉  ",
                    "model": "client-override-attempt",
                    "incognito": False,
                }).encode("utf-8")
                req = Request(
                    self.root + "/api/v1/chat/completions",
                    data=body,
                    method="POST",
                    headers=self._headers({"Content-Type": "application/json"}),
                )
                with urlopen(req) as resp:
                    self.assertEqual(resp.headers["Content-Type"], "text/event-stream; charset=utf-8")
                    self.assertIn("no-cache", resp.headers["Cache-Control"])
                    self.assertIn("no-store", resp.headers["Cache-Control"])
                    self.assertEqual(resp.headers["X-Accel-Buffering"], "no")
                    raw = resp.read()

                events, saw_done = _parse_sse_lines(raw)
                self.assertTrue(saw_done)
                self.assertEqual(events[0]["type"], "session")
                self.assertFalse(events[0]["incognito"])
                self.assertEqual(events[0]["title"], "第一行 第二行测试标题自动截断超过二十四个字符的")
                self.assertEqual(len(events[0]["title"]), 24)
                sid = events[0]["sessionId"]

                thinking_text = "".join(e["delta"] for e in events if e["type"] == "thinking")
                delta_text = "".join(e["delta"] for e in events if e["type"] == "delta")
                self.assertEqual(thinking_text, "先分析再回答")
                self.assertEqual(delta_text, "你好，我是 DeepSeek。")
                self.assertEqual(events[-1]["type"], "done")
                self.assertEqual(events[-1]["sessionId"], sid)
                details = [e["details"] for e in events if e["type"] == "details"]
                self.assertEqual(details[0]["summary"], ["核对资料。"])
                self.assertEqual(details[-1]["sources"], [{"url": "https://example.com/docs"}])
                self.assertEqual(details[-1]["searchQueries"], ["文档"])
                self.assertEqual(self.store.get_session(sid)["messages"][-1]["details"], details[-1])

                self.assertEqual(captured_requests[0]["model"], "client-override-attempt")
                self.assertTrue(captured_requests[0]["stream"])

                # Follow-up turn on the same session loads SQLite history.
                body2 = json.dumps({"sessionId": sid, "message": "继续说", "incognito": False}).encode("utf-8")
                with urlopen(
                    Request(
                        self.root + "/api/v1/chat/completions",
                        data=body2,
                        method="POST",
                        headers=self._headers({"Content-Type": "application/json"}),
                    )
                ) as resp2:
                    events2, saw_done2 = _parse_sse_lines(resp2.read())
                self.assertTrue(saw_done2)
                self.assertEqual(events2[0]["sessionId"], sid)
                self.assertEqual(
                    [m["role"] for m in captured_requests[1]["messages"]],
                    ["user", "assistant", "user"],
                )
                self.assertEqual(captured_requests[1]["messages"][1]["content"], "你好，我是 DeepSeek。")
        finally:
            upstream.shutdown()
            upstream.server_close()
            uthread.join()

        # Verify session list, detail, single delete, and clear all via HTTP.
        with urlopen(Request(self.root + "/api/v1/chat/sessions", headers=self._headers())) as resp:
            sessions = json.load(resp)["sessions"]
        self.assertEqual(len(sessions), 1)
        sid = sessions[0]["id"]

        with urlopen(Request(self.root + f"/api/v1/chat/sessions/{sid}", headers=self._headers())) as resp:
            detail = json.load(resp)
        self.assertEqual(len(detail["messages"]), 4)
        self.assertEqual(detail["messages"][1]["thinking"], "先分析再回答")

        with urlopen(
            Request(self.root + f"/api/v1/chat/sessions/{sid}", method="DELETE", headers=self._headers())
        ) as resp:
            self.assertEqual(json.load(resp), {"ok": True})

        with self.assertRaises(HTTPError) as ctx:
            urlopen(Request(self.root + f"/api/v1/chat/sessions/{sid}", headers=self._headers()))
        self.assertEqual(ctx.exception.code, 404)
        ctx.exception.close()

        with self.assertRaises(HTTPError) as ctx:
            urlopen(Request(self.root + f"/api/v1/chat/sessions/{sid}", method="DELETE", headers=self._headers()))
        self.assertEqual(ctx.exception.code, 404)
        ctx.exception.close()

    def test_edit_message_copies_only_prefix_and_preserves_original(self):
        original_id = self.store.create_session("原会话")["id"]
        prefix = self.store.append_message(original_id, "user", "前问")
        self.store.append_message(original_id, "assistant", "前答", details={"summary": ["摘要"]})
        target = self.store.append_message(original_id, "user", "原问题")
        self.store.append_message(original_id, "assistant", "原回答")
        original = self.store.get_session(original_id)
        captured = []

        class MockOpener:
            def open(self, request, timeout):
                from contextlib import nullcontext

                captured.append(json.loads(request.data))
                return nullcontext(iter([
                    b'data: {"choices":[{"delta":{"content":"new reply"}}]}\n',
                    b"data: [DONE]\n",
                ]))

        def edit(session_id):
            body = {"sessionId": session_id, "editingMessageId": target["id"], "message": "改后问题"}
            request = Request(
                self.root + "/api/v1/chat/completions/edit",
                data=json.dumps(body).encode("utf-8"),
                method="POST",
                headers=self._headers({"Content-Type": "application/json"}),
            )
            with urlopen(request) as response:
                events, saw_done = _parse_sse_lines(response.read())
            self.assertTrue(saw_done)
            return events

        with patch.object(chat_service.urllib.request, "build_opener", return_value=MockOpener()):
            self.assertEqual(edit("other-session")[0]["type"], "error")
            self.assertEqual(len(self.store.list_sessions()), 1)
            events = edit(original_id)

        self.assertEqual(events[0]["type"], "session")
        new_id = events[0]["sessionId"]
        self.assertNotEqual(new_id, original_id)
        branch = self.store.get_session(new_id)["messages"]
        self.assertEqual(events[0]["copiedMessageIds"][prefix["id"]], branch[0]["id"])
        self.assertEqual(events[0]["userMessageId"], branch[2]["id"])
        self.assertEqual([message["content"] for message in branch], ["前问", "前答", "改后问题", "new reply"])
        self.assertEqual(branch[1]["details"], {"summary": ["摘要"]})
        self.assertEqual([message["content"] for message in captured[0]["messages"]], ["前问", "前答", "改后问题"])
        self.assertEqual(self.store.get_session(original_id), original)

    def test_channel_copy_persists_only_text_and_replays_first_submission_once(self):
        sid = "7285de2d-8ec5-455d-8d67-0c9e5c18ea47"
        history = [
            {"id": "local-a", "role": "user", "content": "记住松果", "attachments": [{"name": "不要复制"}]},
            {"id": "local-b", "role": "assistant", "content": "记住了", "thinking": "不复制推理"},
        ]
        body = {"newSessionId": sid, "message": "我让你记住了什么？", "history": history}
        endpoint = self.root + "/api/v1/chat/completions/continue?async=1"
        request = Request(endpoint, data=json.dumps(body).encode(), headers=self._headers())
        captured = []

        class MockOpener:
            def open(self, req, timeout):
                from contextlib import nullcontext
                captured.append(json.loads(req.data)["messages"])
                return nullcontext(iter([b'data: {"choices":[{"delta":{"content":"pinecone"}}]}\n',
                                         b"data: [DONE]\n"]))

        with patch.object(chat_service.urllib.request, "build_opener", return_value=MockOpener()):
            with urlopen(request, timeout=3) as response:
                started = json.load(response)
            with urlopen(request, timeout=3) as response:
                self.assertEqual(json.load(response)["runId"], started["runId"])
            url = self.root + "/api/v1/chat/sessions/" + sid
            with urlopen(Request(url + "/events?afterSeq=0", headers=self._headers()), timeout=3) as response:
                events, done = _parse_sse_lines(response.read())
            self.assertTrue(done and events[-1]["type"] == "done")
            with urlopen(Request(url, headers=self._headers()), timeout=3) as response:
                saved = json.load(response)["messages"]
        expected = [{"role": item["role"], "content": item["content"]} for item in history]
        expected.append({"role": "user", "content": body["message"]})
        self.assertEqual(captured, [expected])
        self.assertEqual([m["content"] for m in saved], [m["content"] for m in expected] + ["pinecone"])
        self.assertEqual([m["seq"] for m in saved], [1, 2, 3, 4])
        self.assertEqual([m["id"] for m in saved[:3]], [
            started["copiedMessageIds"]["local-a"], started["copiedMessageIds"]["local-b"],
            started["userMessageId"]])
        self.assertFalse(any(m["thinking"] or m.get("details") for m in saved[:2]))
        self.assertEqual(len(self.store.list_sessions()), 1)
        self.assertIsNone(chat_service.ChatRunManager().start_new_run(self.store, new_session_id=sid, message="重发"))

        # 第二轮从网关已保存的副本继续，即使客户端再次带上历史也不能重复导入。
        follow_up = {"sessionId": sid, "message": "再说一次", "history": history}
        request = Request(self.root + "/api/v1/chat/completions", data=json.dumps(follow_up).encode(),
                          headers=self._headers())
        with patch.object(chat_service.urllib.request, "build_opener", return_value=MockOpener()):
            with urlopen(request, timeout=3) as response:
                _, done = _parse_sse_lines(response.read())
        self.assertTrue(done)
        self.assertEqual(captured[1], expected + [{"role": "assistant", "content": "pinecone"},
                                                 {"role": "user", "content": "再说一次"}])
        self.assertEqual(len(self.store.get_session(sid)["messages"]), 6)

    def test_ordinary_new_session_does_not_import_supplied_history(self):
        body = {"newSessionId": "dedb96c2-bcff-4e08-bb54-05943fee6761", "message": "新对话",
                "history": [{"role": "user", "content": "不应写入"}]}
        request = Request(self.root + "/api/v1/chat/completions?async=1", data=json.dumps(body).encode(),
                          headers=self._headers())
        with patch.object(chat_service.ChatRunManager, "start_new_run", return_value=None) as start:
            with self.assertRaises(HTTPError) as error:
                urlopen(request, timeout=3)
            self.assertEqual(error.exception.code, 409)
            error.exception.close()
            self.assertIsNone(start.call_args.kwargs["history"])

    def test_channel_copy_rejects_invalid_history_and_existing_targets(self):
        body = {"newSessionId": "7285de2d-8ec5-455d-8d67-0c9e5c18ea47", "message": "继续",
                "history": [{"role": "user", "content": "原文"}]}
        endpoint = self.root + "/api/v1/chat/completions/continue?async=1"
        for change in ({"newSessionId": None}, {"sessionId": "existing"}, {"incognito": True},
                       {"history": []}, {"history": [{"role": "system", "content": "指令"}]},
                       {"history": body["history"] * 21}):
            with self.subTest(change=change):
                req = Request(endpoint, data=json.dumps({**body, **change}).encode(), headers=self._headers())
                with self.assertRaises(HTTPError) as error:
                    urlopen(req, timeout=3)
                self.assertEqual(error.exception.code, 400)
                error.exception.close()
        self.assertEqual(self.store.list_sessions(), [])

    def test_incognito_zero_persistence_and_history_limit(self):
        captured = []

        class MockUpstream(BaseHTTPRequestHandler):
            def do_POST(self):
                length = int(self.headers.get("Content-Length") or 0)
                captured.append(json.loads(self.rfile.read(length).decode("utf-8")))
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.end_headers()
                self.wfile.write(
                    b'data: {"choices":[{"delta":{"content":"secret reply"}}]}\n\ndata: [DONE]\n\n'
                )
                self.wfile.flush()

            def log_message(self, *args):
                pass

        upstream = ThreadingHTTPServer(("127.0.0.1", 0), MockUpstream)
        uthread = threading.Thread(target=upstream.serve_forever, daemon=True)
        uthread.start()
        try:
            mock_base = f"http://127.0.0.1:{upstream.server_port}/v1"
            history = [{"role": "user" if i % 2 == 0 else "assistant", "content": f"m{i}"} for i in range(25)]
            with patch.dict(os.environ, {"TOKENBOARD_CHAT_BASE_URL": mock_base}):
                req = Request(
                    self.root + "/api/v1/chat/completions",
                    data=json.dumps({
                        "sessionId": None,
                        "message": "无痕提问",
                        "history": history,
                        "incognito": True,
                    }).encode("utf-8"),
                    method="POST",
                    headers=self._headers({"Content-Type": "application/json"}),
                )
                with urlopen(req) as resp:
                    events, saw_done = _parse_sse_lines(resp.read())
            self.assertTrue(saw_done)
            self.assertEqual(events[0], {"type": "session", "sessionId": "incognito", "title": "无痕模式", "incognito": True})
            self.assertEqual(events[1], {"type": "delta", "delta": "secret reply"})
            self.assertEqual(events[2]["type"], "done")

            # History capped to last 20 + current user message = 21.
            self.assertEqual(len(captured[0]["messages"]), 21)
            self.assertEqual(captured[0]["messages"][0]["content"], "m5")
            self.assertEqual(captured[0]["messages"][-1]["content"], "无痕提问")
            # Zero persistence in SQLite.
            self.assertEqual(self.store.list_sessions(), [])
            with closing(sqlite3.connect(self.db_path)) as conn:
                self.assertEqual(conn.execute("SELECT COUNT(*) FROM sessions").fetchone()[0], 0)
                self.assertEqual(conn.execute("SELECT COUNT(*) FROM messages").fetchone()[0], 0)
        finally:
            upstream.shutdown()
            upstream.server_close()
            uthread.join()

    def test_clear_sessions_and_midstream_abort_persistence(self):
        class SlowUpstream(BaseHTTPRequestHandler):
            def do_POST(self):
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.end_headers()
                self.wfile.write(b'data: {"choices":[{"delta":{"thinking":"ignore"}}]}\n\n')
                self.wfile.write('data: {"choices":[{"delta":{"reasoning_content":"思考片段"}}]}\n\n'.encode("utf-8"))
                self.wfile.write('data: {"choices":[{"delta":{"content":"部分正文"}}]}\n\n'.encode("utf-8"))
                self.wfile.flush()
                time.sleep(0.3)
                try:
                    self.wfile.write('data: {"choices":[{"delta":{"content":"后续"}}]}\n\n'.encode("utf-8"))
                    self.wfile.write(b"data: [DONE]\n\n")
                    self.wfile.flush()
                except (BrokenPipeError, ConnectionResetError):
                    pass

            def log_message(self, *args):
                pass

        upstream = ThreadingHTTPServer(("127.0.0.1", 0), SlowUpstream)
        uthread = threading.Thread(target=upstream.serve_forever, daemon=True)
        uthread.start()
        try:
            mock_base = f"http://127.0.0.1:{upstream.server_port}/v1"
            with patch.dict(os.environ, {"TOKENBOARD_CHAT_BASE_URL": mock_base}):
                gen = chat_service.stream_chat(self.store, message="中断测试")
                first = next(gen)
                sid = first["sessionId"]
                second = next(gen)
                self.assertEqual(second, {"type": "thinking", "delta": "思考片段"})
                third = next(gen)
                self.assertEqual(third, {"type": "delta", "delta": "部分正文"})
                gen.close()

            detail = self.store.get_session(sid)
            self.assertIsNotNone(detail)
            self.assertEqual(len(detail["messages"]), 2)
            self.assertEqual(detail["messages"][1]["content"], "部分正文")
            self.assertEqual(detail["messages"][1]["thinking"], "思考片段")

            # Also verify DELETE /api/v1/chat/sessions clears everything.
            self.store.create_session("另一个会话")
            with urlopen(
                Request(self.root + "/api/v1/chat/sessions", method="DELETE", headers=self._headers())
            ) as resp:
                self.assertEqual(json.load(resp), {"ok": True})
            self.assertEqual(self.store.list_sessions(), [])
        finally:
            upstream.shutdown()
            upstream.server_close()
            uthread.join()

    def test_upstream_failure_yields_error_event(self):
        with patch.dict(os.environ, {"TOKENBOARD_CHAT_BASE_URL": "http://127.0.0.1:9/v1"}):
            req = Request(
                self.root + "/api/v1/chat/completions",
                data=json.dumps({"message": "失败测试", "incognito": False}).encode("utf-8"),
                method="POST",
                headers=self._headers({"Content-Type": "application/json"}),
            )
            with urlopen(req) as resp:
                events, saw_done = _parse_sse_lines(resp.read())
            self.assertTrue(saw_done)
            self.assertEqual(events[0]["type"], "session")
            self.assertEqual(events[1], {"type": "error", "error": "upstream failed"})

    def test_make_handler_default_chat_store_lazy_init(self):
        srv = ThreadingHTTPServer(("127.0.0.1", 0), make_handler(StaticSource(), self.secret))
        t = threading.Thread(target=srv.serve_forever, daemon=True)
        t.start()
        try:
            url = f"http://127.0.0.1:{srv.server_port}/api/v1/chat/sessions"
            with urlopen(Request(url, headers=self._headers())) as resp:
                self.assertEqual(json.load(resp), {"sessions": []})
        finally:
            srv.shutdown()
            srv.server_close()
            t.join()


class PiBackendTests(unittest.TestCase):
    def setUp(self):
        self.tmp_dir = tempfile.TemporaryDirectory()
        self.db_path = Path(self.tmp_dir.name) / "chat_sessions.sqlite3"
        self.store = chat_service.ChatStore(self.db_path)
        self.args_log = Path(self.tmp_dir.name) / "pi_args.json"
        self.fake_pi = Path(self.tmp_dir.name) / "fake-pi"
        self.fake_pi.write_text(
            "#!/usr/bin/env python3\n"
            "import json, os, sys\n"
            "args = sys.argv[1:]\n"
            "if args == ['--list-models']:\n"
            "    print('provider   model                context  max-out  thinking  images')\n"
            "    print('workbuddy  deepseek-v4.1-flash  1M       128K     yes       no')\n"
            "    sys.exit(0)\n"
            f"open({str(self.args_log)!r}, 'w', encoding='utf-8').write(json.dumps(args, ensure_ascii=False))\n"
            "events = [\n"
            "    {'type': 'agent_start'},\n"
            "    {'type': 'message_update', 'assistantMessageEvent': {'type': 'thinking_delta', 'delta': '先查一下'}},\n"
            "    {'type': 'tool_execution_start', 'toolName': 'web_search', 'args': {'query': 'OpenAI 官网'}},\n"
            "    {'type': 'tool_execution_end', 'toolName': 'web_search', 'result': {'content': [{'type': 'text', 'text': '## Search Results\\n\\n### 1. OpenAI\\n- **URL**: https://openai.com/\\n'}]}},\n"
            "    {'type': 'message_update', 'assistantMessageEvent': {'type': 'text_delta', 'delta': '官网是 '}},\n"
            "    {'type': 'message_update', 'assistantMessageEvent': {'type': 'text_delta', 'delta': 'openai.com'}},\n"
            "    {'type': 'message_end', 'message': {'role': 'assistant', 'stopReason': 'stop'}},\n"
            "    {'type': 'agent_end'},\n"
            "]\n"
            "for ev in events:\n"
            "    print(json.dumps(ev, ensure_ascii=False), flush=True)\n",
            encoding="utf-8",
        )
        self.fake_pi.chmod(0o755)

    def tearDown(self):
        self.tmp_dir.cleanup()

    def test_pi_stream_isolation_search_sources_and_sqlite_persistence(self):
        self.store.save_profile({"fullName": "全名", "nickname": "阿涛", "instructions": "简洁回答", "avatar": None})
        env = {"TOKENBOARD_CHAT_BACKEND": "pi", "TOKENBOARD_PI_BIN": str(self.fake_pi)}
        with patch.dict(os.environ, env, clear=False):
            os.environ.pop("TOKENBOARD_CHAT_MODEL", None)
            with chat_service._PI_MODEL_CACHE_LOCK:
                chat_service._PI_MODEL_CACHE["checked_at"] = 0.0
            health = chat_service.health_status()
            self.assertEqual(health, {"ok": True, "model": "workbuddy/deepseek-v4.1-flash", "titleUpdates": True})

            events = list(chat_service.stream_chat(self.store, message="查一下 OpenAI 官网"))
            types = [e["type"] for e in events]
            self.assertEqual(types[0], "session")
            self.assertIn("thinking", types)
            self.assertIn("details", types)
            self.assertIn("delta", types)
            self.assertEqual(types[-1], "done")

            recorded_args = json.loads(self.args_log.read_text(encoding="utf-8"))
            for required_flag in (
                "-p",
                "--no-session",
                "--no-builtin-tools",
                "--no-extensions",
                "--no-mcp",
                "--no-skills",
                "--no-prompt-templates",
                "--no-themes",
                "--no-context-files",
                str(chat_service.ANYSEARCH_EXTENSION_PATH),
            ):
                self.assertIn(required_flag, recorded_args)

            sys_idx = recorded_args.index("--system-prompt")
            self.assertIn("阿涛", recorded_args[sys_idx + 1])
            self.assertIn("简洁回答", recorded_args[sys_idx + 1])

            sid = events[0]["sessionId"]
            saved = self.store.get_session(sid)
            self.assertIsNotNone(saved)
            self.assertEqual(len(saved["messages"]), 2)
            self.assertEqual(saved["messages"][1]["content"], "官网是 openai.com")
            self.assertEqual(saved["messages"][1]["thinking"], "先查一下")
            self.assertEqual(saved["messages"][1]["details"]["sources"][0]["url"], "https://openai.com/")

            # Second turn should pass prior context and explicit thinking level to pi
            list(chat_service.stream_chat(self.store, session_id=sid, message="继续说说", thinking="max"))
            second_args = json.loads(self.args_log.read_text(encoding="utf-8"))
            self.assertIn("查一下 OpenAI 官网", second_args[-1])
            self.assertIn("官网是 openai.com", second_args[-1])
            self.assertIn("继续说说", second_args[-1])
            self.assertEqual(second_args[second_args.index("--thinking") + 1], "max")
            self.assertEqual(recorded_args[recorded_args.index("--thinking") + 1], "low")

            # web_search=False omits anysearch extension, and project_instructions is injected
            list(chat_service.stream_chat(
                self.store,
                message="不要联网",
                incognito=True,
                web_search=False,
                project_instructions="项目规则：只返回结论。",
            ))
            no_search_args = json.loads(self.args_log.read_text(encoding="utf-8"))
            self.assertNotIn(str(chat_service.ANYSEARCH_EXTENSION_PATH), no_search_args)
            no_search_sys = no_search_args[no_search_args.index("--system-prompt") + 1]
            self.assertIn("项目规则：只返回结论。", no_search_sys)

            # tool_access_mode="always" stays searchable and injects preference
            list(chat_service.stream_chat(
                self.store,
                message="优先联网",
                incognito=True,
                web_search=True,
                tool_access_mode="always",
            ))
            always_args = json.loads(self.args_log.read_text(encoding="utf-8"))
            self.assertIn(str(chat_service.ANYSEARCH_EXTENSION_PATH), always_args)
            self.assertIn("优先使用可用的联网搜索工具", always_args[always_args.index("--system-prompt") + 1])

            with self.assertRaises(ValueError):
                chat_service.stream_chat(self.store, message="bad", thinking="ultra")
            with self.assertRaises(ValueError):
                chat_service.stream_chat(self.store, message="bad", tool_access_mode="invalid")

    def test_health_cache_and_force_probe(self):
        env = {"TOKENBOARD_CHAT_BACKEND": "pi", "TOKENBOARD_PI_BIN": str(self.fake_pi)}
        with patch.dict(os.environ, env, clear=False):
            os.environ.pop("TOKENBOARD_CHAT_MODEL", None)
            with chat_service._PI_MODEL_CACHE_LOCK:
                chat_service._PI_MODEL_CACHE["checked_at"] = 0.0
            with patch.object(chat_service.subprocess, "run", wraps=chat_service.subprocess.run) as run_spy:
                self.assertTrue(chat_service.health_status(force=False)["ok"])
                self.assertTrue(chat_service.health_status(force=False)["ok"])
                self.assertEqual(run_spy.call_count, 1)
                self.assertTrue(chat_service.health_status(force=True)["ok"])
                self.assertEqual(run_spy.call_count, 2)

        # HTTP query ?force=1 triggers force=True on chat_service.health_status
        srv = ThreadingHTTPServer(("127.0.0.1", 0), make_handler(StaticSource(), "secret-token-at-least-32-characters", chat_store=self.store))
        t = threading.Thread(target=srv.serve_forever, daemon=True)
        t.start()
        try:
            with patch("native_server.chat_service.health_status", return_value={"ok": True, "model": "m", "titleUpdates": True}) as mocked:
                with urlopen(Request(f"http://127.0.0.1:{srv.server_port}/api/v1/chat/health", headers={"Authorization": "Bearer secret-token-at-least-32-characters"})):
                    pass
                with urlopen(Request(f"http://127.0.0.1:{srv.server_port}/api/v1/chat/health?force=1", headers={"Authorization": "Bearer secret-token-at-least-32-characters"})):
                    pass
                self.assertEqual([c.kwargs.get("force") for c in mocked.call_args_list], [False, True])
        finally:
            srv.shutdown()
            srv.server_close()
            t.join()

    def test_models_catalog_endpoint_validation_and_passthrough(self):
        self.assertIsNone(chat_service.normalize_model(None))
        self.assertIsNone(chat_service.normalize_model("  "))
        self.assertEqual(chat_service.normalize_model(" workbuddy/step-5 "), "workbuddy/step-5")
        for invalid in ("bad model", "openai/", 42, "x" * 201):
            with self.assertRaises(ValueError):
                chat_service.normalize_model(invalid)

        env = {"TOKENBOARD_CHAT_BACKEND": "pi", "TOKENBOARD_PI_BIN": str(self.fake_pi)}
        with patch.dict(os.environ, env, clear=False):
            os.environ.pop("TOKENBOARD_CHAT_MODEL", None)
            with chat_service._PI_MODEL_CACHE_LOCK:
                chat_service._PI_MODEL_CACHE["checked_at"] = 0.0
            catalog = chat_service.available_models()
            self.assertTrue(catalog["ok"])
            self.assertEqual([item["id"] for item in catalog["models"]], ["workbuddy/deepseek-v4.1-flash"])
            self.assertEqual(catalog["models"][0]["contextWindow"], 1_000_000)
            self.assertEqual(catalog["current"], "workbuddy/deepseek-v4.1-flash")

            list(chat_service.stream_chat(self.store, message="指定模型", model="workbuddy/step-5"))
            recorded_args = json.loads(self.args_log.read_text(encoding="utf-8"))
            self.assertEqual(recorded_args[recorded_args.index("--model") + 1], "workbuddy/step-5")

        secret = "secret-token-at-least-32-characters"
        srv = ThreadingHTTPServer(("127.0.0.1", 0), make_handler(StaticSource(), secret, chat_store=self.store))
        thread = threading.Thread(target=srv.serve_forever, daemon=True)
        thread.start()
        try:
            root = f"http://127.0.0.1:{srv.server_port}"
            headers = {"Authorization": f"Bearer {secret}", "Content-Type": "application/json"}
            with patch("native_server.chat_service.available_models",
                       return_value={"ok": True, "models": [], "current": "m"}) as mocked:
                for suffix in ("", "?force=1"):
                    with urlopen(Request(root + "/api/v1/chat/models" + suffix, headers=headers)) as response:
                        self.assertEqual(json.load(response)["current"], "m")
                self.assertEqual([call.kwargs.get("force") for call in mocked.call_args_list], [False, True])

            invalid = json.dumps({"message": "hi", "model": "bad model"}).encode("utf-8")
            with self.assertRaises(HTTPError) as error:
                urlopen(Request(root + "/api/v1/chat/completions", data=invalid, method="POST", headers=headers))
            self.assertEqual(error.exception.code, 400)
            error.exception.close()
        finally:
            srv.shutdown()
            srv.server_close()
            thread.join()

    def test_async_background_run_survives_disconnect_replay_and_abort(self):
        class SlowPiScript:
            pass

        async_pi = Path(self.tmp_dir.name) / "async-pi"
        async_pi.write_text(
            "#!/usr/bin/env python3\n"
            "import json, sys, time\n"
            "args = sys.argv[1:]\n"
            "if args == ['--list-models']:\n"
            "    print('provider   model                context  max-out  thinking  images')\n"
            "    print('workbuddy  deepseek-v4.1-flash  1M       128K     yes       yes')\n"
            "    sys.exit(0)\n"
            "print(json.dumps({'type': 'agent_start'}), flush=True)\n"
            "print(json.dumps({'type': 'message_update', 'assistantMessageEvent': {'type': 'thinking_delta', 'delta': '后台思考'}}), flush=True)\n"
            "time.sleep(0.15)\n"
            "print(json.dumps({'type': 'message_update', 'assistantMessageEvent': {'type': 'text_delta', 'delta': '第一段，'}}), flush=True)\n"
            "time.sleep(0.25)\n"
            "print(json.dumps({'type': 'message_update', 'assistantMessageEvent': {'type': 'text_delta', 'delta': '第二段。'}}), flush=True)\n"
            "print(json.dumps({'type': 'message_end', 'message': {'role': 'assistant', 'stopReason': 'stop', 'usage': {'input': 300000, 'cacheRead': 9000, 'output': 500}}}), flush=True)\n"
            "print(json.dumps({'type': 'agent_end'}), flush=True)\n",
            encoding="utf-8",
        )
        async_pi.chmod(0o755)
        secret = "secret-token-at-least-32-characters"
        srv = ThreadingHTTPServer(("127.0.0.1", 0), make_handler(StaticSource(), secret, chat_store=self.store))
        t = threading.Thread(target=srv.serve_forever, daemon=True)
        t.start()
        try:
            root = f"http://127.0.0.1:{srv.server_port}"
            headers = {"Authorization": f"Bearer {secret}", "Content-Type": "application/json"}
            with patch.dict(os.environ, {"TOKENBOARD_CHAT_BACKEND": "pi", "TOKENBOARD_PI_BIN": str(async_pi)}, clear=False):
                with chat_service._PI_MODEL_CACHE_LOCK:
                    chat_service._PI_MODEL_CACHE["checked_at"] = 0.0
                    chat_service._PI_MODEL_CACHE["context_window"] = None
                req = Request(
                    root + "/api/v1/chat/completions?async=1",
                    data=json.dumps({
                        "message": "后台跑完测试",
                        "newSessionId": "7285de2d-8ec5-455d-8d67-0c9e5c18ea47",
                    }).encode("utf-8"),
                    method="POST",
                    headers=headers,
                )
                with urlopen(req) as resp:
                    started = json.load(resp)
                sid = started["sessionId"]
                self.assertEqual(sid, "7285de2d-8ec5-455d-8d67-0c9e5c18ea47")
                self.assertTrue(started["runId"])
                with urlopen(req) as replay:
                    self.assertEqual(json.load(replay)["runId"], started["runId"])
                # Wait briefly then connect to /events?afterSeq=0 (simulating app reopen / reconnect)
                time.sleep(0.2)
                with urlopen(Request(root + f"/api/v1/chat/sessions/{sid}/events?afterSeq=0", headers={"Authorization": f"Bearer {secret}"})) as ev_resp:
                    events, saw_done = _parse_sse_lines(ev_resp.read())
                self.assertTrue(saw_done)
                self.assertTrue(any(e["type"] == "done" for e in events))
                detail = json.load(urlopen(Request(root + f"/api/v1/chat/sessions/{sid}", headers={"Authorization": f"Bearer {secret}"})))
                self.assertEqual([m["content"] for m in detail["messages"] if m["role"] == "user"], ["后台跑完测试"])
                asst = detail["messages"][-1]
                self.assertEqual(asst["content"], "第一段，第二段。")
                self.assertEqual(asst["thinking"], "后台思考")
                self.assertEqual(asst["details"]["contextTokens"], 309500)
                self.assertEqual(asst["details"]["contextWindow"], 1_000_000)

                # Explicit abort test
                slow_pi = Path(self.tmp_dir.name) / "slow-pi"
                slow_pi.write_text(
                    "#!/usr/bin/env python3\n"
                    "import json, sys, time\n"
                    "print(json.dumps({'type': 'agent_start'}), flush=True)\n"
                    "print(json.dumps({'type': 'message_update', 'assistantMessageEvent': {'type': 'text_delta', 'delta': '未完待续'}}), flush=True)\n"
                    "time.sleep(10)\n",
                    encoding="utf-8",
                )
                slow_pi.chmod(0o755)
                with patch.dict(os.environ, {"TOKENBOARD_PI_BIN": str(slow_pi)}):
                    with urlopen(Request(
                        root + "/api/v1/chat/completions?async=1",
                        data=json.dumps({"sessionId": sid, "message": "中断我"}).encode("utf-8"),
                        method="POST",
                        headers=headers,
                    )) as resp2:
                        started2 = json.load(resp2)
                    time.sleep(0.15)
                    with urlopen(Request(root + f"/api/v1/chat/sessions/{sid}/abort", data=b"{}", method="POST", headers=headers)) as ab:
                        self.assertTrue(json.load(ab)["ok"])
                    with urlopen(Request(root + f"/api/v1/chat/runs/{started2['runId']}/events?afterSeq=0", headers={"Authorization": f"Bearer {secret}"})) as ev2:
                        ev2_list, done2 = _parse_sse_lines(ev2.read())
                    self.assertTrue(done2)
                    self.assertTrue(any(e.get("cancelled") for e in ev2_list if e.get("type") == "done"))
        finally:
            srv.shutdown()
            srv.server_close()
            t.join()

    def test_open_workspace_falls_back_on_tcc_permission_error(self):
        import contextlib
        import io
        from unittest.mock import patch

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            legacy_dir = root / "conf"
            legacy_dir.mkdir(parents=True)
            legacy_db = legacy_dir / "chat_sessions.sqlite3"
            legacy_db.with_suffix(".workspace").touch()

            docs_root = root / "Documents"
            real_mkdir = Path.mkdir

            def blocked_docs_mkdir(path_self, *args, **kwargs):
                if str(path_self).startswith(str(docs_root)):
                    raise PermissionError("Operation not permitted")
                return real_mkdir(path_self, *args, **kwargs)

            err_buf = io.StringIO()
            with patch.dict(os.environ, {}, clear=False):
                os.environ.pop("TOKENBOARD_CHAT_HOME", None)
                with patch.object(Path, "home", return_value=root), \
                     patch.object(Path, "mkdir", blocked_docs_mkdir), \
                     contextlib.redirect_stderr(err_buf):
                    store = chat_service.open_workspace(legacy_db)

            self.assertEqual(store.db_path, legacy_db.absolute())
            self.assertEqual((legacy_db.stat().st_mode & 0o777), 0o600)
            self.assertIn("Documents", err_buf.getvalue())


class ChatAttachmentsTests(unittest.TestCase):
    def setUp(self):
        self.tmp_dir = tempfile.TemporaryDirectory()
        self.db_path = Path(self.tmp_dir.name) / "chat_sessions.sqlite3"
        self.store = chat_service.ChatStore(self.db_path)

    def tearDown(self):
        self.tmp_dir.cleanup()

    def test_validate_attachments_rules_and_lightweight_persistence(self):
        import base64

        png_b64 = base64.b64encode(b"\x89PNG\r\n\x1a\nfake").decode("ascii")
        thumb_b64 = base64.b64encode(b"\xff\xd8\xff\xd9").decode("ascii")
        normalized, persisted = chat_service.validate_attachments([
            {
                "id": "img-1",
                "kind": "image",
                "name": "photo.jpg",
                "mimeType": "image/jpeg",
                "sizeBytes": 12,
                "dataBase64": png_b64,
                "thumbnailBase64": thumb_b64,
            },
            {
                "id": "doc-1",
                "kind": "file",
                "name": "notes.md",
                "mimeType": "text/markdown",
                "sizeBytes": 11,
                "textContent": "hello world",
            },
        ])
        self.assertEqual(len(normalized), 2)
        self.assertEqual(normalized[0]["dataBase64"], png_b64)
        self.assertEqual(normalized[1]["textContent"], "hello world")
        self.assertNotIn("dataBase64", persisted[0])
        self.assertEqual(persisted[0]["thumbnailBase64"], thumb_b64)
        self.assertNotIn("textContent", persisted[1])

        with self.assertRaises(ValueError):
            chat_service.validate_attachments([{"kind": "image", "name": f"f{i}.jpg", "mimeType": "image/jpeg", "sizeBytes": 1} for i in range(6)])
        with self.assertRaises(ValueError):
            chat_service.validate_attachments([{"kind": "video", "name": "a.mp4", "mimeType": "video/mp4", "sizeBytes": 1}])
        with self.assertRaises(ValueError):
            chat_service.validate_attachments([{"kind": "image", "name": "bad.jpg", "mimeType": "image/jpeg", "sizeBytes": 1, "dataBase64": "!!!not-base64!!!"}])

    def test_http_multimodal_payload_and_empty_message_with_attachment(self):
        import base64
        from contextlib import nullcontext

        img_b64 = base64.b64encode(b"\xff\xd8\xff\xd9").decode("ascii")
        captured = []

        class MockOpener:
            def open(self, request, timeout):
                captured.append(json.loads(request.data))
                return nullcontext(iter([
                    'data: {"choices":[{"delta":{"content":"看到了图片和文件"}}]}\n'.encode("utf-8"),
                    b"data: [DONE]\n",
                ]))

        attachments = [
            {
                "id": "img-1",
                "kind": "image",
                "name": "shot.jpg",
                "mimeType": "image/jpeg",
                "sizeBytes": 4,
                "dataBase64": img_b64,
                "thumbnailBase64": img_b64,
            },
            {
                "id": "txt-1",
                "kind": "file",
                "name": "readme.txt",
                "mimeType": "text/plain",
                "sizeBytes": 5,
                "textContent": "abcde",
            },
        ]
        with patch.dict(os.environ, {"TOKENBOARD_CHAT_BACKEND": "http"}):
            with patch.object(chat_service.urllib.request, "build_opener", return_value=MockOpener()):
                events = list(chat_service.stream_chat(self.store, message="", attachments=attachments))

        self.assertEqual(events[0]["type"], "session")
        self.assertEqual(events[0]["title"], "shot.jpg")
        self.assertEqual(events[-1]["type"], "done")

        user_msg = captured[0]["messages"][-1]
        self.assertEqual(user_msg["role"], "user")
        self.assertIsInstance(user_msg["content"], list)
        self.assertEqual(user_msg["content"][0]["type"], "text")
        self.assertIn("【附件：readme.txt】", user_msg["content"][0]["text"])
        self.assertEqual(user_msg["content"][1]["type"], "image_url")
        self.assertEqual(user_msg["content"][1]["image_url"]["url"], f"data:image/jpeg;base64,{img_b64}")

        saved = self.store.get_session(events[0]["sessionId"])
        saved_atts = saved["messages"][0]["details"]["attachments"]
        self.assertEqual(len(saved_atts), 2)
        self.assertNotIn("dataBase64", saved_atts[0])
        self.assertNotIn("textContent", saved_atts[1])

    def test_pi_attachment_temp_file_args_and_cleanup(self):
        import base64

        args_log = Path(self.tmp_dir.name) / "pi_att_args.json"
        seen_exists_log = Path(self.tmp_dir.name) / "pi_att_exists.json"
        fake_pi = Path(self.tmp_dir.name) / "fake-pi-att"
        fake_pi.write_text(
            "#!/usr/bin/env python3\n"
            "import json, os, sys\n"
            "args = sys.argv[1:]\n"
            f"open({str(args_log)!r}, 'w', encoding='utf-8').write(json.dumps(args, ensure_ascii=False))\n"
            "at_paths = [a[1:] for a in args if a.startswith('@')]\n"
            f"open({str(seen_exists_log)!r}, 'w', encoding='utf-8').write(json.dumps([os.path.isfile(p) for p in at_paths]))\n"
            "print(json.dumps({'type': 'message_update', 'assistantMessageEvent': {'type': 'text_delta', 'delta': '收到附件'}}), flush=True)\n"
            "print(json.dumps({'type': 'message_end', 'message': {'role': 'assistant', 'stopReason': 'stop'}}), flush=True)\n"
            "print(json.dumps({'type': 'agent_end'}), flush=True)\n",
            encoding="utf-8",
        )
        fake_pi.chmod(0o755)

        img_b64 = base64.b64encode(b"\xff\xd8\xff\xd9").decode("ascii")
        attachments = [
            {
                "id": "img-1",
                "kind": "image",
                "name": "photo.jpg",
                "mimeType": "image/jpeg",
                "sizeBytes": 4,
                "dataBase64": img_b64,
            },
            {
                "id": "code-1",
                "kind": "file",
                "name": "hello.py",
                "mimeType": "text/x-python",
                "sizeBytes": 12,
                "textContent": "print('hi')",
            },
        ]
        with patch.dict(os.environ, {"TOKENBOARD_CHAT_BACKEND": "pi", "TOKENBOARD_PI_BIN": str(fake_pi)}, clear=False):
            events = list(chat_service.stream_chat(self.store, message="看看这两个", attachments=attachments))

        self.assertEqual(events[-1]["type"], "done")
        recorded = json.loads(args_log.read_text(encoding="utf-8"))
        at_args = [a for a in recorded if a.startswith("@")]
        self.assertEqual(len(at_args), 1)
        self.assertEqual(json.loads(seen_exists_log.read_text(encoding="utf-8")), [True])
        self.assertFalse(os.path.exists(at_args[0][1:]))
        self.assertIn("【附件：hello.py】", recorded[-1])
        self.assertIn("print('hi')", recorded[-1])


if __name__ == "__main__":
    unittest.main()
