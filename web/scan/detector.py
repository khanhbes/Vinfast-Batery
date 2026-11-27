"""Dashboard detector (YOLO26-s, the owner's model): boxes → readings.

The model finds the LCD glass, the three number fields (battery %, the km
row, battery temperature), each 7-segment digit cell and the ODO/TRIP word.
`read_fields` turns its boxes into numbers with the same rules as the phone
(`app/lib/data/services/yolo_dashboard_reader.dart`, shared vectors in
`web/tests/fixtures/dashboard_detector_vectors.json`). As for every scan
path (QA 156/159): no number rather than a wrong one, so a field with a
weak, missing or out-of-range digit is left empty.
"""
from __future__ import annotations

import io
import threading
from dataclasses import dataclass

CLASSES = (
    "battery_icon", "d0", "d1", "d2", "d3", "d4", "d5", "d6", "d7", "d8", "d9",
    "f_km", "f_pct", "f_temp", "ind_park", "ind_ready", "lbl_odo", "lbl_trip", "screen",
)

# Seed thresholds; the bench (web/scripts/dashboard_model_bench.py) checks them.
SCREEN_CONF = 0.5      # no glass, no reading: it is not a dashboard
FIELD_CONF = 0.4       # a number field box
DIGIT_FLOOR = 0.25     # a digit candidate at all
DIGIT_CONF = 0.5       # every digit of a number must reach this
LABEL_CONF = 0.5       # ODO / TRIP word
FIELD_MARGIN = 0.15    # of the field height, around the field box
MISSING_GAP = 0.6      # empty span in a field (× digit width) → a digit is lost
RIVAL_RATIO = 0.5      # another digit on the same cell at ≥ this share → unsure
ODO_MAX_JUMP_KM = 3000  # QA 149: never more than this above the last ODO
MAX_ODO_KM = 999_999


@dataclass(frozen=True)
class Box:
    label: str
    conf: float
    x0: float
    y0: float
    x1: float
    y1: float

    @property
    def cx(self) -> float:
        return (self.x0 + self.x1) / 2

    @property
    def cy(self) -> float:
        return (self.y0 + self.y1) / 2

    @property
    def w(self) -> float:
        return self.x1 - self.x0

    @property
    def h(self) -> float:
        return self.y1 - self.y0

    def as_dict(self) -> dict:
        return {"label": self.label, "conf": round(self.conf, 3),
                "box": [round(self.x0, 1), round(self.y0, 1), round(self.x1, 1), round(self.y1, 1)]}


def _iou(a: Box, b: Box) -> float:
    ix = max(0.0, min(a.x1, b.x1) - max(a.x0, b.x0))
    iy = max(0.0, min(a.y1, b.y1) - max(a.y0, b.y0))
    inter = ix * iy
    union = a.w * a.h + b.w * b.h - inter
    return inter / union if union > 0 else 0.0


def _best(boxes: list[Box], label: str, floor: float) -> Box | None:
    found = [b for b in boxes if b.label == label and b.conf >= floor]
    return max(found, key=lambda b: b.conf) if found else None


def _inside(digit: Box, field: Box) -> bool:
    m = field.h * FIELD_MARGIN
    return field.x0 - m <= digit.cx <= field.x1 + m and field.y0 - m <= digit.cy <= field.y1 + m


