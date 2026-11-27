"""Export the owner's dashboard detector (.pt) for Pinova.

  dashboard_model_export.py model.pt OUT_DIR [--note TEXT] [--tflite FILE]

Writes OUT_DIR/model.onnx (server), OUT_DIR/model.tflite (phones, exported
in Docker by tools/publish_dashboard_model.ps1 and passed with --tflite),
benches both on the real dashboard photos (dashboard_model_bench.py) and
writes OUT_DIR/manifest.json with the classes, input size, checksums and
the bench. Upload the folder on the web dashboard (Mô hình quét đồng hồ).
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import sys
from datetime import datetime, timezone

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.append(HERE)
sys.path.append(os.path.dirname(HERE))

import dashboard_model_bench as bench  # noqa: E402
from scan.detector import CLASSES  # noqa: E402


def sha256(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("pt")
    ap.add_argument("out")
    ap.add_argument("--tflite", required=True)
    ap.add_argument("--note", default="")
    ap.add_argument("--n", type=int, default=200)
    args = ap.parse_args()

    from ultralytics import YOLO

    model = YOLO(args.pt)
    names = [model.names[i] for i in sorted(model.names)]
    if names != list(CLASSES):
        sys.exit(f"classes differ from the reader's 19: {names}")
    ckpt = getattr(model, "ckpt", {}) or {}
    train = ckpt.get("train_args") or {}
    imgsz = int(train.get("imgsz") or 640)
    os.makedirs(args.out, exist_ok=True)
    onnx = model.export(format="onnx", imgsz=imgsz)
    shutil.copyfile(onnx, os.path.join(args.out, "model.onnx"))
    shutil.copyfile(args.tflite, os.path.join(args.out, "model.tflite"))

    results = {}
    for kind in ("onnx", "tflite"):
        report = bench.run(os.path.join(args.out, f"model.{kind}"), args.n)
        results[kind] = {"passed": report["passed"], "total": report["total"], "groups": report["groups"],
                         "n": args.n}
        print(kind, "PASSED" if report["passed"] else "FAILED", json.dumps(report["total"]))

    stamp = datetime.now(timezone.utc)
    metrics = {k: round(v, 4) for k, v in (ckpt.get("train_metrics") or {}).items() if isinstance(v, float)}
    manifest = {
        "version": "yolo26s-" + stamp.strftime("%Y%m%d-%H%M"),
        "classes": list(CLASSES),
        "imgsz": imgsz,
        "note": args.note,
        "files": {kind: {"sha256": sha256(os.path.join(args.out, f"model.{kind}")),
                         "bytes": os.path.getsize(os.path.join(args.out, f"model.{kind}"))}
                  for kind in ("onnx", "tflite")},
        "bench": results,
        "source": {"pt": os.path.basename(args.pt), "ptSha256": sha256(args.pt),
                   "trainedAt": ckpt.get("date"), "ultralytics": ckpt.get("version"),
                   "epochs": train.get("epochs"), "val": metrics},
        "exportedAt": stamp.isoformat().replace("+00:00", "Z"),
    }
    with open(os.path.join(args.out, "manifest.json"), "w", encoding="utf-8") as fh:
        json.dump(manifest, fh, ensure_ascii=False, indent=1)
    print("version", manifest["version"], "->", os.path.abspath(args.out))
    sys.exit(0 if all(r["passed"] for r in results.values()) else 1)


if __name__ == "__main__":
    main()
