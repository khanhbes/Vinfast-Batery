"""Bench for the dashboard detector (ONNX or TFLite), same shots as the
phone's 7-segment bench (`app/test/unit/qa156_scan_bench_test.dart`).

Each real photo is cut the way the phone's guide window sees it, shifted,
nearer/further, tilted, darker/brighter, blurred and noisy; plus every
fixture as it is. A reading is right, missing or wrong; the gate is the one
of QA 156: wrong ≤ 1 %, right ≥ 95 % for battery %, ODO and temperature.

  python web/scripts/dashboard_model_bench.py model.onnx [--n 200] [--json out.json]
  python web/scripts/dashboard_model_bench.py model.tflite
  python web/scripts/dashboard_model_bench.py model.onnx --input rgb

Colour (28/11/2026): frames the scanner saved in colour (`frame-*.ppm` in
its log, or photos) go in `app/test/fixtures/dashboard_color/` with their
numbers in `truth.json` ({"file.png": [soc, odo, temp]}, null = not on the
screen). They are read as the phone would feed the model: grey for
`--input gray` (today's scanner), colour for `--input rgb`. Keep them out
of the training set.
"""
from __future__ import annotations

import argparse
import gzip
import json
import math
import os
import random
import struct
import sys

import numpy as np
from PIL import Image, ImageFilter

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.append(os.path.dirname(HERE))  # web/, appended (never shadows stdlib)

from scan.detector import CLASSES, decode, detect_two_pass, letterbox, read_fields  # noqa: E402

FIXTURES = os.path.join(HERE, "..", "..", "app", "test", "fixtures", "dashboard")
COLOR_FIXTURES = os.path.join(HERE, "..", "..", "app", "test", "fixtures", "dashboard_color")
# (file, glass rect in the photo, %, ODO, °C): the two photos of the phone bench.
PHOTOS = [
    ("feliz_photo_full", (101, 180, 1024, 830), 68, 4818, 31),
    ("feliz_photo_37", (150, 110, 812, 580), 37, 5494, 22),
]
# Every fixture read as it is (frames of the 68 % photo session).
AS_IS = {
    "feliz_frame0": (68, 4818, 31), "feliz_frame1": (68, 4818, 31), "feliz_frame2": (68, 4818, 31),
    "feliz_frame3": (68, 4818, 31), "feliz_frame4": (68, 4818, 31), "feliz_photo": (68, 4818, 31),
    "feliz_photo_full": (68, 4818, 31), "feliz_photo_37": (37, 5494, 22),
}
CAMERA_WINDOW_PX = 950.0
GATE_WRONG = 0.01
GATE_RIGHT = 0.95


def load_gray(name: str) -> Image.Image:
    raw = gzip.decompress(open(os.path.join(FIXTURES, name + ".gray.gz"), "rb").read())
    w, h = struct.unpack("<II", raw[:8])
    return Image.frombytes("L", (w, h), raw[8:8 + w * h])


def color_fixtures() -> list[tuple[str, tuple]]:
    """(file, (soc, odo, temp)) of the colour frames with known numbers."""
    truth = os.path.join(COLOR_FIXTURES, "truth.json")
    if not os.path.exists(truth):
        return []
    with open(truth, encoding="utf-8") as fh:
        table = json.load(fh)
    return [(name, tuple(want)) for name, want in sorted(table.items())
            if os.path.exists(os.path.join(COLOR_FIXTURES, name))]


def shots(count: int, far: bool, spread: float = 1.0, seed: int = 156):
    r = random.Random(seed)

    def span(a, b):
        return a + (b - a) * r.random()

    for i in range(count):
        yield dict(dx=span(-0.08, 0.08) * spread, dy=span(-0.08, 0.08) * spread,
                   scale=span(1.3, 1.9) if far else 1 + span(-0.15, 0.20) * spread,
                   tilt=span(-7, 7) * spread, gain=1 + span(-0.45, 0.30) * spread,
                   blur=r.randrange(3), noise=span(0, 8) * spread, seed=i)


def frame_for(src: Image.Image, glass, shot) -> Image.Image:
    """The guide window the phone would see for this shot."""
    gx0, gy0, gx1, gy1 = glass
    gw, gh = gx1 - gx0, gy1 - gy0
    ww, wh = gw * shot["scale"], gh * shot["scale"]
    cx = (gx0 + gx1) / 2 + shot["dx"] * gw
    cy = (gy0 + gy1) / 2 + shot["dy"] * gh
    roi_w, roi_h = ww * 1.24, wh * 1.36
    kc = CAMERA_WINDOW_PX / ww
    cam_w, cam_h = round(roi_w * kc), round(roi_h * kc)
    rad = math.radians(shot["tilt"])
    cos_t, sin_t = math.cos(rad), math.sin(rad)
    a, b = cos_t / kc, -sin_t / kc
    d, e = sin_t / kc, cos_t / kc
    c = cx - a * cam_w / 2 - b * cam_h / 2
    f = cy - d * cam_w / 2 - e * cam_h / 2
    img = src.transform((cam_w, cam_h), Image.AFFINE, (a, b, c, d, e, f), Image.BILINEAR)
    for _ in range(shot["blur"]):
        img = img.filter(ImageFilter.BoxBlur(1))
    arr = np.asarray(img, dtype=np.float32) * shot["gain"]
    if shot["noise"] > 0:
        rng = np.random.default_rng(shot["seed"])
        arr += (rng.random(arr.shape) + rng.random(arr.shape) + rng.random(arr.shape) - 1.5) * 2 * shot["noise"]
    return Image.fromarray(np.clip(arr, 0, 255).astype(np.uint8), "L")