def _digits_of(field: Box, digits: list[Box]) -> tuple[str | None, float]:
    """The digits inside one field box, left to right; None when unsure."""
    mine = sorted((d for d in digits if _inside(d, field)), key=lambda d: -d.conf)
    kept: list[Box] = []
    for d in mine:  # two classes on one cell: the stronger one...
        rival = next((k for k in kept if _iou(d, k) > 0.5), None)
        if rival is None:
            kept.append(d)
        elif d.label != rival.label and d.conf >= RIVAL_RATIO * rival.conf:
            # ...unless the other is close: a "1" read as 8 (0.60) and 1
            # (0.36) on the bench made 4818 into 4888. QA 156: two numbers
            # competing means no number.
            return None, d.conf
    if not kept:
        return None, 0.0
    kept.sort(key=lambda d: d.cx)
    weakest = min(d.conf for d in kept)
    if weakest < DIGIT_CONF:
        return None, weakest
    width = sorted(d.w for d in kept)[len(kept) // 2]
    gaps = [kept[0].x0 - field.x0, field.x1 - kept[-1].x1]
    gaps += [b.x0 - a.x1 for a, b in zip(kept, kept[1:])]
    if width > 0 and max(gaps) > MISSING_GAP * width:
        return None, weakest  # QA 159: a lost leading digit reads 68 as 8
    return "".join(d.label[1] for d in kept), weakest


def read_fields(boxes: list[Box], last_odo_km: float | None = None) -> dict:
    """Detector boxes → {soc, odoKm, tripKm, tempC, mode, confidence}."""
    empty = {"soc": None, "odoKm": None, "tripKm": None, "tempC": None, "mode": None, "confidence": 0.0}
    if _best(boxes, "screen", SCREEN_CONF) is None:
        return empty
    digits = [b for b in boxes if len(b.label) == 2 and b.label[0] == "d" and b.label[1].isdigit()
              and b.conf >= DIGIT_FLOOR]
    out = dict(empty)
    used: list[float] = []

    pct = _best(boxes, "f_pct", FIELD_CONF)
    if pct is not None:
        text, conf = _digits_of(pct, digits)
        if text and 1 <= len(text) <= 3 and (text == "0" or not text.startswith("0")) and int(text) <= 100:
            out["soc"] = int(text)
            used.append(min(conf, pct.conf))

    odo_word = _best(boxes, "lbl_odo", LABEL_CONF)
    trip_word = _best(boxes, "lbl_trip", LABEL_CONF)
    mode = "trip" if trip_word is not None and (odo_word is None or trip_word.conf > odo_word.conf) else (
        "odo" if odo_word is not None else None)
    out["mode"] = mode
    km = _best(boxes, "f_km", FIELD_CONF)
    if km is not None:
        text, conf = _digits_of(km, digits)
        if text and 1 <= len(text) <= 6:
            value = int(text)
            if mode == "trip":
                out["tripKm"] = value
                used.append(min(conf, km.conf))
            elif value <= MAX_ODO_KM and (
                    last_odo_km is None or last_odo_km - 1 <= value <= last_odo_km + ODO_MAX_JUMP_KM):
                out["odoKm"] = value
                used.append(min(conf, km.conf))

    temp = _best(boxes, "f_temp", FIELD_CONF)
    if temp is not None:
        text, conf = _digits_of(temp, digits)
        if text and len(text) == 2:
            out["tempC"] = int(text)
            used.append(min(conf, temp.conf))

    out["confidence"] = round(min(used), 3) if used else 0.0
    return out


def letterbox(image, size: int):
    """RGB PIL image → (NCHW float32 array, scale, pad_x, pad_y)."""
    import numpy as np
    from PIL import Image

    w, h = image.size
    scale = min(size / w, size / h)
    nw, nh = round(w * scale), round(h * scale)
    canvas = Image.new("RGB", (size, size), (114, 114, 114))
    px, py = (size - nw) // 2, (size - nh) // 2
    canvas.paste(image.resize((nw, nh), Image.BILINEAR), (px, py))
    data = np.asarray(canvas, dtype=np.float32) / 255.0
    return data.transpose(2, 0, 1)[None], scale, px, py


NMS_IOU = 0.6
MAX_BOXES = 300


def _nms(xyxy, scores, iou: float):
    """Indices kept by greedy NMS (numpy arrays, one class)."""
    import numpy as np

    order = scores.argsort()[::-1]
    keep = []
    while order.size:
        i = order[0]
        keep.append(int(i))
        if order.size == 1:
            break
        rest = order[1:]
        x0 = np.maximum(xyxy[i, 0], xyxy[rest, 0])
        y0 = np.maximum(xyxy[i, 1], xyxy[rest, 1])
        x1 = np.minimum(xyxy[i, 2], xyxy[rest, 2])
        y1 = np.minimum(xyxy[i, 3], xyxy[rest, 3])
        inter = np.clip(x1 - x0, 0, None) * np.clip(y1 - y0, 0, None)
        area = (xyxy[:, 2] - xyxy[:, 0]) * (xyxy[:, 3] - xyxy[:, 1])
        overlap = inter / (area[i] + area[rest] - inter + 1e-9)
        order = rest[overlap <= iou]
    return keep


def raw_rows(output, floor: float = DIGIT_FLOOR):
    """Model output → rows (x0, y0, x1, y1, conf, cls) in input pixels.

    Two layouts: end-to-end (1, N, 6), and the raw head (1, 4 + classes, N:
    cx cy w h, then one score per class) that needs NMS (per class, as
    Ultralytics does)."""
    import numpy as np

    out = np.asarray(output, dtype=np.float32)
    if out.ndim == 3:
        out = out[0]
    if out.shape[-1] == 6 and out.shape[0] != 6:
        return [tuple(r) for r in out.tolist() if r[4] >= floor]
    pred = out.T  # (N, 4 + classes)
    scores = pred[:, 4:]
    cls = scores.argmax(1)
    conf = scores[np.arange(len(cls)), cls]
    mask = conf >= floor
    pred, cls, conf = pred[mask], cls[mask], conf[mask]
    xyxy = np.stack([pred[:, 0] - pred[:, 2] / 2, pred[:, 1] - pred[:, 3] / 2,
                     pred[:, 0] + pred[:, 2] / 2, pred[:, 1] + pred[:, 3] / 2], 1)
    rows = []
    for c in np.unique(cls):
        idx = np.where(cls == c)[0]
        for k in _nms(xyxy[idx], conf[idx], NMS_IOU):
            j = idx[k]
            rows.append((*xyxy[j].tolist(), float(conf[j]), int(c)))
    rows.sort(key=lambda r: -r[4])
    return rows[:MAX_BOXES]


def decode(output, scale: float, pad_x: int, pad_y: int, names=CLASSES, floor: float = DIGIT_FLOOR) -> list[Box]:
    """Model output → boxes in image pixels (undoing the letterbox)."""
    boxes = []
    for x0, y0, x1, y1, conf, cls in raw_rows(output, floor):
        c = int(cls)
        if not 0 <= c < len(names):
            continue
        boxes.append(Box(names[c], float(conf),
                         (x0 - pad_x) / scale, (y0 - pad_y) / scale,
                         (x1 - pad_x) / scale, (y1 - pad_y) / scale))
    return boxes


RECUT_BELOW = 0.6     # glass under this share of the frame area → read again
RECUT_MARGIN = 0.06   # of the glass size, around it


def recut_box(boxes: list[Box], size: tuple[int, int]):
    """The glass cut for the second pass, or None (QA 159, as the 7-segment
    reader: a small glass is read again from a cut of the frame)."""
    screen = _best(boxes, "screen", SCREEN_CONF)
    if screen is None:
        return None
    w, h = size
    if screen.w * screen.h >= RECUT_BELOW * w * h:
        return None
    mx, my = screen.w * RECUT_MARGIN, screen.h * RECUT_MARGIN
    x0, y0 = max(0, int(screen.x0 - mx)), max(0, int(screen.y0 - my))
    x1, y1 = min(w, int(screen.x1 + mx + 1)), min(h, int(screen.y1 + my + 1))
    if x1 - x0 < 16 or y1 - y0 < 16:
        return None
    return x0, y0, x1, y1


def detect_two_pass(image, run_boxes) -> list[Box]:
    """`run_boxes(PIL image) -> boxes`; a second pass on the glass when it is small."""
    first = run_boxes(image)
    cut = recut_box(first, image.size)
    if cut is None:
        return first
    x0, y0 = cut[0], cut[1]
    second = run_boxes(image.crop(cut))
    if _best(second, "screen", SCREEN_CONF) is None:
        return first
    return [Box(b.label, b.conf, b.x0 + x0, b.y0 + y0, b.x1 + x0, b.y1 + y0) for b in second]


class OnnxDashboardDetector:
    """One ONNX model in memory; thread-safe `detect`."""

    def __init__(self, model_bytes: bytes, *, names=CLASSES, imgsz: int = 640, version: str = ""):
        import onnxruntime as ort

        options = ort.SessionOptions()
        # The API has 0.25 vCPU / 0.5 GiB: one thread, and no memory arena
        # (measured: +58 MB instead of +210 MB, same speed).
        options.intra_op_num_threads = 1
        options.inter_op_num_threads = 1
        options.enable_cpu_mem_arena = False
        options.enable_mem_pattern = False
        self._session = ort.InferenceSession(model_bytes, options, providers=["CPUExecutionProvider"])
        self._input = self._session.get_inputs()[0].name
        self._lock = threading.Lock()
        self.names = tuple(names)
        self.imgsz = imgsz
        self.version = version

    def detect(self, image_bytes: bytes) -> tuple[list[Box], tuple[int, int]]:
        from PIL import Image

        image = Image.open(io.BytesIO(image_bytes)).convert("RGB")
        return detect_two_pass(image, self._boxes), image.size

    def _boxes(self, image) -> list[Box]:
        tensor, scale, px, py = letterbox(image, self.imgsz)
        with self._lock:
            output = self._session.run(None, {self._input: tensor})[0]
        return decode(output, scale, px, py, self.names)

    def read(self, image_bytes: bytes, last_odo_km: float | None = None) -> dict:
        boxes, size = self.detect(image_bytes)
        result = read_fields(boxes, last_odo_km)
        return {**result, "boxes": [b.as_dict() for b in boxes], "imageSize": list(size),
                "model": self.version}
