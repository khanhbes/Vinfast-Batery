"""QA 170 R-04: onboarding commit took 6.4 s (validated 1.7 s, createVehicle
3.4 s, audit 0.85 s) with every Firestore read one after the other. Reads
that do not depend on each other go in one round trip (``read_many``)."""
from __future__ import annotations

from types import SimpleNamespace

from vehicle_catalog import create_user_vehicle, read_many


class _Snap:
    def __init__(self, path, data):
        self.reference = SimpleNamespace(path=path)
        self.id = path.rsplit("/", 1)[-1]
        self.exists = data is not None
        self._data = data

    def to_dict(self):
        return dict(self._data) if self._data is not None else None


class _Ref:
    def __init__(self, db, path):
        self.db, self.path = db, path

    def get(self, transaction=None):
        self.db.trips += 1
        return _Snap(self.path, self.db.docs.get(self.path))

    def set(self, data, merge=False):
        self.db.docs[self.path] = {**(self.db.docs.get(self.path) or {}), **data} if merge else dict(data)


class _Collection:
    def __init__(self, db, name):
        self.db, self.name = db, name

    def document(self, doc_id):
        return _Ref(self.db, f"{self.name}/{doc_id}")


class _Db:
    """Counts round trips; ``get_all`` is one."""

    def __init__(self, batch=True):
        self.trips = 0
        self.docs: dict[str, dict] = {}
        if not batch:
            self.get_all = None

    def collection(self, name):
        return _Collection(self, name)

    def get_all(self, refs):
        self.trips += 1
        return [_Snap(ref.path, self.docs.get(ref.path)) for ref in refs]


def _seed(db):
    db.docs["VehicleCatalog/feliz-s"] = {
        "catalogId": "feliz-s", "status": "published", "selectable": True,
        "brandName": "VinFast", "model": "Feliz S", "revision": 1,
        "appDefaults": {}, "battery": {}, "media": {},
        "localized": {"vi": {"displayName": "Feliz S"}},
    }
    db.docs["users/u1"] = {"vehicles": ["v-old-1", "v-old-2"]}
    db.docs["Vehicles/v-old-1"] = {"catalogId": "evo", "ownerUid": "u1"}
    db.docs["Vehicles/v-old-2"] = {"catalogId": "klara", "ownerUid": "u1"}


def test_read_many_keeps_order_and_falls_back():
    db = _Db()
    db.docs["a/1"] = {"x": 1}
    refs = [db.collection("a").document("2"), db.collection("a").document("1")]
    snaps = read_many(db, refs)
    assert [s.exists for s in snaps] == [False, True] and db.trips == 1
    plain = _Db(batch=False)
    plain.docs["a/1"] = {"x": 1}
    snaps = read_many(plain, [plain.collection("a").document("1")])
    assert snaps[0].exists and plain.trips == 1


def test_create_vehicle_reads_in_two_round_trips():
    db = _Db()
    _seed(db)
    result, status = create_user_vehicle(db, "u1", {"catalogId": "feliz-s"},
                                         max_vehicles=10, vehicle_id="v-new")
    assert status == 201 and result["success"] is True
    # Catalog + user together, then both old vehicles together (was 4).
    assert db.trips == 2
    assert db.docs["users/u1"]["vehicles"] == ["v-old-1", "v-old-2", "v-new"]


def test_create_vehicle_still_counts_the_limit():
    db = _Db()
    _seed(db)
    result, status = create_user_vehicle(db, "u1", {"catalogId": "feliz-s"},
                                         max_vehicles=2, vehicle_id="v-new")
    assert status == 409 and result["code"] == "vehicleLimitReached"
