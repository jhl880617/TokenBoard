"""Tests for TokenBoard Code daemon, Pi adapter, Level-B sync hub, Git diff, and tbcode CLI."""

from __future__ import annotations

from http.server import ThreadingHTTPServer
import json
import os
from pathlib import Path
import queue
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest import mock
from urllib.error import HTTPError
from urllib.request import Request, urlopen

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "backend"))
sys.path.insert(0, str(ROOT))

from code_adapters.base import strip_ansi  # noqa: E402
from code_adapters.pi_adapter import PiAdapter, parse_pi_session_file  # noqa: E402
import code_qr  # noqa: E402
import code_service  # noqa: E402
import native_server  # noqa: E402
import tbcode.cli as tbcode  # noqa: E402


class DummySnapshotSource:
    def read(self):
        return {"version": 1, "generatedAt": "2026-11-24T09:00:00Z", "isDemo": False, "isStale": False}


def _make_fake_pi_script(folder: Path) -> Path:
    script = folder / "fake-pi.py"
    script.write_text(
        """#!/usr/bin/env python3
import json, sys, time

state = {"thinkingLevel": "low", "name": "", "model": {"provider": "workbuddy", "id": "deepseek-v4.1-flash"}}
session_file = None
args = sys.argv[1:]
for i, a in enumerate(args):
    if a == "--session" and i + 1 < len(args):
        session_file = args[i + 1]

if "--version" in args:
    print("pi 1.6.0-test", flush=True)
    sys.exit(0)

def emit(obj):
    sys.stdout.write(json.dumps(obj, ensure_ascii=False) + "\\n")
    sys.stdout.flush()

for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    cmd = json.loads(line)
    ctype = cmd.get("type")
    rid = cmd.get("id")
    if ctype == "get_state":
        emit({"id": rid, "type": "response", "command": "get_state", "success": True, "data": state})
    elif ctype == "get_commands":
        emit({"id": rid, "type": "response", "command": "get_commands", "success": True, "data": {"commands": [{"name": "compact", "description": "压缩上下文", "source": "builtin"}, {"name": "skill:plan", "description": "设计方案", "source": "skill"}]}})
    elif ctype == "get_available_models":
        emit({"id": rid, "type": "response", "command": "get_available_models", "success": True, "data": {"models": [{"provider": "workbuddy", "id": "deepseek-v4.1-flash", "name": "DeepSeek V4.1 Flash", "reasoning": True, "contextWindow": 1000000, "input": ["text", "image"]}]}})
    elif ctype == "compact":
        emit({"type": "auto_compaction_start"})
        emit({"id": rid, "type": "response", "command": "compact", "success": True})
        emit({"type": "auto_compaction_end"})
    elif ctype == "set_thinking_level":
        state["thinkingLevel"] = cmd.get("level", "low")
        emit({"id": rid, "type": "response", "command": "set_thinking_level", "success": True})
    elif ctype == "set_model":
        state["model"] = {"provider": cmd.get("provider"), "id": cmd.get("modelId")}
        emit({"id": rid, "type": "response", "command": "set_model", "success": True, "data": state["model"]})
    elif ctype == "set_session_name":
        state["name"] = cmd.get("name", "")
        emit({"type": "session_info_changed", "name": state["name"]})
        emit({"id": rid, "type": "response", "command": "set_session_name", "success": True})
    elif ctype == "abort":
        emit({"id": rid, "type": "response", "command": "abort", "success": True})
        emit({"type": "agent_end", "messages": []})
    elif ctype == "prompt":
        msg = cmd.get("message", "")
        emit({"id": rid, "type": "response", "command": "prompt", "success": True})
        emit({"type": "agent_start"})
        if msg == "need-approval":
            emit({"type": "extension_ui_request", "id": "req-1", "method": "confirm", "title": "执行危险命令", "message": "rm -rf /tmp/demo"})
        else:
            emit({"type": "message_start", "message": {"role": "assistant"}})
            emit({"type": "message_update", "assistantMessageEvent": {"type": "thinking_delta", "delta": "先检查上下文"}})
            emit({"type": "tool_execution_start", "toolCallId": "tc-1", "toolName": "edit", "args": {"path": "app.py", "oldText": "a = 1", "newText": "a = 2"}})
            emit({"type": "tool_execution_end", "toolCallId": "tc-1", "toolName": "edit", "result": {"content": [{"type": "text", "text": "\\x1b[32mok\\x1b[0m"}]}, "isError": False})
            emit({"type": "message_update", "assistantMessageEvent": {"type": "text_delta", "delta": "已完成修改"}})
            emit({"type": "message_end", "message": {"role": "assistant", "content": [{"type": "text", "text": "已完成修改"}], "stopReason": "stop", "durationMs": 420}})
            emit({"type": "agent_end", "messages": []})
    elif ctype == "extension_ui_response":
        emit({"type": "message_start", "message": {"role": "assistant"}})
        emit({"type": "message_update", "assistantMessageEvent": {"type": "text_delta", "delta": f"确认结果: {cmd.get('confirmed')}"}})
        emit({"type": "message_end", "message": {"role": "assistant", "content": [{"type": "text", "text": f"确认结果: {cmd.get('confirmed')}"}], "stopReason": "stop"}})
        emit({"type": "agent_end", "messages": []})
""",
        encoding="utf-8",
    )
    os.chmod(script, 0o755)
    return script


