import json
import sqlite3
from contextlib import closing
import sys
import tempfile
import unittest
from datetime import datetime
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "backend"))
from native_usage import (
    AntigravityUsageReader,
    ClaudeCodeUsageReader,
    CodexUsageReader,
    GrokUsageReader,
    NativeClaudeCodeUsageReader,
    PiUsageReader,
    TZ,
    WorkBuddyGatewayUsageReader,
    daily_activity,
    summarize,
)
from pricing import PriceBook
import native_usage


class NativeUsageChecks(unittest.TestCase):
    def test_codex_display_preserves_other_channels(self):
        self.assertEqual(native_usage.channel_label("OpenAI", "codex"), "Codex")
        self.assertEqual(native_usage.channel_label("OpenAI", "openai"), "OpenAI")
        self.assertEqual(native_usage.channel_label("自定义", "codex"), "自定义")


    def test_antigravity_orchestrator_prices_the_recorded_models_once(self):
        def field(number, data):
            key = number * 8 + (2 if isinstance(data, bytes) else 0)
            tag = bytes((key,)) if key < 128 else bytes((key % 128 + 128, key // 128))
            return tag + (bytes((len(data),)) + data if isinstance(data, bytes) else bytes((data,)))

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            brain = root / "brain"
            transcript = brain / "session" / ".system_generated" / "logs" / "transcript.jsonl"
            transcript.parent.mkdir(parents=True)
            now = datetime(2026, 12, 1, 12, tzinfo=TZ)
            planner = "gemini-pro-orchestrator-neon"
            worker = "gemini-flash-worker-agy"
            events = [
                {"step_index": step, "model": model, "created_at": now.isoformat(),
                 "input_tokens": 100_000, "cache_read_tokens": 50_000, "output_tokens": 10_000}
                for step, model in ((1, planner), (2, worker), (2, worker), (3, worker), (4, planner), (5, ""))
            ]
            transcript.write_text("".join(json.dumps(event) + "\n" for event in events))
            reader = AntigravityUsageReader([brain])
            self.assertEqual([row["model"] for row in reader.records(now)], [
                "antigravity/gemini-4-neon", "antigravity/gemini-4-hydrogen",
                "antigravity/gemini-4-hydrogen", "antigravity/gemini-4-neon",
            ])

            path = root / "conversations" / "session.db"
            path.parent.mkdir()
            with closing(sqlite3.connect(path)) as db, db:
                db.execute("CREATE TABLE steps (idx INTEGER PRIMARY KEY, metadata BLOB)")
                db.execute("CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB)")
                db.executemany("INSERT INTO steps VALUES (?, ?)", [
                    (1, field(20, b"")), (2, field(20, field(3, 7))),
                    (3, field(20, field(3, 8))), (4, b"\xff"), (5, field(20, field(3, 9))),
                ])
                db.executemany("INSERT INTO gen_metadata VALUES (?, ?)", [
                    (0, field(1, field(19, planner.encode()) + field(21, b"Orchestrator (Neon)"))),
                    (7, field(1, field(19, worker.encode()) + field(21, b"Gemini 4 Hydrogen (Orchestrator)"))),
                    (8, field(1, field(19, worker.encode()) + field(21, b"Claude Sonnet 5.5"))),
                    (9, field(1, field(19, b"gemini-4-neon"))),
                ])

            rows = reader.records(now)
            self.assertEqual([row["model"] for row in rows], [
                "antigravity/gemini-4-neon", "antigravity/gemini-4-hydrogen",
                "antigravity/claude-sonnet-5.5", "antigravity/gemini-4-neon",
                "antigravity/gemini-4-neon",
            ])
            self.assertEqual([(row["input"], row["output"], row["cache_read"]) for row in rows],
                             [(150_000, 10_000, 50_000)] * 5)
            table = Path(native_usage.__file__).with_name("official_prices.json")
            book = PriceBook(json.loads(table.read_text()))
            costs = [native_usage._cost(row, row["channel"], row["model"], book) for row in rows]
            for actual, expected in zip(costs, (0.4575, 0.22875, 0.305, 0.4575, 0.4575)):
                self.assertAlmostEqual(actual, expected)

    def test_native_claude_code_reader_parses_projects_and_deduplicates(self):
        with tempfile.TemporaryDirectory() as directory:
            proj = Path(directory) / "proj-a"
            proj.mkdir()
            jsonl = proj / "sess.jsonl"
            lines = [
                {
                    "type": "assistant",
                    "timestamp": "2026-11-09T12:00:00Z",
                    "requestId": "req-1",
                    "message": {
                        "id": "msg-1",
                        "model": "claude-opus-5-5",
                        "usage": {"input_tokens": 100, "output_tokens": 20, "cache_read_input_tokens": 300, "cache_creation_input_tokens": 50},
                    },
                },
                {
                    "type": "assistant",
                    "timestamp": "2026-11-09T12:00:02Z",
                    "requestId": "req-1",
                    "message": {
                        "id": "msg-1",
                        "model": "claude-opus-5-5",
                        "usage": {"input_tokens": 120, "output_tokens": 40, "cache_read_input_tokens": 300, "cache_creation_input_tokens": 50},
                    },
                },
                {
                    "type": "assistant",
                    "timestamp": "2026-11-09T12:05:00Z",
                    "requestId": "req-2",
                    "message": {"id": "msg-2", "model": "<synthetic>", "usage": {"input_tokens": 10, "output_tokens": 10}},
                },
            ]
            jsonl.write_text("\n".join(map(json.dumps, lines)) + "\n{broken", encoding="utf-8")
            now = datetime(2026, 11, 9, 23, 30, tzinfo=TZ)
            rows = NativeClaudeCodeUsageReader(directory).records(now)
            self.assertIs(ClaudeCodeUsageReader, NativeClaudeCodeUsageReader)
            self.assertEqual(len(rows), 1)
            row = rows[0]
            self.assertEqual(row["provider"], "claude-code")
            self.assertEqual((row["input"], row["cache_read"], row["cache_write"], row["output"], row["total"]), (470, 300, 50, 40, 510))
            prices = json.loads((Path(__file__).resolve().parents[1] / "backend/official_prices.json").read_text())
            report = summarize(rows, now, PriceBook(prices))["today"]["models"][0]
            self.assertTrue(report["priced"])

    def test_grok_and_antigravity_and_workbuddy_readers_and_dedup(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            # Grok session
            gsess = root / "grok/s1"
            gsess.mkdir(parents=True)
            (gsess / "usage.json").write_text(json.dumps({
                "sessionId": "g-1",
                "updatedAt": "2026-11-24T10:00:00Z",
                "turns": [
                    {
                        "turnNumber": 1,
                        "endedAt": "2026-11-24T09:30:00Z",
                        "modelUsage": {
                            "grok-4.7-build": {
                                "inputTokens": 1000,
                                "outputTokens": 100,
                                "cachedReadTokens": 800,
                                "cacheCreationTokens": 0,
                                "reasoningTokens": 25,
                                "totalTokens": 1100,
                                "modelCalls": 3,
                            }
                        },
                    }
                ],
            }), encoding="utf-8")

            # Antigravity transcript (input_tokens is uncached, separate from cache_read_tokens)
            ag_conv = root / "agy/conv-1/.system_generated/logs"
            ag_conv.mkdir(parents=True)
            (ag_conv / "transcript.jsonl").write_text(json.dumps({
                "step_index": 2,
                "created_at": "2026-11-24T09:40:00Z",
                "model": "gemini-4-neon-medium",
                "input_tokens": 500,
                "cache_read_tokens": 1500,
                "output_tokens": 100,
            }) + "\n", encoding="utf-8")

            # WorkBuddy Gateway stats + Pi dedup
            wb_stats = root / "stats.json"
            wb_stats.write_text(json.dumps({
                "requests": [
                    {"model": "deepseek-v4.1-flash", "at": 1795513200000, "status": 200, "inputTokens": 400, "outputTokens": 50, "cachedTokens": 300, "totalTokens": 450},
                    {"model": "deepseek-v4.1-flash", "at": 1795513205000, "status": 500, "inputTokens": 400, "outputTokens": 0, "cachedTokens": 0, "totalTokens": 400},
                ]
            }), encoding="utf-8")

            pi_dir = root / "pi"
            pi_dir.mkdir()
            (pi_dir / "s.jsonl").write_text("\n".join(map(json.dumps, [
                {"timestamp": "2026-11-24T09:50:00Z", "message": {"provider": "workbuddy", "model": "deepseek-v4.1-flash", "usage": {"input": 400, "output": 50, "totalTokens": 450}}},
                {"timestamp": "2026-11-24T09:55:00Z", "message": {"provider": "openai", "model": "gpt-6-luna", "usage": {"input": 100, "output": 20, "totalTokens": 120}}},
            ])), encoding="utf-8")

            now = datetime(2026, 11, 24, 23, 0, tzinfo=TZ)
            g_rows = GrokUsageReader(root / "grok").records(now)
            self.assertEqual(len(g_rows), 1)
            self.assertEqual((g_rows[0]["provider"], g_rows[0]["requests"], g_rows[0]["cache_read"]), ("grok", 3, 800))

            ag_rows = AntigravityUsageReader([root / "agy"]).records(now)
            self.assertEqual(len(ag_rows), 1)
            self.assertEqual((ag_rows[0]["provider"], ag_rows[0]["input"], ag_rows[0]["cache_read"], ag_rows[0]["total"]), ("antigravity", 2000, 1500, 2100))

            wb_rows = WorkBuddyGatewayUsageReader(wb_stats).records(now)
            self.assertEqual(len(wb_rows), 1)
            self.assertEqual((wb_rows[0]["provider"], wb_rows[0]["total"]), ("workbuddy", 450))

            pi_rows = PiUsageReader(pi_dir, skip_providers=("workbuddy",)).records(now)
            self.assertEqual([r["provider"] for r in pi_rows], ["openai"])

    def test_missing_codex_directory_returns_empty_gracefully(self):
        with tempfile.TemporaryDirectory() as directory:
            rows = CodexUsageReader(Path(directory) / "missing-sessions").records()
            self.assertEqual(rows, [])

    def test_claude_code_model_prices_and_haiku_long_prompt_tier(self):
        prices = json.loads((Path(__file__).resolve().parents[1] / "backend/official_prices.json").read_text())
        book = PriceBook(prices)
        now = datetime(2026, 11, 9, 12, tzinfo=TZ)
        def row(model, input_tokens, output_tokens):
            return {"at": now.timestamp(), "model": model, "input": input_tokens,
                    "output": output_tokens, "total": input_tokens + output_tokens,
                    "cache_read": 0, "cache_write": 0, "reasoning": 0,
                    "channel": "Claude Code", "provider": "claude-code",
                    "price_provider": "claude-code"}
        report = summarize([row("claude-sonnet-5", 1_000_000, 0),
                            row("claude-haiku-5.5", 100_000, 100_000)], now, book)["today"]
        by_model = {item["model"]: item for item in report["models"]}
        self.assertAlmostEqual(by_model["claude-sonnet-5"]["cost_usd"], 2.0)
        self.assertAlmostEqual(by_model["claude-haiku-5.5"]["cost_usd"], 0.06)
        long_prompt = summarize([row("claude-haiku-5.5", 100_001, 0)], now, book)["today"]["models"][0]
        self.assertAlmostEqual(long_prompt["cost_usd"], 100_001 * 0.5 / 1_000_000)

    def test_workbuddy_step5_official_prices(self):
        prices = json.loads((Path(__file__).resolve().parents[1] / "backend/official_prices.json").read_text())
        book = PriceBook(prices)
        now = datetime(2026, 12, 2, 12, tzinfo=TZ).timestamp()
        expected = {"input": 1.0, "output": 2.7, "cacheRead": 0.1, "cacheWrite": 0.0}
        for model in ("step-5", "step-5-preview", "Workbuddy/step-5", "Workbuddy/step-5-preview"):
            rates, currency, _ = book.resolve("workbuddy", model, now)
            self.assertEqual(currency, "USD")
            self.assertEqual(rates, expected)

    def test_workbuddy_minimax_m4_official_prices(self):
        prices = json.loads((Path(__file__).resolve().parents[1] / "backend/official_prices.json").read_text())
        book = PriceBook(prices)
        now = datetime(2026, 12, 4, 12, tzinfo=TZ).timestamp()
        expected = {"input": 0.8, "output": 3.1, "cacheRead": 0.05, "cacheWrite": 0.0}
        for model in ("minimax-m4", "MiniMax-M4", "Workbuddy/minimax-m4", "Workbuddy/MiniMax-M4"):
            rates, currency, _ = book.resolve("workbuddy", model, now)
            self.assertEqual(currency, "USD")
            self.assertEqual(rates, expected)

    def test_ultrafast_has_zero_cost_without_pricing_other_models(self):
        prices = json.loads((Path(__file__).resolve().parents[1] / "backend/official_prices.json").read_text())
        book = PriceBook(prices)
        now = datetime(2026, 10, 29, 12, tzinfo=TZ)
        row = {"at": now.timestamp(), "model": "TrytokenFactory/deepseek-v4.1-flash-1017-ultrafast",
               "input": 1000000, "output": 500000, "total": 1500000,
               "cache_read": 250000, "cache_write": 100000, "reasoning": 0}
        result = summarize([row], now, book)["today"]["models"][0]
        self.assertTrue(result["priced"])
        self.assertEqual(result["cost_usd"], 0)
        self.assertIsNone(book.resolve("TrytokenFactory", "deepseek-v4.1-flash", now.timestamp()))

    def test_only_changed_session_is_reconciled(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            sessions = root / "logs"
            sessions.mkdir()
            event = {"type": "token_usage_record", "timestamp": "2026-10-27T01:00:00Z",
                     "payload": {"turn_id": "a", "usage": {"input_tokens": 10, "output_tokens": 3}}}
            for name in ("one.jsonl", "two.jsonl"):
                (sessions / name).write_text(json.dumps(event) + "\n")
            database = root / "usage.sqlite3"
            reader = CodexUsageReader(sessions, native_snapshot_path=database)
            now = datetime(2026, 10, 27, 10, tzinfo=TZ)
            self.assertEqual(len(reader.records(now)), 2)
            with patch("native_usage.tokenboard_snapshot.upsert", wraps=native_usage.tokenboard_snapshot.upsert) as write:
                (sessions / "one.jsonl").write_text(json.dumps(event) + "\n" + json.dumps(event) + "\n")
                records = reader.records(now)
                self.assertEqual(len(records), 3)
                self.assertEqual(write.call_args.args[2], {"codex": {"one.jsonl"}})
                self.assertEqual(len(write.call_args.args[1]), 2)
                (sessions / "one.jsonl").write_text("")
                self.assertEqual(len(reader.records(now)), 1)
                self.assertEqual(len(reader._historical(set(), database)), 1)
                self.assertEqual(len(CodexUsageReader(sessions).records(now)), 1)

    def test_unchanged_live_sessions_skip_snapshot_rewrite(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            sessions = root / "sessions"
            sessions.mkdir()
            path = sessions / "one.jsonl"
            event = {"type": "token_usage_record", "timestamp": "2026-10-27T01:00:00Z",
                     "payload": {"turn_id": "a", "usage": {"input_tokens": 10, "output_tokens": 3}}}
            path.write_text(json.dumps(event) + "\n")
            database = root / "native.sqlite3"
            reader = CodexUsageReader(sessions, native_snapshot_path=database)
            now = datetime(2026, 10, 27, 10, tzinfo=TZ)
            with patch('native_usage.tokenboard_snapshot.upsert', wraps=native_usage.tokenboard_snapshot.upsert) as upsert:
                first = reader.records(now)
                self.assertEqual(reader.records(now), first)
                self.assertEqual(upsert.call_count, 1)
                database.touch()
                self.assertEqual(reader.records(now), first)
                self.assertEqual(upsert.call_count, 2)
                with path.open('a') as stream:
                    event['timestamp'] = '2026-10-27T01:10:00Z'
                    stream.write(json.dumps(event) + '\n')
                self.assertEqual(len(reader.records(now)), 2)
                self.assertEqual(upsert.call_count, 3)
                path.unlink()
                self.assertEqual(len(reader.records(now)), 2)
                self.assertEqual(upsert.call_count, 4)

    def test_daily_activity_groups_models_prices_and_excludes_outside_range(self):
        now = datetime(2026, 10, 27, 12, tzinfo=TZ)
        def row(day, model, input_tokens, output_tokens):
            return {"at": datetime(2026, 10, day, 10, tzinfo=TZ).timestamp(), "model": model,
                    "input": input_tokens, "output": output_tokens, "total": input_tokens + output_tokens,
                    "cache_read": 0, "cache_write": 0, "reasoning": 0}
        prices = PriceBook({"providerCurrency": {"codex": "USD", "workbuddy": "USD"},
                            "providers": {"codex": {"models": {"gpt-test": {"input": 1, "output": 2}}},
                                          "workbuddy": {"models": {"test": {"input": 2, "output": 4}}}}})
        rows = [row(27, "gpt-test", 100, 20), row(27, "gpt-test", 20, 10),
                row(26, "WorkBuddy/test", 30, 10), row(28, "gpt-test", 999, 0)]
        activity = daily_activity(rows, now, prices)
        self.assertEqual(activity["endDate"], "2026-10-27")
        self.assertEqual(len(activity["days"]), 2)
        today = activity["days"][-1]["models"][0]
        self.assertEqual((today["tokenCount"], today["requestCount"], today["providerID"]), (150, 2, "codex"))
        self.assertAlmostEqual(today["estimatedCostUSD"], 0.00018)
        self.assertEqual(activity["days"][0]["models"][0]["providerID"], "workbuddy")

    def test_devin_uses_bundled_price_and_display_label(self):
        now = datetime(2026, 11, 11, 12, tzinfo=TZ)
        prices = PriceBook(json.loads((Path(__file__).resolve().parents[1] / "backend" / "official_prices.json").read_text()))
        row = {"at": datetime(2026, 11, 11, 10, tzinfo=TZ).timestamp(), "model": "devin/swe-2-flash",
               "input": 1_000_000, "output": 100_000, "total": 1_100_000,
               "cache_read": 400_000, "cache_write": 0, "reasoning": 0}
        model = daily_activity([row], now, prices)["days"][0]["models"][0]
        self.assertEqual((model["providerID"], model["source"], model["name"]), ("devin", "Devin", "swe-2-flash"))
        # 600k 未缓存输入 × 0.6 + 100k 输出 × 3 + 400k 缓存读取 × 0.06（每百万 token 美元）
        self.assertAlmostEqual(model["estimatedCostUSD"], 0.36 + 0.3 + 0.024)

    def test_live_models_history_and_comparable_periods(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            sessions = root / "sessions"
            sessions.mkdir()
            events = [
                {"type": "turn_context", "payload": {"turn_id": "a", "model": "Ciyuan/example"}},
                {"type": "token_usage_record", "timestamp": "2026-10-27T01:00:00Z",
                 "payload": {"turn_id": "a", "usage": {"input_tokens": 100, "cached_input_tokens": 30,
                             "output_tokens": 20, "reasoning_output_tokens": 5, "total_tokens": 120}}},
                {"type": "turn_context", "payload": {"turn_id": "b", "model": "gpt-example"}},
                {"type": "token_usage_record", "timestamp": "2026-10-26T01:00:00Z",
                 "payload": {"turn_id": "b", "usage": {"input_tokens": 70, "output_tokens": 10}}},
                {"type": "token_usage_record", "timestamp": "2026-10-26T03:00:00Z",
                 "payload": {"turn_id": "b", "usage": {"input_tokens": 500, "output_tokens": 0}}},
            ]
            (sessions / "a.jsonl").write_text("\n".join(json.dumps(x) for x in events) + "\n")
            database = root / "snapshot.sqlite3"
            with closing(sqlite3.connect(database)) as db:
                db.execute("CREATE TABLE usage_snapshots (source,session_id,record_id,occurred_at,model,usage_json,request_count)")
                at = datetime(2026, 10, 27, 9, tzinfo=TZ).timestamp()
                for source, session in (("codex", "a.jsonl"), ("codex", "deleted.jsonl"), ("opencode", "old")):
                    db.execute("INSERT INTO usage_snapshots VALUES (?,?,?,?,?,?,?)", (source, session, "saved", at,
                               "gpt-saved", json.dumps({"inputTokens": 20, "outputTokens": 5}), 1))
                db.commit()
            reader = CodexUsageReader(sessions, database)
            now = datetime(2026, 10, 27, 10, tzinfo=TZ)
            records = reader.records(now)
            self.assertEqual(len(records), 4)  # 3 live plus deleted Codex; no duplicates or OpenCode
            report = summarize(records, now)["today"]
            self.assertEqual(report["previous_total"], 80)  # excludes the previous day's 11:00 event
            models = {x["model"]: x for x in report["models"]}
            self.assertEqual(models["Ciyuan/example"]["channel"], "Ciyuan")
            self.assertEqual(models["Ciyuan/example"]["reasoning"], 5)
            self.assertTrue(models["Ciyuan/example"]["reasoning_complete"])
            self.assertFalse(models["gpt-saved"]["reasoning_complete"])
            self.assertEqual(sum(models["Ciyuan/example"]["buckets"]), 120)
            self.assertEqual(reader.records(now), records)
            with (sessions / "a.jsonl").open("a") as f:
                f.write(json.dumps({"type": "token_usage_record", "timestamp": "2026-10-27T01:30:00Z",
                                    "payload": {"turn_id": "a", "usage": {"input_tokens": 8, "output_tokens": 2}}}) + "\n")
            updated = summarize(reader.records(now), now)["today"]
            changed = next(x for x in updated["models"] if x["model"] == "Ciyuan/example")
            self.assertEqual(changed["total"], 130)
            self.assertFalse(changed["reasoning_complete"])

    def test_new_history_survives_session_deletion_without_duplication(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            sessions = root / "sessions"
            sessions.mkdir()
            path = sessions / "one.jsonl"
            events = [{"type": "turn_context", "payload": {"turn_id": "a", "model": "WorkBuddy/test"}},
                      {"type": "token_usage_record", "timestamp": "2026-10-27T01:00:00Z",
                       "payload": {"turn_id": "a", "usage": {"input_tokens": 10, "output_tokens": 3,
                                                               "reasoning_output_tokens": 2}}}]
            path.write_text("\n".join(map(json.dumps, events)) + "\n")
            reader = CodexUsageReader(sessions, native_snapshot_path=root / "native.sqlite3")
            now = datetime(2026, 10, 27, 10, tzinfo=TZ)
            live = reader.records(now)
            self.assertEqual(len(live), 1)
            path.unlink()
            restored = reader.records(now)
            self.assertEqual(len(restored), 1)
            self.assertEqual(restored[0]["total"], 13)
            self.assertEqual(restored[0]["reasoning"], 2)

    def test_antigravity_opus_5_5_and_custom_price_override(self):
        prices = json.loads((Path(__file__).resolve().parents[1] / "backend/official_prices.json").read_text())
        book = PriceBook(prices)
        now = datetime(2026, 11, 24, 12, tzinfo=TZ)
        for model_name in ("claude-opus-5-5", "claude-opus-5.5"):
            row = {
                "at": now.timestamp(),
                "model": f"antigravity/{model_name}",
                "provider": "antigravity",
                "price_provider": "antigravity",
                "channel": "antigravity",
                "input": 1_000_000,
                "output": 100_000,
                "cache_read": 500_000,
                "cache_write": 0,
                "reasoning": 0,
                "total": 1_100_000,
            }
            summary = summarize([row], now, book)["today"]["models"][0]
            self.assertTrue(summary["priced"], model_name)
            # 500k uncached * 4 + 100k output * 20 + 500k cacheRead * 0.2 = 2.0 + 2.0 + 0.1 = 4.1
            self.assertAlmostEqual(summary["cost_usd"], 4.1)

    def test_agy_native_models_reads_uncheckpointed_wal(self):
        import sqlite3
        from backend.native_usage import _agy_native_models

        def encode_varint(value: int) -> bytes:
            out = bytearray()
            while True:
                chunk = value & 0x7F
                value >>= 7
                if value:
                    out.append(chunk | 0x80)
                else:
                    out.append(chunk)
                    return bytes(out)

        def proto_varint(field, value):
            return encode_varint((field << 3) | 0) + encode_varint(value)

        def proto_bytes(field, payload: bytes):
            return encode_varint((field << 3) | 2) + encode_varint(len(payload)) + payload

        with tempfile.TemporaryDirectory() as tmp:
            db_path = Path(tmp) / "agy.sqlite"
            conn = sqlite3.connect(db_path)
            try:
                conn.execute("PRAGMA journal_mode=WAL")
                conn.execute("PRAGMA wal_autocheckpoint=0")
                conn.execute("CREATE TABLE steps (idx INTEGER PRIMARY KEY, metadata BLOB)")
                conn.execute("CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB)")
                conn.commit()
                conn.execute("PRAGMA wal_checkpoint(TRUNCATE)")

                # 写入仅留在 WAL 中、尚未 checkpoint 到主库的记录
                step_meta = proto_bytes(20, proto_varint(3, 7))
                gen_data = proto_bytes(1, proto_bytes(21, b"claude-sonnet-5"))
                conn.execute("INSERT INTO steps (idx, metadata) VALUES (?, ?)", (1, step_meta))
                conn.execute("INSERT INTO gen_metadata (idx, data) VALUES (?, ?)", (7, gen_data))
                conn.commit()

                wal_path = Path(f"{db_path}-wal")
                self.assertTrue(wal_path.is_file() and wal_path.stat().st_size > 0)
                models = _agy_native_models(db_path, [1])
                self.assertEqual(models, {1: "claude-sonnet-5"})
            finally:
                conn.close()


if __name__ == "__main__":
    unittest.main()
