"""Read saved Antigravity conversations from T3's local projections."""
from contextlib import closing
import json
import sqlite3
from pathlib import Path


class T3History:
    def __init__(self, path=None):
        self.path = Path(path) if path else Path.home() / ".t3/userdata/statev2.sqlite"

    def _read(self, sql, arguments=()):
        if not self.path.is_file():
            return []
        try:
            with closing(sqlite3.connect(self.path.resolve().as_uri() + "?mode=ro", uri=True, timeout=0.4)) as db:
                return db.execute(sql, arguments).fetchall()
        except sqlite3.Error:
            return []

    def threads(self):
        return self._read("""
            SELECT t.thread_id, p.workspace_root, t.title, t.created_at, t.updated_at
            FROM orchestration_v2_projection_threads t
            JOIN projection_projects p ON p.project_id = t.project_id
            WHERE t.default_provider = 'antigravity' AND t.deleted_at IS NULL AND t.archived_at IS NULL
              AND p.deleted_at IS NULL AND EXISTS (
                SELECT 1 FROM orchestration_v2_projection_messages m
                WHERE m.thread_id = t.thread_id AND m.role = 'user'
                  AND json_valid(m.payload_json) AND json_extract(m.payload_json, '$.createdBy') = 'user'
                  AND NOT COALESCE(json_extract(m.payload_json, '$.notification'), 0)
                  AND length(trim(json_extract(m.payload_json, '$.text'))) > 0
              )
            ORDER BY t.updated_at DESC
        """)

    def messages(self, identifier):
        return self._read("""
            SELECT message_id, role, created_at, payload_json
            FROM orchestration_v2_projection_messages
            WHERE thread_id = ? AND role IN ('user', 'assistant')
            ORDER BY created_at, rowid
        """, (identifier,))

    @staticmethod
    def text(payload, role):
        try:
            row = json.loads(payload)
            if role == "user" and (row.get("createdBy") != "user" or row.get("notification")):
                return ""
            text = row.get("text")
            return text if isinstance(text, str) else ""
        except (ValueError, AttributeError):
            return ""
