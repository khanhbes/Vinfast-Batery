"""Export the owner's dashboard detector (.pt) for Pinova.

  dashboard_model_export.py model.pt OUT_DIR [--note TEXT] [--tflite FILE]

Writes OUT_DIR/model.onnx (server) and OUT_DIR/model.tflite (phones, fp16,
converted from the ONNX by onnx2tf on this machine: Ultralytics' own TFLite
export runs on Linux/macOS only; or a file given with --tflite),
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


def to_tflite(onnx_path: str) -> str:
    """ONNX → fp16 TFLite with onnx2tf (NHWC input, same output as ONNX).

    onnx2tf checks the conversion on 20 sample images it downloads from
    GitHub; that download fails here, so the samples are the real dashboard
    photos (resized to 128 px), written where it looks for them."""
    import subprocess

    import numpy as np

    work = os.path.dirname(os.path.abspath(onnx_path))
    sample = os.path.join(work, "calibration_image_sample_data_20x128x128x3_float32.npy")
    images = [np.asarray(bench.load_gray(name).convert("RGB").resize((128, 128)), dtype=np.float32) / 255
              for name in list(bench.AS_IS) * 3][:20]
    np.save(sample, np.stack(images))
    out = os.path.join(work, "tflite_out")
    tool = os.path.join(os.path.dirname(sys.executable), "onnx2tf")
    subprocess.run([tool, "-i", os.path.abspath(onnx_path), "-o", out, "-nuo", "-osd", "--non_verbose"],
                   cwd=work, check=True)
    stem = os.path.splitext(os.path.basename(onnx_path))[0]
    path = os.path.join(out, f"{stem}_float16.tflite")
    if not os.path.isfile(path):
        sys.exit("onnx2tf produced no fp16 TFLite")
    return path


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("pt")
    ap.add_argument("out")
    ap.add_argument("--tflite")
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
    tflite = args.tflite or to_tflite(onnx)
    shutil.copyfile(tflite, os.path.join(args.out, "model.tflite"))

    # Grey is what the scanner feeds today; colour only when real colour
    # frames exist and it reads them better without more wrong numbers.
    input_kind = "gray"
    if bench.color_fixtures():
        onnx_out = os.path.join(args.out, "model.onnx")
        gray_color = bench.run(onnx_out, 1)["groups"]["color"]
        rgb = bench.run(onnx_out, args.n, input_kind="rgb")
        rgb_color = rgb["groups"]["color"]

        def right(g):
            return sum(r["right"] for r in g.values())

        def wrong(g):
            return sum(r["wrong"] for r in g.values())

        if rgb["passed"] and wrong(rgb_color) <= wrong(gray_color) and right(rgb_color) > right(gray_color):
            input_kind = "rgb"
        print("input", input_kind, "colour gray", json.dumps(gray_color), "rgb", json.dumps(rgb_color))

    results = {}
    for kind in ("onnx", "tflite"):
        report = bench.run(os.path.join(args.out, f"model.{kind}"), args.n, input_kind=input_kind)
        results[kind] = {"passed": report["passed"], "total": report["total"], "groups": report["groups"],
                         "n": args.n, "input": input_kind}
        print(kind, "PASSED" if report["passed"] else "FAILED", json.dumps(report["total"]))

    stamp = datetime.now(timezone.utc)
    metrics = {k: round(v, 4) for k, v in (ckpt.get("train_metrics") or {}).items() if isinstance(v, float)}
    manifest = {
        "version": "yolo26s-" + stamp.strftime("%Y%m%d-%H%M"),
        "classes": list(CLASSES),
        "imgsz": imgsz,
        "input": input_kind,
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
