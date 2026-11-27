import json
import sqlite3
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest.mock import patch

import sys
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "backend"))

from code_adapters.native import NativeCodeAdapter
from code_adapters.rpc import StdioRPC
from code_adapters.t3_history import T3History
from code_service import CodeConfigStore, CodeService


class FixtureRPC:
    def __init__(self, command, on_message):
        self.codex = command[1] == "app-server"
        self.callback = on_message
        self.alive = True
        self.calls = []
        self.started = threading.Event()
        self.finished = threading.Event()
        self.cwd = None

    def request(self, method, params, **kwargs):
        self.calls.append((method, params))
        if method == "initialize":
            return {}
        if method in ("thread/list", "session/list"):
            return {}
        if method == "thread/start":
            self.cwd = params["cwd"]
            return {"thread": {"id": "fixture", "cwd": self.cwd}, "model": "test-model"}
        if method == "session/new":
            self.cwd = params["cwd"]
            return {"sessionId": "fixture", "models": {"availableModels": [{"modelId": "test-model"}]}}
        if method in ("session/set_model", "thread/name/set", "thread/resume"):
            return {}
        if method == "session/load":
            self.callback({"method": "session/update", "params": {"sessionId": "fixture", "update": {
                "sessionUpdate": "user_message_chunk", "content": {"type": "text", "text": "原有问题"}}}})
            return {}
        if method == "turn/start":
            self.callback({"method": "item/agentMessage/delta", "params": {
                "threadId": "fixture", "itemId": "model-response-" + str(len(self.calls)), "delta": "测试回复"}})
            self.started.set()
            return {"turn": {"id": "fixture-turn"}}
        if method == "session/prompt":
            self.callback({"method": "session/update", "params": {"sessionId": "fixture", "update": {
                "sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "测试回复"}}}})
            self.started.set()
            if not self.finished.wait(2):
                raise RuntimeError("等待停止超时")
            return {"stopReason": "cancelled"}
        if method == "turn/interrupt":
            self.callback({"method": "turn/completed", "params": {"threadId": "fixture", "turn": {"status": "interrupted"}}})
            self.finished.set()
            return {}
        if method == "model/list":
            return {"data": [{"id": "test-model"}]}
        raise AssertionError(method)

    def notify(self, method, params=None):
        self.calls.append((method, params))
        if method == "session/cancel":
            self.finished.set()

    def reply(self, identifier, result):
        self.calls.append(("reply", (identifier, result)))

    def reject(self, identifier):
        self.calls.append(("reject", identifier))

    def close(self):
        self.alive = False
        self.finished.set()


class NativeCodeAdapterTests(unittest.TestCase):
    def test_stdio_transport_delivers_events_and_responses(self):
        program = (
            "import json, sys\n"
            "for line in sys.stdin:\n"
            " request = json.loads(line)\n"
            " print(json.dumps({'method':'session/update','params':{'ok':True}}), flush=True)\n"
            " print(json.dumps({'id':request['id'],'result':{'ok':True}}), flush=True)\n"
        )
        updates = []
        rpc = StdioRPC([sys.executable, "-u", "-c", program], updates.append)
        try:
            self.assertEqual(rpc.request("initialize", {}, timeout=2), {"ok": True})
            self.assertEqual(updates[0]["method"], "session/update")
        finally:
            rpc.close()
        self.assertEqual(updates[-1]["method"], "tokenboard/transportClosed")

    def test_create_stream_stop_and_list_for_each_harness(self):
        with tempfile.TemporaryDirectory(prefix="tb-harness-", dir="/tmp") as work:
            for engine in ("codex", "antigravity", "grok"):
                with self.subTest(engine=engine):
                    adapter = NativeCodeAdapter(engine, transport=FixtureRPC, grok_sessions=work, t3_history=T3History(Path(work) / "missing.sqlite"))
                    self.addCleanup(adapter.shutdown_all)
                    with patch.object(adapter, "_binary", return_value=sys.executable):
                        service = CodeService(native_adapters={engine: adapter},
                                              config_store=CodeConfigStore(Path(work) / "code.json"))
                        self.addCleanup(service.close)
                        with patch.object(service.git, "allowed_roots", return_value=[Path(work).resolve()]):
                            detail = service.create_session(cwd=work, engine=engine, title="测试会话")
                        sid = f"{engine}:fixture"
                        self.assertEqual(detail["session"]["id"], sid)
                        self.assertTrue(service.has_session(sid))
                        self.assertEqual(service.list_sessions(engine=engine)["sessions"][0]["title"], "测试会话")
                        service.send_message(sid, text="测试问题")
                        rpc = adapter._rpc
                        self.assertTrue(rpc.started.wait(1))
                        if engine != "codex":
                            rpc.callback({"id": 91, "method": "session/request_permission", "params": {
                                "sessionId": "fixture", "options": [{"name": "本次允许", "optionId": "allow_once"}],
                                "toolCall": {"title": "测试操作"},
                            }})
                            request = service.get_session_detail(sid)["pendingApprovals"][0]
                            service.respond_approval(sid, request["id"], decision={"value": "本次允许"})
                            self.assertIn(("reply", (91, {"outcome": {"outcome": "selected", "optionId": "allow_once"}})), rpc.calls)
                        self.assertTrue(service.abort(sid)["ok"])
                        self.assertTrue(rpc.finished.wait(1))
                        until = time.monotonic() + 1
                        while adapter.is_session_hot(sid) and time.monotonic() < until:
                            time.sleep(0.01)
                        timeline = service.get_session_detail(sid)["timeline"]
                        self.assertEqual([item["text"] for item in timeline], ["测试问题", "测试回复"])
                        self.assertFalse(adapter.is_session_hot(sid))
                        rpc.started.clear()
                        rpc.finished.clear()
                        service.send_message(sid, text="继续测试")
                        self.assertTrue(rpc.started.wait(1))
                        self.assertTrue(service.abort(sid)["ok"])
                        self.assertTrue(rpc.finished.wait(1))

    def test_grok_history_can_be_listed_and_opened_without_starting_grok(self):
        with tempfile.TemporaryDirectory(prefix="tb-grok-history-", dir="/tmp") as work:
            folder = Path(work) / "project" / "fixture"
            folder.mkdir(parents=True)
            (folder / "summary.json").write_text(json.dumps({
                "info": {"id": "fixture", "cwd": work}, "session_summary": "Grok 历史", "num_chat_messages": 2,
                "created_at": "2026-11-21T00:00:00Z", "updated_at": "2026-11-22T00:00:00Z",
            }))
            rows = [{"type": "system", "content": "忽略"},
                    {"type": "user", "content": "<user_query>\n你好\n</user_query>"},
                    {"type": "reasoning", "summary": [{"type": "summary_text", "text": "推理摘要"}]},
                    {"type": "assistant", "content": [{"type": "text", "text": "你好。"}]}]
            (folder / "chat_history.jsonl").write_text("".join(json.dumps(row) + "\n" for row in rows))
            synthetic = folder.with_name("synthetic")
            synthetic.mkdir()
            (synthetic / "summary.json").write_text(json.dumps({"info": {"id": "synthetic", "cwd": work}}))
            (synthetic / "chat_history.jsonl").write_text(json.dumps({
                "type": "user", "content": "后台通知", "synthetic_reason": "notification",
            }) + "\n")
            adapter = NativeCodeAdapter("grok", transport=FixtureRPC, grok_sessions=work, t3_history=T3History(Path(work) / "missing.sqlite"))
            with patch.object(adapter, "_binary", return_value=sys.executable):
                one, = adapter.list_sessions()
                self.assertEqual(one.id, "grok:fixture")
                detail = adapter.get_session_detail(one.id)
                self.assertEqual([item["text"] for item in detail["timeline"] if item["text"]], ["你好", "你好。"])
                self.assertEqual(detail["timeline"][1]["thinking"], "推理摘要")
                self.assertIsNone(adapter._rpc)

    def test_cli_discovery_and_upgrade_do_not_require_recreating_adapter(self):
        with tempfile.TemporaryDirectory(prefix="tb-cli-install-", dir="/tmp") as work:
            executable = Path(work) / "codex"
            adapter = NativeCodeAdapter("codex", transport=FixtureRPC)
            self.addCleanup(adapter.shutdown_all)
            with patch.object(adapter, "_binary", side_effect=lambda: str(executable) if executable.exists() else None):
                self.assertFalse(adapter.detect().ready)
                executable.write_text("first revision")
                self.assertTrue(adapter.detect().ready)
                first = adapter._connection()
                running = adapter._register({"id": "active", "cwd": work})
                running.summary.running = True
                executable.write_text("updated executable")
                self.assertIs(adapter._connection(), first)
                running.summary.running = False
                self.assertIsNot(adapter._connection(), first)
                self.assertFalse(first.alive)

    def test_codex_keeps_human_threads_and_saved_reasoning(self):
        adapter = NativeCodeAdapter("codex", transport=FixtureRPC)
        self.addCleanup(adapter.shutdown_all)
        thread = {"id": "parent", "cwd": "/tmp", "preview": "用户问题", "turns": [{"items": [
            {"id": "u", "type": "userMessage", "content": [{"type": "text", "text": "用户问题"}]},
            {"id": "r", "type": "reasoning", "summary": ["已有的推理摘要"]},
            {"id": "a", "type": "agentMessage", "text": "回答"},
        ]}]}
        with (
            patch.object(adapter, "_binary", return_value=sys.executable),
            patch.object(FixtureRPC, "request", side_effect=[
                {}, {"data": [thread, {"id": "child", "cwd": "/tmp", "source": {"subAgent": "review"}}]},
                {"thread": thread},
            ]),
        ):
            item, = adapter.list_sessions()
            self.assertEqual(item.id, "codex:parent")
            timeline = adapter.get_session_detail(item.id)["timeline"]
            self.assertEqual(timeline[1]["thinking"], "已有的推理摘要")

    def test_t3_antigravity_history_is_read_only_and_filters_notifications(self):
        with tempfile.TemporaryDirectory(prefix="tb-t3-history-", dir="/tmp") as work:
            db = Path(work) / "t3.sqlite"
            with sqlite3.connect(db) as conn:
                conn.executescript("""
                    CREATE TABLE projection_projects(project_id, workspace_root, deleted_at);
                    CREATE TABLE orchestration_v2_projection_threads(
                        thread_id, project_id, title, created_at, updated_at, default_provider, deleted_at, archived_at);
                    CREATE TABLE orchestration_v2_projection_messages(message_id, thread_id, role, created_at, payload_json);
                    INSERT INTO projection_projects VALUES ('p', '/tmp', NULL);
                    INSERT INTO orchestration_v2_projection_threads VALUES
                        ('ok', 'p', '历史会话', '2026-01-01', '2026-01-02', 'antigravity', NULL, NULL),
                        ('notice', 'p', '通知', '2026-01-01', '2026-01-02', 'antigravity', NULL, NULL);
                """)
                conn.executemany("INSERT INTO orchestration_v2_projection_messages VALUES (?, ?, ?, '2026-01-01', ?)", [
                    ("u", "ok", "user", json.dumps({"createdBy": "user", "text": "问题"})),
                    ("a", "ok", "assistant", json.dumps({"createdBy": "agent", "text": "回答"})),
                    ("n", "notice", "user", json.dumps({"createdBy": "user", "text": "通知", "notification": True})),
                ])
            adapter = NativeCodeAdapter("antigravity", transport=FixtureRPC, t3_history=T3History(db))
            with patch.object(adapter, "_binary", return_value=None):
                item, = adapter.list_sessions()
                self.assertTrue(item.read_only)
                detail = adapter.get_session_detail(item.id)
                self.assertEqual([row["text"] for row in detail["timeline"]], ["问题", "回答"])
                identifier, session = adapter._find(item.id)
                with self.assertRaisesRegex(ValueError, "T3 历史会话"):
                    adapter._ensure_loaded(identifier, session)
