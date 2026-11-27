"""Dashboard detector rules (owner's YOLO26-s model): boxes → readings.

The vectors are shared with the app (YoloDashboardReader.readFields), so
both sides read the same boxes the same way."""
import json
import os

import pytest

from scan.detector import Box, decode, read_fields, raw_rows

VECTORS = json.load(open(os.path.join(os.path.dirname(__file__), "fixtures",
                                      "dashboard_detector_vectors.json"), encoding="utf-8"))["vectors"]


@pytest.mark.parametrize("vector", VECTORS, ids=[v["name"] for v in VECTORS])
def test_shared_vectors(vector):
    boxes = [Box(label, conf, x0, y0, x1, y1) for label, conf, x0, y0, x1, y1 in vector["boxes"]]
    result = read_fields(boxes, vector["lastOdoKm"])
    got = {k: result[k] for k in ("soc", "odoKm", "tripKm", "tempC", "mode")}
    assert got == vector["expect"]


def test_raw_head_is_decoded_with_nms():
    import numpy as np

    # Two overlapping "d4" candidates and one "screen" (class 18), raw head.
    nc = 19
    out = np.zeros((1, 4 + nc, 3), dtype=np.float32)
    out[0, :4, 0] = [100, 100, 20, 30]; out[0, 4 + 5, 0] = 0.9
    out[0, :4, 1] = [101, 101, 20, 30]; out[0, 4 + 5, 1] = 0.7
    out[0, :4, 2] = [320, 320, 600, 400]; out[0, 4 + 18, 2] = 0.95
    rows = raw_rows(out)
    assert len(rows) == 2
    boxes = decode(out, scale=0.5, pad_x=0, pad_y=20)
    d4 = next(b for b in boxes if b.label == "d4")
    assert (round(d4.x0), round(d4.y0), round(d4.x1), round(d4.y1)) == (180, 130, 220, 190)


def test_end_to_end_layout_is_read_as_is():
    import numpy as np

    out = np.array([[[10, 20, 30, 40, 0.8, 5], [0, 0, 1, 1, 0.1, 1]]], dtype=np.float32)
    assert [r[5] for r in raw_rows(out)] == [5]