class Runner:
    def __init__(self, path: str, imgsz: int = 640):
        self.imgsz = imgsz
        if path.endswith(".onnx"):
            import onnxruntime as ort
            self.session = ort.InferenceSession(path, providers=["CPUExecutionProvider"])
            self.name = self.session.get_inputs()[0].name
            self.kind = "onnx"
        else:
            try:
                from ai_edge_litert.interpreter import Interpreter
            except ImportError:
                from tensorflow.lite import Interpreter  # type: ignore
            self.interp = Interpreter(model_path=path)
            self.interp.allocate_tensors()
            self.inp = self.interp.get_input_details()[0]
            self.out = self.interp.get_output_details()[0]
            self.kind = "tflite"

    def boxes(self, image: Image.Image):
        return detect_two_pass(image.convert("RGB"), self._once)

    def _once(self, image: Image.Image):
        tensor, scale, px, py = letterbox(image, self.imgsz)
        if self.kind == "onnx":
            out = self.session.run(None, {self.name: tensor})[0]
        else:
            x = tensor if self.inp["shape"][1] == 3 else tensor.transpose(0, 2, 3, 1)
            self.interp.set_tensor(self.inp["index"], x.astype(np.float32))
            self.interp.invoke()
            out = self.interp.get_tensor(self.out["index"])
            # TFLite exports give boxes in 0..1 of the input; ONNX in pixels.
            if out.ndim == 3 and out.shape[1] == 4 + len(CLASSES) and float(np.abs(out[0, :4]).max()) <= 2:
                out = out.copy()
                out[0, :4] *= self.imgsz
        return decode(out, scale, px, py)


class Tally:
    def __init__(self):
        self.right = self.missing = self.wrong = 0

    def add(self, got, want):
        if got is None:
            self.missing += 1
        elif got == want:
            self.right += 1
        else:
            self.wrong += 1

    def rates(self):
        n = max(1, self.right + self.missing + self.wrong)
        return {"right": round(self.right / n, 4), "missing": round(self.missing / n, 4),
                "wrong": round(self.wrong / n, 4), "n": n}


def run(model: str, count: int, spread: float = 1.0, verbose: bool = False, input_kind: str = "gray") -> dict:
    runner = Runner(model)
    report = {"model": os.path.basename(model), "input": input_kind, "groups": {}, "failures": []}
    total = {k: Tally() for k in ("soc", "odo", "temp")}

    def score(group, image, want, tag):
        result = read_fields(runner.boxes(image))
        got = (result["soc"], result["odoKm"], result["tempC"])
        for key, g, w in zip(("soc", "odo", "temp"), got, want):
            group[key].add(g, w)
            total[key].add(g, w)
        if got != tuple(want) and len(report["failures"]) < 40:
            report["failures"].append(f"{tag} -> {got}")
            if verbose:
                print(f"  {tag} -> {got}")

    as_is = {k: Tally() for k in ("soc", "odo", "temp")}
    for name, want in AS_IS.items():
        score(as_is, load_gray(name), want, name)
    report["groups"]["as_is"] = {k: t.rates() for k, t in as_is.items()}
    for name, glass, soc, odo, temp in PHOTOS:
        src = load_gray(name)
        for far in (False, True):
            group = {k: Tally() for k in ("soc", "odo", "temp")}
            for shot in shots(count, far, spread):
                tag = f"{name} {'far' if far else 'near'} " + " ".join(
                    f"{k}={v:.2f}" if isinstance(v, float) else f"{k}={v}" for k, v in shot.items())
                score(group, frame_for(src, glass, shot), (soc, odo, temp), tag)
            report["groups"][f"{name}_{'far' if far else 'near'}"] = {k: t.rates() for k, t in group.items()}
    color = {k: Tally() for k in ("soc", "odo", "temp")}
    for name, want in color_fixtures():
        image = Image.open(os.path.join(COLOR_FIXTURES, name)).convert("RGB")
        if input_kind != "rgb":
            image = image.convert("L")
        result = read_fields(runner.boxes(image))
        got = (result["soc"], result["odoKm"], result["tempC"])
        for key, g, w in zip(("soc", "odo", "temp"), got, want):
            if w is None:
                continue  # not on this screen: neither right nor wrong
            color[key].add(g, w)
            total[key].add(g, w)
        if any(w is not None and g != w for g, w in zip(got, want)) and len(report["failures"]) < 40:
            report["failures"].append(f"color {name} -> {got}")
    if color_fixtures():
        report["groups"]["color"] = {k: t.rates() for k, t in color.items()}
    report["total"] = {k: t.rates() for k, t in total.items()}
    report["passed"] = all(r["wrong"] <= GATE_WRONG and r["right"] >= GATE_RIGHT
                           for r in report["total"].values())
    return report


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("model")
    ap.add_argument("--n", type=int, default=int(os.environ.get("SCAN_BENCH_N", "200")))
    ap.add_argument("--spread", type=float, default=float(os.environ.get("SCAN_BENCH_SPREAD", "1")))
    ap.add_argument("--json")
    ap.add_argument("-v", "--verbose", action="store_true")
    ap.add_argument("--input", choices=("gray", "rgb"), default="gray")
    args = ap.parse_args()
    report = run(args.model, args.n, args.spread, args.verbose, args.input)
    for group, rates in report["groups"].items():
        print(group, "  ".join(f"{k}: {r['right']:.1%} right {r['missing']:.1%} none {r['wrong']:.1%} wrong"
                               for k, r in rates.items()))
    print("TOTAL", json.dumps(report["total"]), "PASSED" if report["passed"] else "FAILED")
    if args.json:
        with open(args.json, "w", encoding="utf-8") as fh:
            json.dump(report, fh, ensure_ascii=False, indent=1)
    sys.exit(0 if report["passed"] else 1)


if __name__ == "__main__":
    main()
