"""QA 170 R-04: activating a plan with a code crossed to Firestore nam5 about
two dozen times one after the other (15.6 s p50 for checkout). These tests run
the Firestore path against an in-memory store that counts round trips."""
from __future__ import annotations

import threading
from datetime import datetime, timedelta, timezone

from billing.entitlements import EntitlementService
from billing.payments import PaymentService
from billing.promos import PromoService


class AlreadyExists(Exception):
    pass


class _Snap:
    def __init__(self, data):
        self._data = data
        self.exists = data is not None

    def to_dict(self):
        return dict(self._data) if self._data is not None else None


class _Doc:
    def __init__(self, store, path):
        self.store, self.path = store, path

    def collection(self, name):
        return _Col(self.store, f"{self.path}/{name}")

    def get(self):
        self.store.trip("get")
        return _Snap(self.store.docs.get(self.path))

    def set(self, data, merge=False):
        self.store.trip("set")
        self.store.write(self.path, data, merge)

    def create(self, data):
        self.store.trip("create")
        with self.store.lock:
            if self.path in self.store.docs:
                raise AlreadyExists(self.path)
            self.store.docs[self.path] = dict(data)

    def update(self, data):
        self.store.trip("update")
        with self.store.lock:
            if self.path not in self.store.docs:
                raise KeyError(self.path)
            # Increment sentinels are not modelled; the code ignores failures.
            self.store.docs[self.path].update(
                {k: v for k, v in data.items() if isinstance(v, (int, float, str, datetime))})

    def delete(self):
        self.store.trip("delete")
        with self.store.lock:
            self.store.docs.pop(self.path, None)


class _Query:
    def __init__(self, store, prefix, field=None, reverse=False, limit=None):
        self.store, self.prefix, self.field, self.reverse, self._limit = store, prefix, field, reverse, limit

    def order_by(self, field, direction="ASCENDING"):
        return _Query(self.store, self.prefix, field, direction == "DESCENDING", self._limit)

    def limit(self, n):
        return _Query(self.store, self.prefix, self.field, self.reverse, n)

    def stream(self):
        self.store.trip("query")
        with self.store.lock:
            rows = [(p, d) for p, d in self.store.docs.items()
                    if p.startswith(self.prefix + "/") and "/" not in p[len(self.prefix) + 1:]]
        if self.field:
            rows.sort(key=lambda r: r[1].get(self.field) or datetime.min.replace(tzinfo=timezone.utc),
                      reverse=self.reverse)
        return [_Snap(d) for _p, d in rows[: self._limit or len(rows)]]


class _Col(_Query):
    def __init__(self, store, path):
        super().__init__(store, path)

    def document(self, doc_id):
        return _Doc(self.store, f"{self.prefix}/{doc_id}")


class _Batch:
    def __init__(self, store):
        self.store, self.ops = store, []

    def set(self, ref, data, merge=False):
        self.ops.append((ref.path, dict(data), merge))

    def commit(self):
        self.store.trip("commit")
        for path, data, merge in self.ops:
            self.store.write(path, data, merge)


class FakeFirestore:
    def __init__(self):
        self.docs: dict[str, dict] = {}
        self.trips: list[str] = []
        self.lock = threading.Lock()

    def trip(self, kind):
        with self.lock:
            self.trips.append(kind)

    def write(self, path, data, merge):
        with self.lock:
            if merge and path in self.docs:
                self.docs[path] = {**self.docs[path], **data}
            else:
                self.docs[path] = dict(data)

    def collection(self, name):
        return _Col(self, name)

    def batch(self):
        return _Batch(self)


class Clock:
    def __init__(self):
        self.now = datetime(2026, 11, 26, 3, 0, tzinfo=timezone.utc)

    def __call__(self):
        return self.now


def _services(db, clock):
    entitlements = EntitlementService(db=db, clock=clock, enforced=True)
    promos = PromoService(db=db, clock=clock)
    payments = PaymentService(entitlements=entitlements, promos=promos, db=db, clock=clock,
                              enabled=False, public_base_url="https://api.test")
    return entitlements, promos, payments


def test_a_free_code_activates_the_plan_on_the_firestore_path():
    db, clock = FakeFirestore(), Clock()
    entitlements, promos, payments = _services(db, clock)
    promos.create({"code": "FREE100", "percentOff": 100, "validTo": "2027-01-01T00:00:00Z"})
    promos.redeem("u1", "FREE100")
    db.trips.clear()

    order = payments.checkout("u1", "pro", "month")
    trips = list(db.trips)

    assert order["status"] == "paid" and order["method"] == "free"
    stored = db.docs[f"paymentOrders/{order['orderId']}"]
    mirror = db.docs[f"users/u1/paymentOrders/{order['orderId']}"]
    assert stored["status"] == mirror["status"] == "paid"
    assert entitlements.state("u1", fresh=True)["tier"] == "pro"
    assert db.docs["users/u1"]["planTier"] == "pro"
    assert "users/u1/billing/pendingPromo" not in db.docs
    # Each order write is one commit for the order and its copy.
    assert trips.count("commit") == 2
    # Round trips to nam5, one after the other: 21 before QA 170 (two
    # sequential sets per order write, the plan read twice, a summary nobody
    # read, the order read back). Keep it from creeping back.
    assert len(trips) <= 15, trips


def test_the_plan_summary_reads_the_trial_marker_alongside():
    db, clock = FakeFirestore(), Clock()
    entitlements, _promos, _payments = _services(db, clock)
    entitlements.grant("u1", "pro", days=30)
    db.trips.clear()
    summary = entitlements.summary("u1")
    assert summary["tier"] == "pro" and summary["trialAvailable"] is True
    assert sorted(db.trips) == ["get", "get"]
    clock.now += timedelta(days=31)
    assert entitlements.summary("u1")["tier"] == "free"
