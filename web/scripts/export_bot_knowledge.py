"""Write Pinova Bot's built-in guide for the app's basic mode (QA 172 GĐ4).

    cd web
    python scripts/export_bot_knowledge.py

Writes ``app/assets/assistant/knowledge_vi.json`` from
``assistant.knowledge.export_builtin()``. Run it after changing an entry of
``BUILTIN`` or a price, limit or plan in ``billing/features.py`` (some
bodies are built from them); ``tests/test_qa172_gd4_bot.py`` fails until the
asset matches. Reads nothing else and needs no network.
"""
from __future__ import annotations

import json
import sys
from pathlib import Path

WEB = Path(__file__).resolve().parents[1]
ASSET = WEB.parent / "app" / "assets" / "assistant" / "knowledge_vi.json"


def main() -> int:
    sys.path.append(str(WEB))
    from assistant.knowledge import export_builtin

    text = json.dumps(export_builtin(), ensure_ascii=False, indent=2) + "\n"
    ASSET.parent.mkdir(parents=True, exist_ok=True)
    ASSET.write_bytes(text.encode("utf-8"))
    print(f"{ASSET.relative_to(WEB.parent)}: {len(export_builtin()['entries'])} entries")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