class CodeServiceTests(unittest.TestCase):
    def test_parse_pi_session_jsonl_tree_and_diffs(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            proj = root / "demo-proj"
            proj.mkdir()
            sfile = root / "sessions" / "sess-1.jsonl"
            sfile.parent.mkdir(parents=True)
            lines = [
                {"type": "session", "version": 3, "id": "sess-1", "timestamp": "2026-11-24T08:00:00Z", "cwd": str(proj)},
                {"type": "model_change", "id": "m1", "parentId": None, "timestamp": "2026-11-24T08:00:01Z", "provider": "workbuddy", "modelId": "deepseek-v4.1-flash"},
                {"type": "session_info", "id": "si1", "parentId": "m1", "timestamp": "2026-11-24T08:00:02Z", "name": "修复登录状态"},
                {"type": "message", "id": "sys0", "parentId": "si1", "timestamp": "2026-11-24T08:00:02Z", "message": {"role": "system", "content": "hidden system prompt"}},
                {"type": "message", "id": "u1", "parentId": "sys0", "timestamp": "2026-11-24T08:00:03Z", "message": {"role": "user", "content": "帮我改一下 hello.py"}},
                # Orphan branch that should NOT appear in active chain
                {"type": "message", "id": "orphan-1", "parentId": "u1", "timestamp": "2026-11-24T08:00:04Z", "message": {"role": "user", "content": "废弃分支消息"}},
                {"type": "message", "id": "a1", "parentId": "u1", "timestamp": "2026-11-24T08:00:05Z", "message": {
                    "role": "assistant",
                    "provider": "workbuddy",
                    "model": "deepseek-v4.1-flash",
                    "durationMs": 510,
                    "content": [
                        {"type": "thinking", "thinking": "先定位 hello.py"},
                        {"type": "toolCall", "toolCallId": "tc-edit", "toolName": "edit", "input": {"path": "hello.py", "oldText": "x = 1", "newText": "x = 2"}},
                        {"type": "text", "text": "已将 x 更新为 2。"},
                    ],
                }},
                {"type": "message", "id": "tr1", "parentId": "a1", "timestamp": "2026-11-24T08:00:06Z", "message": {
                    "role": "toolResult",
                    "toolCallId": "tc-edit",
                    "toolName": "edit",
                    "isError": False,
                    "durationMs": 18,
                    "content": [{"type": "text", "text": "\x1b[32mApplied edit\x1b[0m"}],
                }},
            ]
            sfile.write_text("\n".join(json.dumps(x, ensure_ascii=False) for x in lines) + "\n", encoding="utf-8")

            parsed = parse_pi_session_file(sfile, include_timeline=True)
            self.assertIsNotNone(parsed)
            summary = parsed["summary"]
            self.assertEqual(summary.title, "修复登录状态")
            self.assertEqual(summary.model, "workbuddy/deepseek-v4.1-flash")
            self.assertEqual(summary.git_added, 1)
            self.assertEqual(summary.git_removed, 1)

            timeline = parsed["timeline"]
            roles = [item["role"] for item in timeline]
            self.assertEqual(roles, ["user", "assistant", "tool"])
            self.assertFalse(any("hidden system prompt" in item.get("text", "") for item in timeline))
            self.assertFalse(any("废弃分支" in item.get("text", "") for item in timeline))
            tc = timeline[2]["toolCall"]
            self.assertEqual(tc["kind"], "edit")
            self.assertEqual(strip_ansi(tc["output"]), "Applied edit")
            self.assertEqual(tc["diff"]["added"], 1)
            self.assertIn("+x = 2", tc["diff"]["text"])

    def test_code_detail_uses_known_file_without_waiting_for_rpc(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            adapter = PiAdapter(sessions_dir=root / "sessions", pi_bin=str(_make_fake_pi_script(root)))
            try:
                detail = adapter.create_session(cwd=str(root), title="详情测试")
                sid = detail["session"]["id"]
                runner = adapter._hot_sessions[sid]
                with mock.patch.object(adapter, "_scan_files", side_effect=AssertionError("不应扫描历史")), \
                     mock.patch.object(runner, "request", side_effect=AssertionError("详情不应等待 RPC")):
                    result = adapter.get_session_detail(sid)
                self.assertEqual(result["session"]["id"], sid)
                self.assertTrue(any(command["name"] == "compact" for command in result["commands"]))
            finally:
                adapter.shutdown_all()

    def test_archive_restore_and_trash_code_session(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            adapter = PiAdapter(sessions_dir=root / "sessions")
            svc = code_service.CodeService(pi_adapter=adapter, config_store=code_service.CodeConfigStore(root / "code.json"), native_adapters={})
            history = root / "sessions" / "fixture.jsonl"
            history.parent.mkdir()
            history.write_text(json.dumps({
                "type": "session", "version": 3, "id": "fixture",
                "timestamp": "2026-11-24T08:00:00Z", "cwd": str(root),
            }) + "\n", encoding="utf-8")
            try:
                self.assertEqual(len(svc.list_sessions()["sessions"]), 1)
                svc.manage_session("fixture", "archive")
                self.assertEqual(svc.list_sessions()["sessions"], [])
                self.assertTrue(svc.list_sessions(include_archived=True)["sessions"][0]["archived"])
                self.assertTrue(history.is_file())

                svc.manage_session("fixture", "restore")
                self.assertFalse(svc.list_sessions()["sessions"][0]["archived"])
                with mock.patch.object(svc.hub, "active_client_info", return_value=(1, ["cli"])):
                    with self.assertRaisesRegex(ValueError, "正在使用"):
                        svc.manage_session("fixture", "trash")

                trashed = root / "fixture-in-trash.jsonl"
                with mock.patch("code_adapters.pi_adapter.subprocess.run",
                                side_effect=lambda argv, **_: Path(argv[1]).rename(trashed)) as trash:
                    self.assertEqual(svc.manage_session("fixture", "trash"), {"ok": True})
                    self.assertEqual(trash.call_args.args[0], ["/usr/bin/trash", str(history)])
                self.assertTrue(trashed.is_file())
                self.assertIsNone(adapter.get_session_file_path("fixture"))
            finally:
                svc.close()

    def test_git_status_and_diff_and_traversal_guard(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            os.environ["TOKENBOARD_ALLOWED_ROOT"] = str(root)
            try:
                repo = root / "repo"
                repo.mkdir()
                subprocess.run(["git", "init"], cwd=repo, check=True, capture_output=True)
                subprocess.run(["git", "config", "user.email", "test@example.com"], cwd=repo, check=True, capture_output=True)
                subprocess.run(["git", "config", "user.name", "Test"], cwd=repo, check=True, capture_output=True)
                f = repo / "main.py"
                f.write_text("line1\nline2\n", encoding="utf-8")
                subprocess.run(["git", "add", "main.py"], cwd=repo, check=True, capture_output=True)
                subprocess.run(["git", "commit", "-m", "init"], cwd=repo, check=True, capture_output=True)

                f.write_text("line1\nline2_changed\nline3\n", encoding="utf-8")
                (repo / "new.txt").write_text("hello\nworld\n", encoding="utf-8")

                adapter = PiAdapter(sessions_dir=root / "sessions")
                git_svc = code_service.WorkspaceGitService(adapter)
                res = git_svc.git_status_and_diff(str(repo))
                self.assertTrue(res["isGitRepo"])
                paths = {item["path"] for item in res["files"]}
                self.assertEqual(paths, {"main.py", "new.txt"})
                main_diff = git_svc.git_status_and_diff(str(repo), rel_path="main.py")
                self.assertIn("+line2_changed", main_diff["diffText"])

                # Disallowed outside path returns safe empty result
                bad = git_svc.git_status_and_diff("/etc")
                self.assertFalse(bad["isGitRepo"])
            finally:
                os.environ.pop("TOKENBOARD_ALLOWED_ROOT", None)

    def test_level_b_multi_client_sse_and_approval_sync(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            os.environ["TOKENBOARD_ALLOWED_ROOT"] = str(root)
            os.environ["TOKENBOARD_CODE_CONFIG"] = str(root / "code-config.json")
            try:
                fake_pi = _make_fake_pi_script(root)
                proj = root / "work"
                proj.mkdir()
                adapter = PiAdapter(sessions_dir=root / "pi-sessions", pi_bin=str(fake_pi))
                svc = code_service.CodeService(pi_adapter=adapter, native_adapters={})
                token = "a" * 36
                handler_cls = native_server.make_handler(DummySnapshotSource(), token, code_svc=svc)
                server = ThreadingHTTPServer(("127.0.0.1", 0), handler_cls)
                server.daemon_threads = True
                port = server.server_port
                t = threading.Thread(target=server.serve_forever, daemon=True)
                t.start()
                try:
                    base = f"http://127.0.0.1:{port}"
                    # 401 guard
                    with self.assertRaises(HTTPError) as ctx:
                        urlopen(f"{base}/api/v1/code/status", timeout=5)
                    self.assertEqual(ctx.exception.code, 401)

                    def call(method, path, body=None):
                        data = json.dumps(body).encode("utf-8") if body is not None else None
                        headers = {"Authorization": f"Bearer {token}"}
                        if data is not None:
                            headers["Content-Type"] = "application/json"
                        req = Request(base + path, data=data, headers=headers, method=method)
                        with urlopen(req, timeout=8) as r:
                            return r.status, json.loads(r.read().decode("utf-8"))

                    st_code, st_body = call("GET", "/api/v1/code/status")
                    self.assertEqual(st_code, 200)
                    self.assertTrue(st_body["ok"])

                    _, created = call("POST", "/api/v1/code/sessions", {"cwd": str(proj), "title": "同屏测试", "client": "cli"})
                    sid = created["session"]["id"]
                    manage = f"/api/v1/code/sessions/{sid}/manage"
                    self.assertEqual(call("POST", manage, {"action": "archive"}), (200, {"ok": True}))
                    _, archived = call("GET", "/api/v1/code/sessions?includeArchived=1")
                    self.assertTrue(next(row for row in archived["sessions"] if row["id"] == sid)["archived"])
                    self.assertEqual(call("POST", manage, {"action": "restore"}), (200, {"ok": True}))

                    # Subscribe TWO SSE clients simultaneously: ios + cli
                    ios_q: queue.Queue[dict] = queue.Queue()
                    cli_q: queue.Queue[dict] = queue.Queue()
                    stop_flag = threading.Event()

                    def pump_sse(client_kind, out_q, after_seq=0):
                        req = Request(
                            f"{base}/api/v1/code/sessions/{sid}/events?afterSeq={after_seq}&client={client_kind}",
                            headers={"Authorization": f"Bearer {token}"},
                        )
                        try:
                            with urlopen(req, timeout=10) as resp:
                                for raw in resp:
                                    if stop_flag.is_set():
                                        break
                                    line = raw.decode("utf-8", errors="replace").strip()
                                    if line.startswith("data:"):
                                        obj = json.loads(line[5:].strip())
                                        if obj.get("type") != "heartbeat":
                                            out_q.put(obj)
                        except Exception:
                            pass

                    t_ios = threading.Thread(target=pump_sse, args=("ios", ios_q), daemon=True)
                    t_cli = threading.Thread(target=pump_sse, args=("cli", cli_q), daemon=True)
                    t_ios.start()
                    t_cli.start()

                    # Wait briefly for both subscriptions to register
                    def wait_event(q, etype, timeout=5.0):
                        deadline = threading.Event()
                        end_t = __import__("time").monotonic() + timeout
                        seen = []
                        while __import__("time").monotonic() < end_t:
                            try:
                                evt = q.get(timeout=0.1)
                                seen.append(evt)
                                if evt.get("type") == etype:
                                    return evt, seen
                            except queue.Empty:
                                continue
                        raise AssertionError(f"Timeout waiting for {etype}; seen={[e.get('type') for e in seen]}")

                    cc_evt, _ = wait_event(ios_q, "clients_changed")
                    # Trigger a prompt requiring approval from iOS client
                    call("POST", f"/api/v1/code/sessions/{sid}/messages", {"text": "need-approval", "client": "ios"})

                    req_ios, _ = wait_event(ios_q, "approval_request")
                    req_cli, _ = wait_event(cli_q, "approval_request")
                    self.assertEqual(req_ios["data"]["request"]["id"], "req-1")
                    self.assertEqual(req_cli["data"]["request"]["id"], "req-1")

                    # Resolve from CLI -> iOS must receive approval_resolved + streamed reply!
                    call("POST", f"/api/v1/code/sessions/{sid}/approvals/req-1", {"confirmed": True, "client": "cli"})
                    res_ios, _ = wait_event(ios_q, "approval_resolved")
                    self.assertEqual(res_ios["data"]["resolvedBy"], "cli")
                    done_cli, _ = wait_event(cli_q, "assistant_done")
                    self.assertIn("True", done_cli["data"]["text"])

                    # Disconnect replay check via afterSeq=1
                    replay_q: queue.Queue[dict] = queue.Queue()
                    t_rep = threading.Thread(target=pump_sse, args=("ios", replay_q, 1), daemon=True)
                    t_rep.start()
                    rep_done, _ = wait_event(replay_q, "assistant_done")
                    self.assertIn("True", rep_done["data"]["text"])

                    # Independent models & resources routes
                    _, mod_res = call("GET", "/api/v1/code/models")
                    self.assertTrue(mod_res["models"])
                    self.assertEqual(mod_res["models"][0]["contextWindow"], 1000000)
                    _, res_res = call("GET", f"/api/v1/code/sessions/{sid}/resources")
                    self.assertTrue(any(c["name"] == "compact" for c in res_res["commands"]))

                    # Slash /compact command + attachment upload
                    import base64 as _b64
                    call("POST", f"/api/v1/code/sessions/{sid}/messages", {"text": "/compact", "client": "ios"})
                    wait_event(ios_q, "notice")
                    img_b64 = _b64.b64encode(b"fake-png-bytes").decode("ascii")
                    call("POST", f"/api/v1/code/sessions/{sid}/messages", {
                        "text": "",
                        "attachments": [{"kind": "image", "name": "shot.png", "mimeType": "image/png", "dataBase64": img_b64}],
                        "client": "ios",
                    })
                    u_evt, _ = wait_event(ios_q, "user_message")
                    stop_flag.set()
                finally:
                    server.shutdown()
                    server.server_close()
                    svc.close()
            finally:
                os.environ.pop("TOKENBOARD_ALLOWED_ROOT", None)
                os.environ.pop("TOKENBOARD_CODE_CONFIG", None)

    def test_real_pi_binary_state_and_create_session(self):
        adapter = PiAdapter()
        if not adapter.resolve_binary():
            self.skipTest("pi binary not installed")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            proj = root / "real-pi-proj"
            proj.mkdir()
            real_adapter = PiAdapter(sessions_dir=root / "sessions")
            try:
                detail = real_adapter.create_session(cwd=str(proj), title="RealPiProbe", thinking_level="low")
                self.assertEqual(detail["session"]["title"], "RealPiProbe")
                self.assertEqual(detail["session"]["thinkingLevel"], "low")
                res = real_adapter.fetch_commands_and_models(detail["session"]["id"])
                self.assertIsInstance(res["models"], list)
            finally:
                real_adapter.shutdown_all()

    def test_tbcode_config_and_pair_commands(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cfg_path = root / "code-config.json"
            tok_dir = root / "conf"
            tok_dir.mkdir()
            tok_file = tok_dir / "native-api-token"
            tok_file.write_text("x" * 36 + "\n", encoding="utf-8")
            os.environ["TOKENBOARD_CODE_CONFIG"] = str(cfg_path)
            os.environ["TOKENBOARD_CONFIG_DIR"] = str(tok_dir)
            try:
                old_conf = tbcode.CONF
                tbcode.CONF = tok_dir
                try:
                    rc = tbcode.main(["config", "--lan", "on", "--tunnel-url", "https://demo.example.com", "--device-name", "TestMac"])
                    self.assertEqual(rc, 0)
                    saved = json.loads(cfg_path.read_text(encoding="utf-8"))
                    self.assertTrue(saved["lanEnabled"])
                    self.assertEqual(saved["tunnelUrl"], "https://demo.example.com")
                    self.assertEqual(saved["deviceName"], "TestMac")
                finally:
                    tbcode.CONF = old_conf
            finally:
                os.environ.pop("TOKENBOARD_CODE_CONFIG", None)
                os.environ.pop("TOKENBOARD_CONFIG_DIR", None)

    def test_code_qr_coreimage_decode_and_tbcode_qr(self):
        samples = [
            ("v1", "tokenboard://pair?v=1"),
            (
                "v7",
                "tokenboard://pair?v=1&device=MacMini&mode=auto&lan=http%3A%2F%2F192.168.31.144%3A8766&tailscale=https%3A%2F%2Fmac.tailnet.ts.net&token="
                + "A" * 34,
            ),
            (
                "v10",
                "tokenboard://pair?v=1&device=MacMini-Studio&mode=auto&lan=http%3A%2F%2F192.168.1.100%3A8766&tailscale=https%3A%2F%2Fmac-mini.tail000000.ts.net&tunnel=https%3A%2F%2Fcc.example.com&tsHost=mac-mini.tail000000.ts.net&token="
                + "Z" * 56,
            ),
            (
                "v15",
                "tokenboard://pair?v=1&device=MacPro&tunnel=https%3A%2F%2Fvery-long-tunnel-subdomain.example.com%2Fgateway&payload="
                + "x" * 360,
            ),
        ]
        swift_probe = (
            "import CoreImage\n"
            "import Foundation\n"
            "let det = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])!\n"
            "var out: [String] = []\n"
            "for p in CommandLine.arguments.dropFirst() {\n"
            "    let img = CIImage(contentsOf: URL(fileURLWithPath: p))!\n"
            "    let msg = (det.features(in: img).first as? CIQRCodeFeature)?.messageString ?? \"\"\n"
            "    out.append(msg)\n"
            "}\n"
            "print(String(data: try JSONSerialization.data(withJSONObject: out), encoding: .utf8)!)\n"
        )
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            png_paths: list[str] = []
            for label, payload in samples:
                term = code_qr.render_terminal(payload, ansi=False)
                self.assertTrue(any(ch in term for ch in ("▀", "▄", "█")), label)
                png = root / f"{label}.png"
                code_qr.write_png(payload, png, scale=6, border=4)
                png_paths.append(str(png))

            res = subprocess.run(
                ["/usr/bin/swift", "-", *png_paths],
                input=swift_probe,
                text=True,
                capture_output=True,
                check=True,
            )
            decoded = json.loads(res.stdout.strip())
            self.assertEqual(decoded, [p for _, p in samples])

            # Verify tbcode pair --qr prints terminal QR while keeping printed text token masked.
            cfg_path = root / "code-config.json"
            tok_dir = root / "conf"
            tok_dir.mkdir()
            token_path = tok_dir / "native-api-token"
            token_path.write_text("SecretTok1234567890SecretTok1234567890\n", encoding="utf-8")
            token_path.chmod(0o600)
            os.environ["TOKENBOARD_CODE_CONFIG"] = str(cfg_path)
            os.environ["TOKENBOARD_CONFIG_DIR"] = str(tok_dir)
            try:
                old_conf = tbcode.CONF
                tbcode.CONF = tok_dir
                try:
                    proc = subprocess.run(
                        [sys.executable, str(ROOT / "scripts/tbcode.py"), "pair", "--qr"],
                        env=os.environ.copy(),
                        text=True,
                        capture_output=True,
                        check=True,
                    )
                    self.assertIn("█", proc.stdout)
                    self.assertIn("Secr...7890", proc.stdout)
                    self.assertNotIn("SecretTok1234567890SecretTok1234567890", proc.stdout)
                finally:
                    tbcode.CONF = old_conf
            finally:
                os.environ.pop("TOKENBOARD_CODE_CONFIG", None)
                os.environ.pop("TOKENBOARD_CONFIG_DIR", None)


if __name__ == "__main__":
    unittest.main()
