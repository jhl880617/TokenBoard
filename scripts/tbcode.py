#!/usr/bin/env python3
"""Compatibility wrapper redirecting `scripts/tbcode.py` to standalone `tbcode/cli.py`."""

from __future__ import annotations

import importlib.util
from pathlib import Path
import sys

_ROOT = Path(__file__).resolve().parent.parent
if str(_ROOT) not in sys.path:
    sys.path.insert(0, str(_ROOT))
if str(_ROOT / "backend") not in sys.path:
    sys.path.insert(0, str(_ROOT / "backend"))

# Load tbcode/cli.py directly by path so importing this wrapper as module `tbcode`
# when `scripts/` is on sys.path never shadows the `tbcode` package.
_SPEC = importlib.util.spec_from_file_location("_tbcode_cli_impl", _ROOT / "tbcode" / "cli.py")
if _SPEC is None or _SPEC.loader is None:
    raise ImportError("Unable to locate tbcode/cli.py")
_IMPL = importlib.util.module_from_spec(_SPEC)
sys.modules.setdefault("_tbcode_cli_impl", _IMPL)
_SPEC.loader.exec_module(_IMPL)
cli = _IMPL

for _name in dir(_IMPL):
    if not _name.startswith("__"):
        globals()[_name] = getattr(_IMPL, _name)

if __name__ == "__main__":
    raise SystemExit(_IMPL.main())
