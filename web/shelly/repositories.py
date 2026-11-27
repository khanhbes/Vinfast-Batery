from __future__ import annotations

import threading
import hashlib
import random
import re
import os
import math
from concurrent.futures import ThreadPoolExecutor
from copy import deepcopy
import time
from urllib.parse import urlparse
from datetime import datetime, timezone, timedelta

from .models import (
    ChargePreview,
    ChargingSession,
    DeviceBinding,
    EtaCandidate,
    PersonalChargingProfile,
    SmartChargeSafetyEvent,
    NONTERMINAL_SESSION_STATES,
)
from . import charge_anomaly, history_quality
from .profile_vault import ProfileVaultError, ShellyProfileVault




class SmartChargeRepository:
    """Firestore-backed repository with deterministic in-memory fallback."""

    def __init__(self, firestore_db=None, *, worker_scope: str | None = None):
        self.db = firestore_db
        scope = worker_scope if worker_scope is not None else os.environ.get("SMART_CHARGE_WORKER_SCOPE", "")
        self.worker_scope = scope if re.fullmatch(r"[a-zA-Z0-9_-]{1,64}", scope) else None
        if self.db is None and self.worker_scope is None:
            self.worker_scope = "local-test"
        self._lock = threading.RLock()
        self._bindings: dict[str, dict[str, DeviceBinding]] = {}
        self._previews: dict[str, dict[str, ChargePreview]] = {}
        self._sessions: dict[str, dict[str, ChargingSession]] = {}
        self._idempotency: dict[tuple[str, str], str] = {}
        self._consent: dict[str, tuple[str, datetime, bool]] = {}
        self._audits: list[dict] = []
        self._personal_profiles: dict[tuple[str, str], PersonalChargingProfile] = {}
        self._charge_references: dict[tuple[str, str], dict | None] = {}
        self._charge_monitors: dict[tuple[str, str], dict] = {}
        self._telemetry: dict[tuple[str, str], list[dict]] = {}
        self._vehicle_owners: dict[str, str] = {}
        self._test_vehicle_capacities: dict[str, float] = {}
        # QA 166 (2): a catalog's ``charging`` group by catalog id (tests),
        # and the Firestore reads of it, kept for CATALOG_CHARGING_TTL_S.
        self._test_catalog_charging: dict[str, dict] = {}
        self._catalog_charging_cache: dict[str, tuple[float, dict | None]] = {}
        self._archived_vehicles: set[tuple[str, str]] = set()
        # Include vehicle identity in the in-memory idempotency marker.  A
        # privacy erase for one vehicle must never reset/erase markers for a
        # different vehicle owned by the same account.
        self._processed_training_sessions: set[tuple[str, str, str]] = set()
        self._training_samples: dict[tuple[str, str], dict[str, dict]] = {}
        # Process-local guard for a physical Shelly shared by multiple
        # accounts. Firestore leases below cover multi-process deployments.
        self._device_leases: dict[str, tuple[str, str]] = {}
        self._device_lease_kinds: dict[str, str] = {}
        self._device_owners: dict[str, str] = {}
        self._device_members: dict[str, list[str]] = {}
        self._last_history_skipped = 0
        # QA 170 R-04: accounts whose ChargeLogs came back empty. Their next
        # history read runs the legacy session query beside it instead of
        # after it (one Firestore round trip, about 1 s, instead of two);
        # accounts with ChargeLogs still run one query.
        self._no_charge_logs: set[str] = set()
        self._profile_vault = ShellyProfileVault()
        self._synced_profiles: dict[tuple[str, str], dict] = {}
        self._profile_vault_records: dict[tuple[str, str], dict] = {}
        # Short-lived decrypted-profile cache for status reads only (Task108:
        # every Cloud call re-read the vault and wrote an audit). Writers clear it.
        self._profile_read_cache: dict[tuple[str, str], tuple[float, dict]] = {}
        self._worker_heartbeat: dict = {}
        self._worker_lease: dict = {}
        self._worker_lease_epochs: dict[str, int] = {}
        self._session_write_snapshots: dict[tuple[str, str], dict] = {}
        # Task 127 learning data (owner + vehicle scoped).
        self._trip_samples: dict[tuple[str, str], dict[str, dict]] = {}
        self._battery_readings: dict[tuple[str, str], dict[str, dict]] = {}

    @staticmethod
    def _valid_worker_lease(data: dict, now: datetime) -> bool:
        expires = data.get("expiresAt")
        return bool(type(data.get("schemaVersion")) is int and data["schemaVersion"] == 1
                    and type(data.get("epoch")) is int and data["epoch"] > 0
                    and isinstance(data.get("workerId"), str) and data["workerId"]
                    and isinstance(expires, datetime) and expires.tzinfo is not None
                    and 0 < (expires - now).total_seconds() <= 180)

    _WORKER_PARTITION = "workerState"

    def _worker_table(self):
        """East Asia table for worker lease + health when SHELLY_CONTROL_STATE
        is "table" (Task 123: the API read nam5 Firestore twice per check)."""
        override = getattr(self, "_worker_table_override", None)
        if override is not None:
            return override
        from .azure_dispatch import configured_store, control_state_in_table
        if not control_state_in_table():
            return None
        store = configured_store()
        if store is None:
            # Misconfigured switch: fail closed rather than fall back silently.
            raise RuntimeError("controlStateStoreUnavailable")
        return store

    def _change_worker_lease(self, action):
        if self.worker_scope is None:
            raise RuntimeError("workerScopeNotConfigured")
        table = self._worker_table()
        if table is not None:
            def change(data, _now):
                update = action(dict(data.get("lease") or {}))
                if update is None:
                    return data, None
                return {**data, "lease": update}, update

            return table.change_entity(self._WORKER_PARTITION, self.worker_scope, change)
        if self.db:
            from google.cloud import firestore
            ref = self.db.collection("smartChargeWorkerLeases").document(self.worker_scope)

            @firestore.transactional
            def change(txn):
                snapshot = ref.get(transaction=txn)
                update = action(snapshot.to_dict() or {})
                if update is not None:
                    txn.set(ref, update)
                return update

            return self._run_metadata_transaction(change)
        with self._lock:
            update = action(dict(self._worker_lease))
            if update is not None:
                self._worker_lease = update
            return update

    def claim_worker_lease(self, worker_id: str, *, now: datetime | None = None) -> int | None:
        now = now or datetime.now(timezone.utc)
        if not isinstance(worker_id, str) or not worker_id or len(worker_id) > 128 or now.tzinfo is None:
            raise ValueError("invalidWorkerLease")

        def claim(previous):
            if previous and previous.get("scope") != self.worker_scope:
                raise RuntimeError("workerLeaseMalformed")
            expires = previous.get("expiresAt")
            if previous and (not isinstance(expires, datetime) or expires.tzinfo is None
                             or type(previous.get("epoch")) is not int or previous["epoch"] < 1
                             or type(previous.get("schemaVersion")) is not int or previous["schemaVersion"] != 1):
                raise RuntimeError("workerLeaseMalformed")
            live = previous and expires > now
            if live and not self._valid_worker_lease(previous, now):
                raise RuntimeError("workerLeaseMalformed")
            if live and previous.get("workerId") != worker_id:
                return None
            epoch = previous["epoch"] if live else int(previous.get("epoch", 0)) + 1
            return {"schemaVersion": 1, "scope": self.worker_scope, "workerId": worker_id,
                    "epoch": epoch, "expiresAt": now + timedelta(seconds=180)}

        lease = self._change_worker_lease(claim)
        if lease is None:
            return None
        self._worker_lease_epochs[worker_id] = lease["epoch"]
        return lease["epoch"]

    def renew_worker_lease(self, worker_id: str, *, now: datetime | None = None) -> datetime:
        now = now or datetime.now(timezone.utc)
        epoch = self._worker_lease_epochs.get(worker_id)

        def renew(previous):
            if (previous.get("scope") != self.worker_scope or previous.get("workerId") != worker_id
                    or previous.get("epoch") != epoch or not self._valid_worker_lease(previous, now)):
                raise RuntimeError("workerLeaseLost")
            return {**previous, "expiresAt": now + timedelta(seconds=180)}

        return self._change_worker_lease(renew)["expiresAt"]

    def worker_lease_deadline(self, worker_id: str, *, now: datetime | None = None) -> datetime:
        """Fresh read-only fencing check; avoid a write for every Cloud read."""
        now = now or datetime.now(timezone.utc)
        if self.worker_scope is None:
            raise RuntimeError("workerScopeNotConfigured")
        table = self._worker_table()
        if table is not None:
            lease = dict(table.read_entity(self._WORKER_PARTITION, self.worker_scope).get("lease") or {})
        elif self.db:
            lease = self.db.collection("smartChargeWorkerLeases").document(self.worker_scope).get().to_dict() or {}
        else:
            with self._lock:
                lease = dict(self._worker_lease)
        if (lease.get("scope") != self.worker_scope or lease.get("workerId") != worker_id
                or lease.get("epoch") != self._worker_lease_epochs.get(worker_id)
                or not self._valid_worker_lease(lease, now)):
            raise RuntimeError("workerLeaseLost")
        return lease["expiresAt"]

    def release_worker_lease(self, worker_id: str, *, now: datetime | None = None) -> bool:
        now = now or datetime.now(timezone.utc)
        epoch = self._worker_lease_epochs.get(worker_id)

        def release(previous):
            if (previous.get("workerId") != worker_id or previous.get("epoch") != epoch
                    or previous.get("scope") != self.worker_scope):
                return None
            # Keep the epoch tombstone; deleting it would allow ABA/reuse.
            return {**previous, "expiresAt": now}

        return self._change_worker_lease(release) is not None

    def publish_worker_heartbeat(self, worker_id: str, *, healthy: bool,
                                 now: datetime | None = None) -> None:
        """Server-only evidence of a completed reconciliation scan.

        API processes must read Firestore, not their own process-local cache.
        This is health evidence, not a replacement for the physical-device lock.
        """
        now = now or datetime.now(timezone.utc)
        if self.worker_scope is None:
            raise RuntimeError("workerScopeNotConfigured")
        epoch = self._worker_lease_epochs.get(worker_id)
        payload = {"schemaVersion": 1, "workerId": worker_id, "leaseEpoch": epoch,
                   "healthy": healthy, "updatedAt": now, "scope": self.worker_scope}
        table = self._worker_table()
        if table is not None:
            def publish_table(data, _now):
                lease = data.get("lease") or {}
                if (lease.get("workerId") != worker_id or lease.get("epoch") != epoch
                        or lease.get("scope") != self.worker_scope or not self._valid_worker_lease(lease, now)):
                    raise RuntimeError("workerLeaseLost")
                return {**data, "health": payload}, None

            table.change_entity(self._WORKER_PARTITION, self.worker_scope, publish_table)
            with self._lock:
                self._worker_heartbeat = payload
            return
        if self.db:
            from google.cloud import firestore
            lease_ref = self.db.collection("smartChargeWorkerLeases").document(self.worker_scope)
            health_ref = self.db.collection("smartChargeWorkerHealth").document(self.worker_scope)

            @firestore.transactional
            def publish(txn):
                lease = lease_ref.get(transaction=txn).to_dict() or {}
                if (lease.get("workerId") != worker_id or lease.get("epoch") != epoch
                        or lease.get("scope") != self.worker_scope or not self._valid_worker_lease(lease, now)):
                    raise RuntimeError("workerLeaseLost")
                txn.set(health_ref, payload)

            self._run_metadata_transaction(publish)
        with self._lock:
            if not self.db and (
                    self._worker_lease.get("workerId") != worker_id or self._worker_lease.get("epoch") != epoch
                    or not self._valid_worker_lease(self._worker_lease, now)):
                raise RuntimeError("workerLeaseLost")
            self._worker_heartbeat = payload

    def worker_health_ready_cached(self, now: datetime, ttl_seconds: float = 15) -> bool:
        """Display-only readiness (capabilities). Control paths call
        ``worker_health_ready`` directly for a fresh read."""
        cached = getattr(self, "_worker_ready_cache", None)
        if cached and time.monotonic() - cached[0] <= ttl_seconds:
            return cached[1]
        value = self.worker_health_ready(now)
        self._worker_ready_cache = (time.monotonic(), value)
        return value

    def worker_health_ready(self, now: datetime, max_age_seconds: int = 90) -> bool:
        """Fail closed on missing, stale, future or malformed health evidence."""
        try:
            if self.worker_scope is None:
                return False
            table = self._worker_table()
            if table is not None:
                entity = table.read_entity(self._WORKER_PARTITION, self.worker_scope)
                data = dict(entity.get("health") or {})
                lease = dict(entity.get("lease") or {})
            elif self.db:
                snapshot = self.db.collection("smartChargeWorkerHealth").document(self.worker_scope).get()
                data = (snapshot.to_dict() or {}) if snapshot.exists else {}
                lease = self.db.collection("smartChargeWorkerLeases").document(self.worker_scope).get().to_dict() or {}
            else:
                with self._lock:
                    data = dict(self._worker_heartbeat)
                    lease = dict(self._worker_lease)
            updated = data.get("updatedAt")
            if (type(data.get("schemaVersion")) is not int or data.get("schemaVersion") != 1
                    or data.get("scope") != self.worker_scope or data.get("healthy") is not True
                    or not isinstance(data.get("workerId"), str) or not data["workerId"]
                    or type(data.get("leaseEpoch")) is not int
                    or not isinstance(updated, datetime) or updated.tzinfo is None):
                return False
            if (lease.get("scope") != self.worker_scope or not self._valid_worker_lease(lease, now)
                    or lease.get("workerId") != data["workerId"] or lease.get("epoch") != data.get("leaseEpoch")):
                return False
            age = (now - updated).total_seconds()
            return 0 <= age <= max_age_seconds
        except Exception:
            return False

    @property
    def profile_vault_configured(self) -> bool:
        return self._profile_vault.configured

    def _run_metadata_transaction(self, action):
        """Bounded jitter for exhausted ABORTED conflicts, never relay commands.

        The SDK retries commits, but independent workers can repeatedly collide
        on the same document. Permission, validation and storage failures must
        propagate without being relabelled as a full member registry.
        """
        from google.api_core.exceptions import Aborted
        for attempt in range(3):
            try:
                return action(self.db.transaction())
            except (Aborted, ValueError) as error:
                cause = error
                while cause is not None and not isinstance(cause, Aborted):
                    cause = cause.__cause__
                if cause is None or attempt == 2:
                    raise
                time.sleep(random.SystemRandom().uniform(.1, .4) * (2 ** attempt))

    @property
    def last_history_skipped(self) -> int:
        """Count malformed legacy documents skipped by the last history read."""
        with self._lock:
            return self._last_history_skipped

    def register_vehicle_owner(
        self, uid: str, vehicle_id: str, *, verified_capacity_wh: float = 3500,
    ) -> None:
        """Deterministic test/dev registration; production reads Vehicles.

        This is deliberately isolated from Firestore production reads. Test
        fixtures registering a vehicle declare a verified test capacity rather
        than exercising the production missing-capacity guard.
        """
        with self._lock:
            self._vehicle_owners[vehicle_id] = uid
            if verified_capacity_wh > 0:
                self._test_vehicle_capacities[vehicle_id] = verified_capacity_wh

    def set_vehicle_archived(self, uid: str, vehicle_id: str, archived: bool = True) -> None:
        with self._lock:
            key = (uid, vehicle_id)
            if archived:
                self._archived_vehicles.add(key)
            else:
                self._archived_vehicles.discard(key)

    CATALOG_CHARGING_TTL_S = 600.0

    def catalog_charging(self, vehicle: dict) -> dict | None:
        """QA 166 (2): the ``charging`` group of the vehicle's catalog entry
        (``catalogId``, else ``vinfastModelId``): the charger the model comes
        with. Read like ``vehicle_for_owner`` reads the capacity, at most once
        per catalog entry every CATALOG_CHARGING_TTL_S."""
        catalog_id = str(vehicle.get("catalogId") or vehicle.get("vinfastModelId") or "").strip()
        if not catalog_id:
            return None
        if not self.db:
            with self._lock:
                found = self._test_catalog_charging.get(catalog_id)
                return dict(found) if found else None
        now = time.monotonic()
        with self._lock:
            cached = self._catalog_charging_cache.get(catalog_id)
        if cached and cached[0] > now:
            return cached[1]
        snapshot = self.db.collection("VehicleCatalog").document(catalog_id).get()
        data = (snapshot.to_dict() or {}) if snapshot.exists else {}
        charging = dict(data["charging"]) if isinstance(data.get("charging"), dict) else None
        with self._lock:
            self._catalog_charging_cache[catalog_id] = (now + self.CATALOG_CHARGING_TTL_S, charging)
        return charging

    def vehicle_for_owner(self, uid: str, vehicle_id: str) -> dict | None:
        if not vehicle_id or vehicle_id == "manual":
            return None
        if self.db:
            snapshot = self.db.collection("Vehicles").document(vehicle_id).get()
            data = (snapshot.to_dict() or {}) if snapshot.exists else {}
            if (data.get("ownerUid") != uid or data.get("isDeleted") is True or
                    data.get("isArchived") is True or data.get("archivedAt") is not None):
                return None
            result = {"vehicleId": vehicle_id, **data}
            capacity = result.get("nominalCapacityWh") or result.get("batteryCapacityWh") or result.get("batteryCapacity")
            model_id = result.get("vinfastModelId")
            catalog_id = result.get("catalogId") or model_id
            try:
                capacity_value = float(capacity or 0)
            except (TypeError, ValueError):
                capacity_value = 0.0
            if capacity_value <= 0 and catalog_id:
                catalog = self.db.collection("VehicleCatalog").document(str(catalog_id)).get()
                catalog_data = catalog.to_dict() or {} if catalog.exists else {}
                defaults = catalog_data.get("appDefaults") or {}
                battery = catalog_data.get("battery") or {}
                capacity = (defaults.get("calculationCapacityWh")
                            or battery.get("calculationCapacityWh"))
                try:
                    capacity_value = float(capacity or 0)
                except (TypeError, ValueError):
                    capacity_value = 0.0
            if capacity_value <= 0 and model_id:
                spec = self.db.collection("VinFastModelSpecs").document(str(model_id)).get()
                spec_data = spec.to_dict() or {} if spec.exists else {}
                capacity = spec_data.get("nominalCapacityWh")
                try:
                    capacity_value = float(capacity or 0)
                except (TypeError, ValueError):
                    capacity_value = 0.0
            if capacity_value > 0:
                result["nominalCapacityWh"] = capacity_value
            return result
        with self._lock:
            return (
                {
                    "vehicleId": vehicle_id,
                    "ownerUid": uid,
                    "nominalCapacityWh": self._test_vehicle_capacities.get(vehicle_id),
                }
                if self._vehicle_owners.get(vehicle_id) == uid and
                (uid, vehicle_id) not in self._archived_vehicles
                else None
            )

    def save_binding(self, uid: str, binding: DeviceBinding) -> None:
        if not self.claim_device_owner(uid, binding.device_id):
            raise PermissionError("DEVICE_MEMBER_LIMIT_REACHED")
        binding.owner_uid = uid
        with self._lock:
            self._bindings.setdefault(uid, {})[binding.device_id] = binding
        if self.db:
            self.db.collection("users").document(uid).collection("shellyDevices").document(binding.device_id).set(binding.to_dict(), merge=True)

    @staticmethod
    def _device_owner_doc_id(device_id: str) -> str:
        canonical = "".join(char for char in str(device_id).strip().lower() if char.isalnum())
        if not canonical:
            raise ValueError("missingDeviceId")
        return hashlib.sha256(canonical.encode("utf-8")).hexdigest()

    def claim_device_owner(self, uid: str, device_id: str) -> bool:
        """Admit at most two accounts; legacy owner becomes the first member."""
        if not uid or not device_id:
            return False
        if not self.db:
            with self._lock:
                key = self._device_owner_doc_id(device_id)
                members = list(self._device_members.get(key, []))
                owner = self._device_owners.get(key)
                if owner and owner not in members:
                    members.insert(0, owner)
                if len(members) > 2:
                    return False
                if uid in members:
                    return True
                if len(members) >= 2:
                    return False
                members.append(uid)
                self._device_members[key] = members
                self._device_owners[key] = members[0]
                return True
        try:
            from google.cloud import firestore
            ref = self.db.collection("shellyDeviceOwners").document(self._device_owner_doc_id(device_id))
            transaction = self.db.transaction()

            @firestore.transactional
            def claim(txn):
                snapshot = ref.get(transaction=txn)
                data = (snapshot.to_dict() or {}) if snapshot.exists else {}
                members = self._membership_uids(data)
                if len(members) > 2:
                    return False
                if uid in members:
                    return True
                if len(members) >= 2:
                    return False
                members.append(uid)
                txn.set(ref, {
                    "ownerUid": members[0],
                    "memberUids": members,
                    "maxMembers": 2,
                    "membershipRevision": int(data.get("membershipRevision") or 0) + 1,
                    "deviceIdHash": self._device_owner_doc_id(device_id),
                    "updatedAt": datetime.now(timezone.utc),
                    "state": "owned",
                }, merge=True)
                return True

            return bool(self._run_metadata_transaction(claim))
        except Exception as error:
            # Ownership must fail closed if its authoritative registry is unavailable.
            raise RuntimeError("deviceRegistryUnavailable") from error

    @staticmethod
    def _membership_uids(data: dict) -> list[str]:
        raw_members = data.get("memberUids", [])
        if not isinstance(raw_members, list) or any(not isinstance(v, str) or not v for v in raw_members):
            raise ValueError("invalidMemberRegistry")
        members = list(raw_members)
        owner = str(data.get("ownerUid") or "")
        if owner and owner not in members:
            members.insert(0, owner)
        return list(dict.fromkeys(members))

    def preview_membership_migration(self) -> dict:
        """Read-only dry run. Report counts, never account/device identifiers."""
        records = ((snapshot.to_dict() or {} for snapshot in self.db.collection("shellyDeviceOwners").stream())
                   if self.db else ({"ownerUid": owner, "memberUids": self._device_members.get(key, [])}
                                    for key, owner in self._device_owners.items()))
        result = {"legacySingleOwner": 0, "alreadyMultiMember": 0, "invalidOverCapacity": 0, "unowned": 0}
        for data in records:
            members = self._membership_uids(data)
            category = ("invalidOverCapacity" if len(members) > 2 else
                        "unowned" if not members else
                        "legacySingleOwner" if not data.get("memberUids") else "alreadyMultiMember")
            result[category] += 1
        return result

    def device_member_count(self, device_id: str) -> int:
        key = self._device_owner_doc_id(device_id)
        if self.db:
            snapshot = self.db.collection("shellyDeviceOwners").document(key).get()
            return len(self._membership_uids(snapshot.to_dict() or {}))
        return len(self._device_members.get(key, [self._device_owners[key]] if key in self._device_owners else []))

    def device_owned_by(self, uid: str, device_id: str) -> bool:
        if not uid or not device_id:
            return False
        key = self._device_owner_doc_id(device_id)
        if not self.db:
            with self._lock:
                return uid in self._device_members.get(key, [self._device_owners.get(key)])
        try:
            snapshot = self.db.collection("shellyDeviceOwners").document(key).get()
            members = self._membership_uids(snapshot.to_dict() or {})
            return snapshot.exists and len(members) <= 2 and uid in members
        except Exception:
            return False

    def device_membership(self, uid: str, device_id: str) -> dict:
        if self.db:
            # One owners read (it also proves membership) and the cached
            # shellyDevices snapshot instead of a second profile read (Task108).
            snapshot = self.db.collection("shellyDeviceOwners").document(self._device_owner_doc_id(device_id)).get()
            registry = snapshot.to_dict() or {} if snapshot.exists else {}
            try:
                members = self._membership_uids(registry)
            except Exception:
                members = []
            if not snapshot.exists or len(members) > 2 or uid not in members:
                raise PermissionError("deviceForbidden")
            inventory = self.db.collection("shellyInventory").document(device_id).get().to_dict() or {}
            profile = next((data for doc_id, data in self._shelly_device_docs(uid)
                            if str(data.get("deviceId") or doc_id) == device_id), {})
            version = int(inventory.get("codeVersion") or 0)
        else:
            if not self.device_owned_by(uid, device_id):
                raise PermissionError("deviceForbidden")
            key = self._device_owner_doc_id(device_id)
            members = self._device_members.get(key, [self._device_owners.get(key)])
            profile = self._synced_profiles.get((uid, device_id), {})
            version = int(profile.get("acknowledgedCodeVersion") or 0)
            registry = {}
        acknowledged = int(profile.get("acknowledgedCodeVersion") or 0)
        return {"memberCount": len(members), "maxMembers": 2,
                "membershipRevision": int(registry.get("membershipRevision") or 0),
                "codeVersion": version, "acknowledgedCodeVersion": acknowledged,
                "codeRefreshRequired": version > acknowledged}

    def shared_device_session(self, uid: str, device_id: str) -> ChargingSession | None:
        """Authorized internal lookup; do not serialize another member's session."""
        if not self.device_owned_by(uid, device_id):
            raise PermissionError("deviceForbidden")
        key = self._device_owner_doc_id(device_id)
        if self.db:
            snapshot = self.db.collection("shellyDeviceLocks").document(key).get()
            data = (snapshot.to_dict() or {}) if snapshot.exists else {}
            owner, session_id = data.get("ownerUid"), data.get("sessionId")
        else:
            with self._lock:
                owner, session_id = self._device_leases.get(key, (None, None))
        if not owner or not session_id:
            return None
        session = self.get_session(owner, session_id)
        if session is None or self._device_owner_doc_id(session.device_id) != key:
            raise RuntimeError("deviceSessionUnverified")
        return session

    def release_device_owner(self, uid: str, device_id: str) -> bool:
        """Release ownership only after the caller has verified OFF and no active session."""
        if not self.db:
            with self._lock:
                key = self._device_owner_doc_id(device_id)
                members = list(self._device_members.get(key, [self._device_owners.get(key)]))
                if uid not in members or key in self._device_leases:
                    return False
                members.remove(uid)
                self._device_members[key] = members
                if members:
                    self._device_owners[key] = members[0]
                else:
                    self._device_owners.pop(key, None)
                return True
        try:
            from google.cloud import firestore
            ref = self.db.collection("shellyDeviceOwners").document(self._device_owner_doc_id(device_id))
            lock_ref = self.db.collection("shellyDeviceLocks").document(self._device_owner_doc_id(device_id))
            transaction = self.db.transaction()

            @firestore.transactional
            def release(txn):
                snapshot = ref.get(transaction=txn)
                lock = lock_ref.get(transaction=txn)
                data = (snapshot.to_dict() or {}) if snapshot.exists else {}
                members = self._membership_uids(data)
                if uid not in members or lock.exists:
                    return False
                members.remove(uid)
                # Preserve registry/revision even when the final member leaves.
                txn.set(ref, {
                    "ownerUid": members[0] if members else "",
                    "memberUids": members, "maxMembers": 2,
                    "membershipRevision": int(data.get("membershipRevision") or 0) + 1,
                    "state": "owned" if members else "unlinked",
                }, merge=True)
                return True

            return bool(self._run_metadata_transaction(release))
        except Exception:
            return False

    def reserve_cloud_request_slot(self, credential_fingerprint: str, interval_seconds: float = 1.1) -> float:
        """Deprecated: future reservations cannot provide OFF priority."""
        raise RuntimeError("legacyCloudSlotUnsupported")

    def _cloud_dispatch_change(self, credential_fingerprint, action):
        # Task 123: an East Asia table replaces the nam5 Firestore transaction
        # (~0.5 s each, three per Cloud call). Same protocol; API and worker
        # switch together via SHELLY_DISPATCH_TABLE_ACCOUNT.
        from .azure_dispatch import configured_store
        store = configured_store()
        if store is not None:
            return store.change(credential_fingerprint, action)
        if not self.db:
            raise RuntimeError("cloudRateLimiterUnavailable")
        if not re.fullmatch(r"[a-f0-9]{64}", credential_fingerprint):
            raise RuntimeError("cloudLimiterMalformed")
        from google.cloud import firestore
        ref = self.db.collection("shellyCloudRateLimits").document(credential_fingerprint)
        @firestore.transactional
        def change(txn):
            snapshot = ref.get(transaction=txn)
            data = (snapshot.to_dict() or {}) if snapshot.exists else {}
            updated, result = action(data, datetime.now(timezone.utc))
            if updated != data:
                txn.set(ref, updated)
            return result
        return self._run_metadata_transaction(change)

    def run_cloud_request(self, fingerprint, operation, *, priority_off=False, sleeper=time.sleep, guard=None,
                          admission_budget=None):
        from .cloud_dispatch import CloudDispatchGate
        return CloudDispatchGate(lambda action: self._cloud_dispatch_change(fingerprint, action),
                                 sleeper=sleeper).run(operation, priority_off=priority_off, guard=guard,
                                                      admission_budget=admission_budget)

    def defer_cloud_requests(self, fingerprint, seconds):
        from .cloud_dispatch import set_cooldown
        if isinstance(seconds, bool) or not isinstance(seconds, (float, int)) or not math.isfinite(seconds) or seconds < 1.1:
            raise RuntimeError("cloudLimiterMalformed")
        self._cloud_dispatch_change(fingerprint, lambda data, now: set_cooldown(data, now, seconds))

    def _shelly_device_docs(self, uid: str) -> list[tuple[str, dict]]:
        """users/{uid}/shellyDevices, read at most once per HTTP request.

        Request-scoped only: another process (worker, second API) must see an
        enrollment/unlink immediately, so nothing is cached across requests.
        """
        memo = self._request_memo()
        if memo is not None and uid in memo:
            return [(doc_id, deepcopy(data)) for doc_id, data in memo[uid]]
        docs = [(snapshot.id, snapshot.to_dict() or {})
                for snapshot in self.db.collection("users").document(uid).collection("shellyDevices").stream()]
        if memo is not None:
            memo[uid] = docs
        return [(doc_id, deepcopy(data)) for doc_id, data in docs]

    @staticmethod
    def _request_memo() -> dict | None:
        try:
            from flask import g, has_request_context
        except Exception:
            return None
        if not has_request_context():
            return None
        if not hasattr(g, "_shelly_docs_memo"):
            g._shelly_docs_memo = {}
        return g._shelly_docs_memo

    def _invalidate_shelly_docs(self, uid: str) -> None:
        memo = self._request_memo()
        if memo is not None:
            memo.pop(uid, None)

    def list_bindings(self, uid: str) -> list[DeviceBinding]:
        with self._lock:
            cached = list(self._bindings.get(uid, {}).values())
        if not self.db:
            return cached
        # Other workers may change enrollment/evidence/binding. An unbounded
        # process cache must never override the authoritative metadata.
        bindings = []
        for snapshot_id, data in self._shelly_device_docs(uid):
            binding = DeviceBinding(
                device_id=str(data.get("deviceId") or snapshot_id),
                display_name=str(data.get("displayName") or "Shelly sạc xe"),
                model=str(data.get("model") or "unknown"), generation=int(data.get("generation") or 3),
                provider=str(data.get("provider") or "integrator"),
                connection_mode=str(data.get("connectionMode") or "server_cloud"),
                permissions=list(data.get("permissions") or ["read", "control"]),
                online=bool(data.get("online")), power_meter_verified=bool(data.get("powerMeterVerified")),
                safe_boot_verified=bool(data.get("safeBootVerified")),
                no_load_test_verified=bool(data.get("noLoadTestVerified")),
                last_verified_at=_date(data.get("lastVerifiedAt")),
                revoked_at=_date(data.get("revokedAt")),
                created_at=_date(data.get("createdAt")) or datetime.now(timezone.utc),
                updated_at=_date(data.get("updatedAt")) or datetime.now(timezone.utc),
                vehicle_id=str(data.get("vehicleId")) if data.get("vehicleId") else None,
                shared=bool(data.get("shared")),
                owner_uid=uid,
            )
            bindings.append(binding)
        with self._lock:
            self._bindings[uid] = {item.device_id: item for item in bindings}
        return bindings

    def get_binding(self, uid: str, vehicle_id: str | None = None) -> DeviceBinding | None:
        active = [item for item in self.list_bindings(uid) if item.revoked_at is None]
        if vehicle_id:
            exact = [item for item in active if item.vehicle_id == vehicle_id]
            if exact:
                return exact[0] if len(exact) == 1 else None
            shared = [item for item in active if item.shared]
            if shared:
                return shared[0] if len(shared) == 1 else None
            # A legacy unscoped binding is usable only while the account has
            # no explicit vehicle bindings. Once any binding is vehicle-bound,
            # never fall through to another vehicle's charger.
            legacy = [item for item in active if item.vehicle_id is None]
            # An unscoped legacy device may only be used transparently while
            # the account still has a single active vehicle. With multiple
            # vehicles, force explicit setup rather than guessing.
            if len(legacy) == 1 and len(active) == 1 and not self.has_multiple_active_vehicles(uid):
                return legacy[0]
            return None
        return active[0] if len(active) == 1 else None

    def has_multiple_active_vehicles(self, uid: str) -> bool:
        if self.db:
            try:
                count = 0
                for snapshot in self.db.collection("Vehicles").where("ownerUid", "==", uid).stream():
                    data = snapshot.to_dict() or {}
                    if data.get("isDeleted") is True or data.get("isArchived") is True or data.get("archivedAt") is not None:
                        continue
                    count += 1
                    if count > 1:
                        return True
                return False
            except Exception:
                # A failed lookup must not weaken isolation; require explicit
                # binding setup until vehicle ownership can be established.
                return True
        with self._lock:
            count = sum(
                1 for vehicle_id, owner in self._vehicle_owners.items()
                if owner == uid and (uid, vehicle_id) not in self._archived_vehicles
            )
        return count > 1

    def migrate_single_vehicle_binding(self, uid: str) -> DeviceBinding | None:
        """Non-destructively bind a legacy single device to a single vehicle.

        V3 accounts stored a Shelly binding without ``vehicle_id``.  We only
        migrate when both sides are unambiguous; otherwise the caller must
        show the device/vehicle selector and no cross-vehicle guess is made.
        """
        active = [item for item in self.list_bindings(uid) if item.revoked_at is None]
        legacy = [item for item in active if item.vehicle_id is None]
        if len(active) != 1 or len(legacy) != 1:
            return None
        vehicle_ids: list[str] = []
        if self.db:
            try:
                snapshots = self.db.collection("Vehicles").where("ownerUid", "==", uid).stream()
                for snapshot in snapshots:
                    data = snapshot.to_dict() or {}
                    if data.get("isDeleted") is True or data.get("isArchived") is True or data.get("archivedAt") is not None:
                        continue
                    vehicle_ids.append(str(snapshot.id))
            except Exception:
                return None
        else:
            with self._lock:
                vehicle_ids = [
                    vehicle_id for vehicle_id, owner in self._vehicle_owners.items()
                    if owner == uid and (uid, vehicle_id) not in self._archived_vehicles
                ]
        if len(vehicle_ids) != 1:
            return None
        binding = legacy[0]
        binding.vehicle_id = vehicle_ids[0]
        binding.updated_at = datetime.now(timezone.utc)
        self.save_binding(uid, binding)
        return binding

    def revoke_binding(self, uid: str, device_id: str, when: datetime) -> None:
        binding = next((b for b in self.list_bindings(uid) if b.device_id == device_id), None)
        if binding:
            binding.revoked_at = when
            binding.updated_at = when
            with self._lock:
                self._bindings.setdefault(uid, {})[device_id] = binding
            if self.db:
                self.db.collection("users").document(uid).collection("shellyDevices").document(device_id).set(binding.to_dict(), merge=True)

    def enroll_connection_code(self, uid: str, entry, operation_id: str,
                               vehicle_id: str | None = None) -> dict:
        """Commit membership, vault, binding and receipt together after Cloud validation.

        Code rotation is not credential rotation: an existing enrollment keeps
        its verification and encrypted profile. No hardware command is issued.
        """
        if not self._profile_vault.configured:
            raise ProfileVaultError("profileVaultUnavailable")
        device_id = entry.device_id
        profile = entry.to_profile_dict()
        now = datetime.now(timezone.utc)
        encrypted = self._profile_vault.encrypt(uid, device_id, self._profile_secrets(profile))
        new_metadata = self._profile_metadata(profile, revision=1, now=now)
        new_binding = DeviceBinding(
            device_id=device_id, display_name=entry.device_name, model=entry.model,
            generation=3, provider="vault_cloud", connection_mode="server_cloud",
            owner_uid=uid, vehicle_id=vehicle_id, shared=False,
            no_load_test_verified=False,
        )
        new_metadata.update(new_binding.to_dict())
        receipt_id = hashlib.sha256(f"{entry.code}|{uid}".encode()).hexdigest()

        def validate(code_data, members, receipt_exists, inventory):
            expiry = code_data.get("expiresAt")
            if isinstance(expiry, str):
                expiry = datetime.fromisoformat(expiry.replace("Z", "+00:00"))
            if (code_data.get("isRevoked") or (expiry and expiry <= now) or
                    (inventory.get("activeCode") and inventory["activeCode"] != entry.code)):
                raise ValueError("connectionCodeUnavailable")
            if receipt_exists and uid not in members:
                raise PermissionError("redemptionRevoked")
            if len(members) > 2 or (uid not in members and len(members) >= 2):
                raise PermissionError("DEVICE_MEMBER_LIMIT_REACHED")

        if not self.db:
            with self._lock:
                if vehicle_id and self.vehicle_for_owner(uid, vehicle_id) is None:
                    raise PermissionError("vehicleForbidden")
                key = self._device_owner_doc_id(device_id)
                members = list(self._device_members.get(key, [self._device_owners[key]] if key in self._device_owners else []))
                receipts = getattr(self, "_enrollment_receipts", {})
                validate(entry.to_dict(), members, receipt_id in receipts, {})
                existing = self._synced_profiles.get((uid, device_id), {})
                # A legacy direct profile (advanced_direct) is upgraded, never kept:
                # keeping it would make the redeem a silent no-op for control.
                keep_existing = (uid in members and existing and existing.get("revokedAt") is None
                                 and existing.get("connectionMode") != "advanced_direct")
                if (keep_existing and vehicle_id and existing.get("vehicleId")
                        not in (None, "", vehicle_id) and not existing.get("shared")):
                    raise ValueError("bindingVehicleConflict")
                metadata = dict(existing if keep_existing else new_metadata)
                if not keep_existing and not vehicle_id and existing.get("vehicleId"):
                    metadata["vehicleId"] = existing["vehicleId"]
                # Upgrade an unscoped legacy enrollment only when explicitly
                # selected by this member; retain evidence and never auto-share.
                if keep_existing and vehicle_id and not metadata.get("vehicleId"):
                    metadata["vehicleId"] = vehicle_id
                    metadata["shared"] = False
                metadata["acknowledgedCodeVersion"] = entry.code_version
                if uid not in members:
                    members.append(uid)
                self._device_members[key] = members
                self._device_owners[key] = members[0]
                self._synced_profiles[(uid, device_id)] = metadata
                self._profile_read_cache.pop((uid, device_id), None)
                if not keep_existing:
                    self._profile_vault_records[(uid, device_id)] = {"ownerUid": uid, **encrypted}
                    self._bindings.setdefault(uid, {})[device_id] = new_binding
                elif vehicle_id and not existing.get("vehicleId"):
                    binding = self._bindings.get(uid, {}).get(device_id)
                    if binding:
                        binding.vehicle_id = vehicle_id
                        binding.shared = False
                if receipt_id not in receipts:
                    entry.redemption_count += 1
                receipts[receipt_id] = {"operationId": operation_id}
                self._enrollment_receipts = receipts
                return metadata

        from google.cloud import firestore
        owner_ref = self.db.collection("shellyDeviceOwners").document(self._device_owner_doc_id(device_id))
        code_ref = self.db.collection("shellyConnectionCodes").document(entry.code)
        receipt_ref = self.db.collection("shellyCodeRedemptions").document(receipt_id)
        profile_ref = self._profile_doc(uid, device_id)
        inventory_ref = self.db.collection("shellyInventory").document(device_id)
        vault_ref = self.db.collection("ShellyCredentialVault").document(self._profile_vault.document_id(uid, device_id))

        @firestore.transactional
        def enroll(txn):
            owner_snapshot = owner_ref.get(transaction=txn)
            code_snapshot = code_ref.get(transaction=txn)
            receipt = receipt_ref.get(transaction=txn)
            old_profile = profile_ref.get(transaction=txn)
            inventory_snapshot = inventory_ref.get(transaction=txn)
            if vehicle_id:
                vehicle_snapshot = self.db.collection("Vehicles").document(vehicle_id).get(transaction=txn)
                vehicle = vehicle_snapshot.to_dict() or {}
                if (not vehicle_snapshot.exists or vehicle.get("ownerUid") != uid or
                        vehicle.get("isDeleted") is True or vehicle.get("isArchived") is True or
                        vehicle.get("archivedAt") is not None):
                    raise PermissionError("vehicleForbidden")
            owner_data = owner_snapshot.to_dict() or {}
            members = self._membership_uids(owner_data)
            if not code_snapshot.exists:
                raise ValueError("connectionCodeUnavailable")
            code_data = code_snapshot.to_dict() or {}
            inventory = inventory_snapshot.to_dict() or {}
            validate(code_data, members, receipt.exists, inventory)
            previous = old_profile.to_dict() or {} if old_profile.exists else {}
            # A legacy direct profile (advanced_direct) is upgraded to server_cloud
            # with the admin-issued vault credentials and fresh (unverified) safety
            # evidence; only an existing server enrollment survives code rotation.
            keep_existing = (uid in members and previous and previous.get("revokedAt") is None
                             and previous.get("connectionMode") != "advanced_direct")
            if (keep_existing and vehicle_id and previous.get("vehicleId")
                    not in (None, "", vehicle_id) and not previous.get("shared")):
                raise ValueError("bindingVehicleConflict")
            metadata = dict(previous if keep_existing else new_metadata)
            if not keep_existing and not vehicle_id and previous.get("vehicleId"):
                metadata["vehicleId"] = previous["vehicleId"]
            if keep_existing and vehicle_id and not metadata.get("vehicleId"):
                metadata["vehicleId"] = vehicle_id
                metadata["shared"] = False
            metadata["acknowledgedCodeVersion"] = int(code_data.get("codeVersion") or 0)
            if uid not in members:
                members.append(uid)
                txn.set(owner_ref, {"ownerUid": members[0], "memberUids": members,
                    "maxMembers": 2, "membershipRevision": int(owner_data.get("membershipRevision") or 0) + 1,
                    "state": "owned", "updatedAt": now}, merge=True)
            if not keep_existing:
                txn.set(vault_ref, {"ownerUid": uid, "deviceId": device_id, **encrypted})
            txn.set(profile_ref, metadata)
            if not receipt.exists:
                txn.set(receipt_ref, {"uid": uid, "operationId": operation_id, "redeemedAt": now,
                    "codeVersion": metadata["acknowledgedCodeVersion"]})
                txn.update(code_ref, {"redemptionCount": int(code_data.get("redemptionCount") or 0) + 1})
            return metadata

        metadata = self._run_metadata_transaction(enroll)
        with self._lock:
            self._synced_profiles[(uid, device_id)] = dict(metadata)
            self._profile_read_cache.pop((uid, device_id), None)
        return metadata

    # ── Direct profile sync vault ─────────────────────────────────────
    # The users/{uid}/shellyDevices document deliberately holds metadata only.
    # Raw Cloud/LAN credentials are encrypted in ShellyCredentialVault, which
    # has no client Firestore rule and is available through authenticated API
    # restore only.

    @staticmethod
    def _profile_metadata(profile: dict, *, revision: int, now: datetime) -> dict:
        verification = profile.get("verification") if isinstance(profile.get("verification"), dict) else {}
        device_id = str(profile.get("deviceId") or "").strip()
        model = str(profile.get("model") or "S3PL-00112EU").strip()
        verified_device_id = str(verification.get("verifiedDeviceId") or "").strip()
        verified_model = str(verification.get("verifiedModel") or "").strip()
        fingerprint = str(verification.get("verificationFingerprint") or "").strip()
        # Boolean flags from a mobile client are only historical evidence when
        # they are bound to the exact device/model and a non-secret
        # configuration fingerprint.  This prevents a client from declaring a
        # relay safe without first completing the device readback flow.
        identity_verified = bool(
            fingerprint
            and verified_device_id.lower() == device_id.lower()
            and verified_model.upper() == model.upper()
        )
        return {
            "deviceId": device_id,
            "displayName": str(profile.get("deviceName") or "Shelly sạc xe").strip(),
            "model": model,
            "firmware": str(profile.get("firmware") or "").strip(),
            "vehicleId": str(profile.get("vehicleId") or "").strip() or None,
            "connectionMode": "advanced_direct",
            "provider": "direct_cloud_lan",
            "revision": revision,
            "source": str(profile.get("source") or "android").strip() or "android",
            "credentialRef": "vault",
            "hasCredentialVault": True,
            "cloudVerified": identity_verified and verification.get("cloudVerified") is True,
            "lanVerified": identity_verified and verification.get("lanVerified") is True,
            "powerMeterVerified": identity_verified and verification.get("powerMeterVerified") is True,
            "safeBootVerified": identity_verified and verification.get("safeBootVerified") is True,
            # A client cannot self-certify a physical no-load test. The only
            # writer of this bit is the server-side safety-test transaction.
            "noLoadTestVerified": False,
            "verifiedDeviceId": verified_device_id,
            "verifiedModel": verified_model,
            "verificationFingerprint": fingerprint,
            "verifiedAt": verification.get("verifiedAt") or now,
            "updatedAt": now,
            "revokedAt": None,
        }

    @staticmethod
    def _profile_secrets(profile: dict) -> dict:
        return {
            "cloudHost": str(profile.get("cloudHost") or "").strip(),
            "cloudAuthKey": str(profile.get("cloudAuthKey") or "").strip(),
            "lanAddress": str(profile.get("lanAddress") or "").strip(),
            "localUsername": str(profile.get("localUsername") or "admin").strip() or "admin",
            "localPassword": str(profile.get("localPassword") or ""),
        }

    @staticmethod
    def _valid_cloud_host(value: str) -> bool:
        parsed = urlparse(value)
        return bool(
            parsed.scheme == "https"
            and parsed.hostname
            and not parsed.username and not parsed.password
            and parsed.netloc == parsed.hostname
            and (parsed.hostname == "shelly.cloud" or parsed.hostname.endswith(".shelly.cloud"))
            and parsed.path in ("", "/")
            and not parsed.params
            and not parsed.query
            and not parsed.fragment
        )

    @staticmethod
    def _profile_is_verified(metadata: dict) -> bool:
        return bool(
            metadata.get("cloudVerified")
            and metadata.get("powerMeterVerified")
            and metadata.get("safeBootVerified")
            and metadata.get("noLoadTestVerified")
            and metadata.get("deviceId")
            and str(metadata.get("verifiedDeviceId") or "").lower() == str(metadata.get("deviceId") or "").lower()
            and str(metadata.get("verifiedModel") or "").upper() == str(metadata.get("model") or "").upper()
            and metadata.get("verificationFingerprint")
        )

    def _profile_doc(self, uid: str, device_id: str):
        return self.db.collection("users").document(uid).collection("shellyDevices").document(device_id)

    def list_synced_profiles(self, uid: str, vehicle_id: str | None = None) -> list[dict]:
        values: list[dict] = []
        if self.db:
            for snapshot_id, data in self._shelly_device_docs(uid):
                if data.get("connectionMode") not in {"advanced_direct", "server_cloud"}:
                    continue
                if data.get("revokedAt") is not None:
                    continue
                if vehicle_id and data.get("vehicleId") not in (vehicle_id, None, ""):
                    continue
                value = dict(data)
                value.setdefault("deviceId", snapshot_id)
                values.append(value)
        else:
            with self._lock:
                values = [
                    dict(value) for (owner, _device), value in self._synced_profiles.items()
                    if owner == uid and value.get("revokedAt") is None and
                    (not vehicle_id or value.get("vehicleId") in (vehicle_id, None, ""))
                ]
        values.sort(key=lambda value: (self._profile_is_verified(value), value.get("revision", 0), str(value.get("updatedAt") or "")), reverse=True)
        return values

    def migrate_legacy_profile_secrets(self, uid: str) -> int:
        """Move pre-vault secrets out of legacy device metadata once.

        The migration only runs with a configured vault and never reports the
        secret values. Documents missing a key remain metadata-only.
        """
        if not self.db or not self._profile_vault.configured:
            return 0
        migrated = 0
        for snapshot in self.db.collection("users").document(uid).collection("shellyDevices").stream():
            data = snapshot.to_dict() or {}
            key = str(data.get("cloudAuthKey") or data.get("authKey") or data.get("apiKey") or "").strip()
            host = str(data.get("cloudHost") or data.get("host") or data.get("server") or "").strip()
            if not key or not host:
                if (data.get("connectionMode") == "advanced_direct" and not data.get("hasCredentialVault")
                        and data.get("metadataOnly") is not True):
                    snapshot.reference.set({"metadataOnly": True}, merge=True)
                continue
            profile = {
                "deviceId": str(data.get("deviceId") or snapshot.id),
                "deviceName": data.get("displayName") or data.get("deviceName") or data.get("name"),
                "model": data.get("model"), "vehicleId": data.get("vehicleId"),
                "cloudHost": host, "cloudAuthKey": key,
                "lanAddress": data.get("lanAddress") or data.get("ip"),
                "localUsername": data.get("localUsername") or "admin",
                "localPassword": data.get("localPassword") or "",
                "source": "legacy_migration",
                "verification": {
                    "cloudVerified": data.get("cloudVerified") is True,
                    "lanVerified": data.get("lanVerified") is True,
                    "powerMeterVerified": data.get("powerMeterVerified") is True,
                    "safeBootVerified": data.get("safeBootVerified") is True,
                    "noLoadTestVerified": data.get("noLoadTestVerified") is True,
                },
            }
            try:
                self.save_synced_profile(uid, profile, expected_revision=int(data.get("revision") or 0))
                from firebase_admin import firestore as admin_firestore
                snapshot.reference.set({
                    "cloudAuthKey": admin_firestore.DELETE_FIELD,
                    "authKey": admin_firestore.DELETE_FIELD,
                    "apiKey": admin_firestore.DELETE_FIELD,
                    "localPassword": admin_firestore.DELETE_FIELD,
                    "host": admin_firestore.DELETE_FIELD,
                    "server": admin_firestore.DELETE_FIELD,
                    "ip": admin_firestore.DELETE_FIELD,
                    "metadataOnly": False,
                }, merge=True)
                migrated += 1
            except (ProfileVaultError, ValueError, PermissionError, RuntimeError):
                # Leave the document untouched if it cannot be migrated.
                continue
        return migrated

    def save_synced_profile(self, uid: str, profile: dict, expected_revision: int | None = None) -> dict:
        if not self._profile_vault.configured:
            raise ProfileVaultError("Server chưa cấu hình SHELLY_PROFILE_MASTER_KEY")
        device_id = str(profile.get("deviceId") or "").strip()
        secrets = self._profile_secrets(profile)
        if not device_id or not secrets["cloudHost"] or not secrets["cloudAuthKey"]:
            raise ValueError("Thiếu Device ID, Cloud host hoặc Authorization Cloud Key")
        if not self._valid_cloud_host(secrets["cloudHost"]):
            raise ValueError("Cloud host phải dùng HTTPS và thuộc miền shelly.cloud")
        vehicle_id = str(profile.get("vehicleId") or "").strip()
        if vehicle_id and self.vehicle_for_owner(uid, vehicle_id) is None:
            raise PermissionError("Xe không thuộc tài khoản này")
        if not self.claim_device_owner(uid, device_id):
            raise PermissionError("DEVICE_MEMBER_LIMIT_REACHED")
        old: dict = {}
        if self.db:
            snapshot = self._profile_doc(uid, device_id).get()
            old = snapshot.to_dict() or {} if snapshot.exists else {}
        else:
            with self._lock:
                old = dict(self._synced_profiles.get((uid, device_id), {}))
        old_revision = int(old.get("revision") or 0)
        if expected_revision is not None and expected_revision != old_revision:
            raise RuntimeError("profileRevisionConflict")
        now = datetime.now(timezone.utc)
        metadata = self._profile_metadata(profile, revision=old_revision + 1, now=now)
        encrypted = self._profile_vault.encrypt(uid, device_id, secrets)
        vault_data = {
            "ownerUid": uid,
            "deviceId": device_id,
            "revision": metadata["revision"],
            "updatedAt": now,
            **encrypted,
        }
        if self.db:
            self.db.collection("ShellyCredentialVault").document(
                self._profile_vault.document_id(uid, device_id)
            ).set(vault_data, merge=True)
            self._profile_doc(uid, device_id).set(metadata, merge=True)
        with self._lock:
            self._synced_profiles[(uid, device_id)] = dict(metadata)
            self._profile_read_cache.pop((uid, device_id), None)
            self._profile_vault_records[(uid, device_id)] = dict(vault_data)
        self.append_audit(uid, "shelly_profile_saved", device_id=device_id, vehicle_id=vehicle_id, revision=metadata["revision"])
        return metadata

    def _invalidate_profile_cache(self, uid: str, device_id: str | None = None) -> None:
        with self._lock:
            for key in [k for k in self._profile_read_cache if k[0] == uid and (device_id is None or k[1] == device_id)]:
                self._profile_read_cache.pop(key, None)

    def restore_synced_profile(self, uid: str, device_id: str, *, audit: bool = True,
                               max_age_seconds: float = 0) -> dict | None:
        """Decrypt one profile. ``max_age_seconds`` > 0 allows a recent in-process
        copy (status reads only); commands and safety checks pass 0 for a fresh
        read. Only the explicit restore endpoint records an audit event."""
        key = (uid, device_id)
        if max_age_seconds > 0:
            with self._lock:
                cached = self._profile_read_cache.get(key)
            if cached and time.monotonic() - cached[0] <= max_age_seconds:
                return dict(cached[1])
        profile = self._restore_synced_profile_uncached(uid, device_id, audit=audit)
        with self._lock:
            if profile is None:
                self._profile_read_cache.pop(key, None)
            else:
                self._profile_read_cache[key] = (time.monotonic(), dict(profile))
        return profile

    def _restore_synced_profile_uncached(self, uid: str, device_id: str, *, audit: bool) -> dict | None:
        profiles = [item for item in self.list_synced_profiles(uid) if item.get("deviceId") == device_id]
        if not profiles:
            return None
        metadata = profiles[0]
        if self.db:
            snapshot = self.db.collection("ShellyCredentialVault").document(
                self._profile_vault.document_id(uid, device_id)
            ).get()
            if not snapshot.exists:
                return None
            vault = snapshot.to_dict() or {}
        else:
            with self._lock:
                vault = dict(self._profile_vault_records.get((uid, device_id), {}))
            if not vault:
                return None
        if vault.get("ownerUid") != uid:
            return None
        secrets = self._profile_vault.decrypt(uid, device_id, vault)
        if audit:
            self.append_audit(uid, "shelly_profile_restored", device_id=device_id, revision=metadata.get("revision"))
        return {**metadata, **secrets}

    def resolve_synced_profile(self, uid: str, vehicle_id: str | None = None) -> dict | None:
        profiles = self.list_synced_profiles(uid, vehicle_id)
        return profiles[0] if profiles else None

    def verify_synced_profile(self, uid: str, device_id: str, verification: dict,
                              *, expected_revision: int | None = None) -> dict | None:
        profiles = [item for item in self.list_synced_profiles(uid) if item.get("deviceId") == device_id]
        if not profiles:
            return None
        current = profiles[0]
        revision = int(current.get("revision") or 0) + 1
        now = datetime.now(timezone.utc)
        verified_device_id = str(verification.get("verifiedDeviceId") or current.get("deviceId") or "").strip()
        verified_model = str(verification.get("verifiedModel") or current.get("model") or "").strip()
        fingerprint = str(verification.get("verificationFingerprint") or "").strip()
        identity_verified = bool(
            fingerprint
            and verified_device_id.lower() == str(current.get("deviceId") or "").lower()
            and verified_model.upper() == str(current.get("model") or "").upper()
        )
        update = {
            "revision": revision,
            "cloudVerified": identity_verified and verification.get("cloudVerified") is True,
            "lanVerified": identity_verified and verification.get("lanVerified") is True,
            "powerMeterVerified": identity_verified and verification.get("powerMeterVerified") is True,
            "safeBootVerified": identity_verified and verification.get("safeBootVerified") is True,
            "noLoadTestVerified": identity_verified and verification.get("noLoadTestVerified") is True,
            "verifiedDeviceId": verified_device_id,
            "verifiedModel": verified_model,
            "verificationFingerprint": fingerprint,
            "verificationFingerprintVersion": verification.get("verificationFingerprintVersion"),
            "onObserved": verification.get("onObserved") is True,
            "timerObserved": verification.get("timerObserved") is True,
            "timerAutoOffObserved": verification.get("timerAutoOffObserved") is True,
            "relayOffVerified": verification.get("relayOffVerified") is True,
            "verifiedAt": now,
            "updatedAt": now,
        }
        def checked_update(actual):
            actual_revision = actual.get("revision")
            if (expected_revision is not None and (
                    type(expected_revision) is not int or actual_revision != expected_revision)) or actual.get("revokedAt"):
                raise RuntimeError("profileRevisionConflict")
            return {**update, "revision": int(actual_revision or 0) + 1}

        if self.db:
            from google.cloud import firestore
            ref = self._profile_doc(uid, device_id)

            @firestore.transactional
            def persist(txn):
                actual = ref.get(transaction=txn)
                if not actual.exists:
                    raise RuntimeError("profileRevisionConflict")
                actual = actual.to_dict() or {}
                changes = checked_update(actual)
                txn.set(ref, changes, merge=True)
                return {**actual, **changes}

            result = self._run_metadata_transaction(persist)
        else:
            with self._lock:
                actual = self._synced_profiles.get((uid, device_id))
                if actual is None:
                    raise RuntimeError("profileRevisionConflict")
                result = {**actual, **checked_update(actual)}
        with self._lock:
            self._synced_profiles[(uid, device_id)] = result
            self._profile_read_cache.pop((uid, device_id), None)
        return result

    def revoke_synced_profile(self, uid: str, device_id: str) -> bool:
        profiles = [item for item in self.list_synced_profiles(uid) if item.get("deviceId") == device_id]
        if not profiles:
            return False
        now = datetime.now(timezone.utc)
        if self.db:
            self._profile_doc(uid, device_id).set({"revokedAt": now, "updatedAt": now}, merge=True)
            self.db.collection("ShellyCredentialVault").document(
                self._profile_vault.document_id(uid, device_id)
            ).delete()
        with self._lock:
            self._synced_profiles.pop((uid, device_id), None)
            self._profile_read_cache.pop((uid, device_id), None)
            self._profile_vault_records.pop((uid, device_id), None)
        self.append_audit(uid, "shelly_profile_revoked", device_id=device_id)
        return True

    def save_preview(self, uid: str, preview: ChargePreview) -> None:
        with self._lock:
            self._previews.setdefault(uid, {})[preview.preview_id] = preview
        # A preview is part of the arming contract.  Keeping it only in the
        # API process meant a normal restart between Preview and Start made a
        # safe request look expired.  The server-owned TTL document lets a
        # restarted worker recover exactly the same prediction.
        if self.db:
            self.db.collection("users").document(uid).collection(
                "smartChargePreviews"
            ).document(preview.preview_id).set(preview.to_dict(), merge=True)

    def get_preview(self, uid: str, preview_id: str) -> ChargePreview | None:
        with self._lock:
            cached = self._previews.get(uid, {}).get(preview_id)
        if cached is not None or not self.db:
            return cached
        snapshot = (self.db.collection("users").document(uid)
                    .collection("smartChargePreviews").document(preview_id).get())
        if not snapshot.exists:
            return None
        try:
            preview = _preview(snapshot.to_dict() or {})
        except (KeyError, TypeError, ValueError):
            return None
        if preview.expires_at <= datetime.now(timezone.utc):
            return None
        with self._lock:
            self._previews.setdefault(uid, {})[preview.preview_id] = preview
        return preview

    def save_session(self, uid: str, session: ChargingSession) -> None:
        if session.owner_uid not in (None, uid):
            raise PermissionError("sessionOwnerMismatch")
        payload = session.to_dict()
        payload["owner_uid"] = uid
        payload["idempotency_key"] = session.idempotency_key

        def validate(previous):
            if not previous:
                return
            if (previous.get("owner_uid") not in (None, uid)
                    or previous.get("session_id") != session.session_id
                    or previous.get("vehicle_id") != session.vehicle_id
                    or self._device_owner_doc_id(previous.get("device_id", "")) != self._device_owner_doc_id(session.device_id)):
                raise PermissionError("sessionIdentityMismatch")
            if previous.get("state") not in NONTERMINAL_SESSION_STATES and session.state != previous.get("state"):
                raise RuntimeError("sessionAlreadyTerminal")
            if previous.get("state") in {"stopping", "unknown"} and session.state in {"arming", "starting", "active"}:
                raise RuntimeError("sessionRecoveryRequired")
            if int(previous.get("version") or 1) > session.version:
                raise RuntimeError("sessionRevisionConflict")

        if self.db:
            from google.cloud import firestore
            ref = self.db.collection("users").document(uid).collection("smartChargingSessions").document(session.session_id)

            @firestore.transactional
            def persist(txn):
                previous = ref.get(transaction=txn)
                validate(previous.to_dict() if previous.exists else None)
                txn.set(ref, payload, merge=True)

            self._run_metadata_transaction(persist)
        with self._lock:
            key = (uid, session.session_id)
            if not self.db:
                previous = self._session_write_snapshots.get(key)
                try:
                    validate(previous)
                except Exception:
                    # Test/local callers often hold the same mutable object.
                    # Rehydrate the last accepted state instead of caching a
                    # mutation rejected by the persistence contract.
                    if previous:
                        self._sessions.setdefault(uid, {})[session.session_id] = _session(previous)
                    raise
            self._session_write_snapshots[key] = deepcopy(payload)
            self._sessions.setdefault(uid, {})[session.session_id] = session
            self._idempotency[(uid, session.idempotency_key)] = session.session_id
        # A terminal session must release both lock layers.  Leaving the
        # Firestore lease until its 12-hour expiry prevented a legitimate next
        # charging session after a successful OFF verification.
        if session.state not in NONTERMINAL_SESSION_STATES:
            self.release_device_session(uid, session.device_id, session.session_id)

    def claim_device_and_create_session(self, uid: str, session: ChargingSession) -> bool:
        """Reserve the device and write the brand-new session atomically.

        Same rules as claim_device_session() followed by save_session() for a
        new row (Task 123: one Firestore transaction instead of two, ~1.5 s
        each from East Asia to nam5). False when the device is taken.
        """
        if not self.db:
            if not self.claim_device_session(uid, session.device_id, session.session_id):
                return False
            self.save_session(uid, session)
            return True
        if session.owner_uid not in (None, uid):
            raise PermissionError("sessionOwnerMismatch")
        lease_key = self._device_owner_doc_id(session.device_id)
        payload = session.to_dict()
        payload["owner_uid"] = uid
        payload["idempotency_key"] = session.idempotency_key
        now = datetime.now(timezone.utc)
        try:
            from google.cloud import firestore
            lock_ref = self.db.collection("shellyDeviceLocks").document(lease_key)
            member_ref = self.db.collection("shellyDeviceOwners").document(lease_key)
            session_ref = (self.db.collection("users").document(uid)
                           .collection("smartChargingSessions").document(session.session_id))

            @firestore.transactional
            def claim_and_create(txn):
                # One batched read inside the transaction (three sequential
                # reads cost ~0.45 s each from East Asia to nam5).
                snapshots = {snap.reference.path: snap
                             for snap in txn.get_all([lock_ref, member_ref, session_ref])}
                lock = snapshots[lock_ref.path]
                members = snapshots[member_ref.path]
                existing = snapshots[session_ref.path]
                if uid not in self._membership_uids(members.to_dict() or {}):
                    return False
                data = lock.to_dict() or {} if lock.exists else {}
                same_operation = data.get("ownerUid") == uid and data.get("sessionId") == session.session_id
                if lock.exists and not same_operation:
                    return False
                if lock.exists and data.get("leaseKind", "charging") != "charging":
                    return False
                if existing.exists:
                    raise RuntimeError("sessionAlreadyExists")
                txn.set(lock_ref, {"ownerUid": uid, "sessionId": session.session_id, "leaseKind": "charging",
                                   "deviceIdHash": lease_key, "updatedAt": now})
                txn.set(session_ref, payload)
                return True

            claimed = bool(self._run_metadata_transaction(claim_and_create))
        except Exception as error:
            # The combined transaction is only an optimization. On any
            # unexpected error fall back to the proven two-step path, which
            # fails closed by itself (a lock already taken by this same
            # session id is treated as the same operation).
            import sys
            print(f"[smart-charge] combined claim failed ({type(error).__name__}); using two-step claim",
                  file=sys.stderr, flush=True)
            if not self.claim_device_session(uid, session.device_id, session.session_id):
                return False
            self.save_session(uid, session)
            return True
        with self._lock:
            if claimed:
                self._device_leases[lease_key] = (uid, session.session_id)
                self._device_lease_kinds[lease_key] = "charging"
                self._session_write_snapshots[(uid, session.session_id)] = deepcopy(payload)
                self._sessions.setdefault(uid, {})[session.session_id] = session
                self._idempotency[(uid, session.idempotency_key)] = session.session_id
            else:
                self._device_leases.pop(lease_key, None)
                self._device_lease_kinds.pop(lease_key, None)
        return claimed

    def claim_device_session(self, uid: str, device_id: str, session_id: str, *, lease_kind: str = "charging") -> bool:
        """Atomically reserve a physical Shelly for one active session.

        The in-memory lock protects one process; Firestore prevents two workers
        from arming the same device. Neither lock expires on a timer: an
        unknown relay must be resolved by readback before explicit release.
        """
        now = datetime.now(timezone.utc)
        if lease_kind not in {"charging", "lan_control"}:
            return False
        lease_key = self._device_owner_doc_id(device_id)
        if not self.db:
            with self._lock:
                existing = self._device_leases.get(lease_key)
                if existing and existing != (uid, session_id):
                    return False
                if existing and self._device_lease_kinds.get(lease_key, "charging") != lease_kind:
                    return False
                self._device_leases[lease_key] = (uid, session_id)
                self._device_lease_kinds[lease_key] = lease_kind
            return True
        try:
            from google.cloud import firestore
            ref = self.db.collection("shellyDeviceLocks").document(self._device_owner_doc_id(device_id))
            member_ref = self.db.collection("shellyDeviceOwners").document(lease_key)
            transaction = self.db.transaction()

            @firestore.transactional
            def claim(txn):
                snapshot = ref.get(transaction=txn)
                members_snapshot = member_ref.get(transaction=txn)
                if uid not in self._membership_uids(members_snapshot.to_dict() or {}):
                    return False
                data = (snapshot.to_dict() or {}) if snapshot.exists else {}
                same_operation = data.get("ownerUid") == uid and data.get("sessionId") == session_id
                # Legacy expiresAt is deliberately ignored. Taking over an
                # expired unknown ON would permit a second energizing command.
                if snapshot.exists and not same_operation:
                    return False
                if snapshot.exists and data.get("leaseKind", "charging") != lease_kind:
                    return False
                txn.set(ref, {"ownerUid": uid, "sessionId": session_id, "leaseKind": lease_kind, "deviceIdHash": self._device_owner_doc_id(device_id), "updatedAt": now})
                return True

            claimed = bool(self._run_metadata_transaction(claim))
            # A lease released by another process must not remain busy because
            # this process remembers the old operation. Firestore is authority.
            with self._lock:
                if claimed:
                    self._device_leases[lease_key] = (uid, session_id)
                    self._device_lease_kinds[lease_key] = lease_kind
                else:
                    self._device_leases.pop(lease_key, None)
                    self._device_lease_kinds.pop(lease_key, None)
            return claimed
        except Exception:
            # Do not weaken the safety gate when the central lock cannot be
            # read or written. The caller must fail closed.
            with self._lock:
                self._device_leases.pop(lease_key, None)
                self._device_lease_kinds.pop(lease_key, None)
            return False

    def device_lock(self, device_id: str) -> dict:
        """Read-only view of the physical device lock (owner, session, kind)."""
        lease_key = self._device_owner_doc_id(device_id)
        if not self.db:
            with self._lock:
                owner, session_id = self._device_leases.get(lease_key, (None, None))
                kind = self._device_lease_kinds.get(lease_key, "charging")
            return {"ownerUid": owner, "sessionId": session_id, "leaseKind": kind} if owner else {}
        snapshot = self.db.collection("shellyDeviceLocks").document(lease_key).get()
        data = snapshot.to_dict() or {} if snapshot.exists else {}
        return {"ownerUid": data.get("ownerUid"), "sessionId": data.get("sessionId"),
                "leaseKind": data.get("leaseKind", "charging")} if data.get("ownerUid") else {}

    def release_device_session(self, uid: str, device_id: str, session_id: str) -> None:
        lease_key = self._device_owner_doc_id(device_id)
        with self._lock:
            lease = self._device_leases.get(lease_key)
            if lease and lease[:2] == (uid, session_id):
                self._device_leases.pop(lease_key, None)
                self._device_lease_kinds.pop(lease_key, None)
        if self.db:
            try:
                from google.cloud import firestore
                ref = self.db.collection("shellyDeviceLocks").document(self._device_owner_doc_id(device_id))
                transaction = self.db.transaction()

                @firestore.transactional
                def release(txn):
                    snapshot = ref.get(transaction=txn)
                    data = (snapshot.to_dict() or {}) if snapshot.exists else {}
                    if data.get("ownerUid") == uid and data.get("sessionId") == session_id:
                        txn.delete(ref)

                release(transaction)
            except Exception:
                pass

    def release_lan_operation_after_off(self, uid: str, device_id: str, operation_id: str) -> bool:
        """Called only after fresh server OFF; never release a charging lease.

        Recheck the exact lease in a transaction so readback cannot release
        another operation acquired while the network request was running.
        Untyped legacy leases remain locked for explicit recovery.
        """
        key = self._device_owner_doc_id(device_id)
        if self.db:
            from google.cloud import firestore
            ref = self.db.collection("shellyDeviceLocks").document(key)
            member_ref = self.db.collection("shellyDeviceOwners").document(key)
            session_ref = self.db.collection("users").document(uid).collection("smartChargingSessions").document(operation_id)

            @firestore.transactional
            def release(txn):
                lock = ref.get(transaction=txn)
                member = member_ref.get(transaction=txn)
                session = session_ref.get(transaction=txn)
                data = lock.to_dict() or {}
                if (uid not in self._membership_uids(member.to_dict() or {})
                        or data.get("ownerUid") != uid or data.get("sessionId") != operation_id
                        or data.get("leaseKind") != "lan_control" or session.exists):
                    return False
                txn.delete(ref)
                return True

            released = bool(self._run_metadata_transaction(release))
            if not released:
                return False
        with self._lock:
            if not self.db and (
                    self._device_leases.get(key) != (uid, operation_id)
                    or self._device_lease_kinds.get(key) != "lan_control"
                    or self.get_session(uid, operation_id) is not None):
                return False
            if self._device_leases.get(key) == (uid, operation_id):
                self._device_leases.pop(key, None)
                self._device_lease_kinds.pop(key, None)
        return True

    def upsert_charge_log(self, uid: str, session: ChargingSession) -> None:
        """Upsert the same ChargeLogs document while active and when terminal."""
        if not self.db:
            return
        payload = {
            "id": session.session_id,
            "sessionId": session.session_id,
            "vehicleId": session.vehicle_id,
            "ownerUid": uid,
            "startTime": session.created_at,
            "endTime": session.stopped_at if session.state in ("completed", "cancelled", "interrupted", "failed") else None,
            "startBatteryPercent": round(session.start_soc),
            # A target is a plan, not an observed battery result. Keep this
            # null when no capacity-backed estimate exists.
            "endBatteryPercent": round(session.actual_end_soc if session.actual_end_soc is not None else session.estimated_soc) if (session.actual_end_soc is not None or session.estimated_soc is not None) else None,
            "targetBatteryPercent": round(session.target_soc),
            "source": "shelly_smart_charging",
            "shellyDeviceId": session.device_id,
            "controlTransport": session.transport,
            "plannedStopAt": session.effective_stop_at,
            "actualStopAt": session.stopped_at or session.updated_at,
            "stopReason": session.stop_reason,
            "sessionState": session.state,
            "isActive": session.state in NONTERMINAL_SESSION_STATES,
            "energyWh": session.energy_used_wh,
            "predictionSource": session.prediction_source,
            "predictionConfidence": session.prediction_confidence,
            "predictionModelKey": session.model_key,
            "predictionModelVersion": session.model_version,
            "predictionRuntimeHealth": session.runtime_health,
            "predictionWarnings": session.prediction_warnings,
            "fallbackReason": session.fallback_reason,
            "predictedDurationSeconds": session.predicted_duration_seconds,
            "predictionAnalyzedAt": session.prediction_analyzed_at,
            "socEstimated": session.estimated_soc is not None,
            "socEstimateSource": session.soc_estimate_source,
            "socEstimateQuality": session.soc_estimate_quality,
            "socEstimationVersion": session.soc_estimation_version,
            "chargingEfficiency": session.charging_efficiency,
            "capacitySource": session.capacity_source,
            "capacityRevision": session.capacity_revision,
            "lastMeterEnergyWh": session.last_meter_energy_wh,
            "estimatedStoredEnergyWh": session.estimated_stored_energy_wh,
            "etaCandidates": [item.to_dict() for item in session.eta_candidates],
            "etaFusionReason": session.fusion_reason,
            "personalProfileVersion": session.profile_version,
            "personalAdapterVersion": session.adapter_version,
            "safetyEvents": [item.to_dict() for item in session.safety_events],
            "safetyPolicyVersion": session.safety_policy_version,
            "actualEndSoc": session.actual_end_soc,
            "trainingEligible": session.training_eligible,
            "telemetryCoverage": session.telemetry_coverage,
            "personalizationStage": session.personalization_stage,
            "baseAiMinutes": session.base_ai_minutes,
            "physicsMinutes": session.physics_minutes,
            "personalMinutes": session.personal_minutes,
            "finalMinutes": session.final_minutes,
            "fusionWeights": session.fusion_weights,
            "effectiveCapacityWh": session.effective_capacity_wh,
            "nominalCapacityWh": session.nominal_capacity_wh,
            "stateOfHealth": session.state_of_health,
            "shellyTemperatureC": session.shelly_temperature_c,
            "shellyTemperatureMaxC": session.shelly_temperature_max_c,
            "anomalyLevel": charge_anomaly.live_level(session.anomaly_events or []),
            "batteryTemperatureC": session.battery_temperature_c,
            "averagePowerW": session.average_power_w,
            "peakPowerW": session.peak_power_w,
            "averageVoltageV": session.average_voltage_v,
            "averageCurrentA": session.average_current_a,
            "userStopReason": session.user_stop_reason,
            "personalAiTrainingState": session.training_state,
            "personalAiTrainingReason": session.training_reason,
            # Task 126 target charging + learning labels.
            "strategy": session.strategy,
            "stopMode": session.stop_mode,
            "targetEnergyWh": session.target_energy_wh,
            "modelWhPerPct": session.model_wh_per_pct,
            "socCorrectionPct": session.soc_correction_pct,
            "carriedOffsetPct": session.carried_offset_pct,
            "estimatedEndSoc": session.estimated_soc,
            "socError": session.soc_error,
            "endOdoKm": session.end_odo_km,
            "gaugeTrustLevel": session.gauge_trust_level,
            "startOdoKm": session.start_odo_km,
            "startSocSource": session.start_soc_source,
            "startSocAgeMin": session.start_soc_age_min,
            "linkGapCount": session.link_gap_count,
            "linkGapSeconds": round(session.link_gap_seconds, 1),
            "isDeleted": False,
            "updatedAt": datetime.now(timezone.utc),
        }
        self.db.collection("ChargeLogs").document(session.session_id).set(payload, merge=True)
        # Server Cloud owns telemetry, therefore it also advances the vehicle
        # snapshot after a durable terminal log. Never move it backwards over
        # a newer confirmed/user reading.
        # A junk session (no real charge, nothing confirmed — e.g. a no-load
        # ON/OFF test) must not become the vehicle's battery reading: it
        # relabelled the owner's typed 79 % as "Ước tính sau phiên sạc"
        # (QA 130).
        if (session.state in ("completed", "cancelled", "interrupted", "failed")
                and not session_is_junk(session)):
            soc = session.actual_end_soc if session.actual_end_soc is not None else session.estimated_soc
            observed_at = session.stopped_at or session.updated_at
            if soc is not None and session.vehicle_id:
                try:
                    vehicle = self.db.collection("Vehicles").document(session.vehicle_id)
                    current = vehicle.get().to_dict() or {}
                    existing_at = _date(current.get("batteryDataUpdatedAt"))
                    if current.get("ownerUid") == uid and (existing_at is None or existing_at <= observed_at):
                        snapshot = {
                            "currentBattery": round(soc),
                            "lastBatteryPercent": round(soc),
                            "hasBatteryData": True,
                            "batteryDataSource": "user_confirmed" if session.actual_end_soc is not None else "smart_charge_estimated",
                            "batteryDataSessionId": session.session_id,
                            "batteryDataUpdatedAt": observed_at,
                            # QA 166: a charge's end is never a scooter that shut off.
                            "batteryCutoff": False,
                            "updatedAt": datetime.now(timezone.utc),
                        }
                        # The ODO typed with the confirmed % only ever moves
                        # the odometer forward (Task 126).
                        odo = session.end_odo_km
                        try:
                            existing_odo = float(current.get("currentOdo") or 0)
                        except (TypeError, ValueError):
                            existing_odo = 0.0
                        if odo is not None and odo >= existing_odo:
                            snapshot["currentOdo"] = odo
                        vehicle.set(snapshot, merge=True)
                except Exception:
                    # The ChargeLog is canonical; a later reconciliation can
                    # retry the denormalized vehicle snapshot safely.
                    pass

    def get_by_idempotency(self, uid: str, key: str) -> ChargingSession | None:
        with self._lock:
            session_id = self._idempotency.get((uid, key))
            cached = self._sessions.get(uid, {}).get(session_id) if session_id else None
        if cached or not self.db:
            return cached
        matches = self.db.collection("users").document(uid).collection("smartChargingSessions").where("idempotency_key", "==", key).limit(1).stream()
        for snapshot in matches:
            session = _session(snapshot.to_dict() or {})
            self.save_session(uid, session)
            return session
        return None

    def current_session(self, uid: str, vehicle_id: str | None = None, device_id: str | None = None) -> ChargingSession | None:
        # A history page may be stale or limited.  Live state must come from
        # the active-session query, otherwise a new charge can disappear after
        # another terminal record has been written.
        active = self.active_sessions(uid)
        if vehicle_id:
            active = [s for s in active if s.vehicle_id == vehicle_id]
        if device_id:
            active = [s for s in active if s.device_id == device_id]
        return active[0] if active else None

    def active_sessions(self, uid: str, *, strict: bool = False) -> list[ChargingSession]:
        """Return every active vehicle session, not only the legacy first one."""
        if self.db:
            try:
                snapshots = (self.db.collection("users").document(uid)
                             .collection("smartChargingSessions")
                             .where("state", "in", sorted(NONTERMINAL_SESSION_STATES))
                             .limit(20).stream())
                values = []
                for snapshot in snapshots:
                    session = _session(snapshot.to_dict() or {})
                    if session.owner_uid in (None, uid):
                        values.append(session)
                if strict and len(values) >= 20:
                    raise RuntimeError("workerAccountScanCapacityReached")
                with self._lock:
                    for session in values:
                        self._sessions.setdefault(uid, {})[session.session_id] = session
                return values
            except Exception:
                if strict:
                    raise
                # A missing index must not make the safety path unsafe; the
                # bounded in-memory fallback is still preferable to a broad
                # history scan in a request path.
                pass
        with self._lock:
            return [s for s in self._sessions.get(uid, {}).values()
                    if s.state in NONTERMINAL_SESSION_STATES]

    def list_all_active_sessions(self) -> list[dict]:
        """Bounded collection-group scan used only by the reconciliation worker."""
        if not self.db:
            with self._lock:
                return [
                    {"uid": uid, "vehicle_id": item.vehicle_id}
                    for uid, items in self._sessions.items()
                    for item in items.values()
                    if item.state in NONTERMINAL_SESSION_STATES
                ]
        try:
            snapshots = (self.db.collection_group("smartChargingSessions")
                         .where("state", "in", sorted(NONTERMINAL_SESSION_STATES))
                         .limit(100).stream())
            result = []
            for snapshot in snapshots:
                parts = snapshot.reference.path.split("/")
                if len(parts) < 4 or parts[0] != "users":
                    continue
                data = snapshot.to_dict() or {}
                result.append({"uid": parts[1], "vehicle_id": data.get("vehicle_id") or data.get("vehicleId")})
            return result
        except Exception:
            return []

    def get_session(self, uid: str, session_id: str) -> ChargingSession | None:
        with self._lock:
            cached = self._sessions.get(uid, {}).get(session_id)
        # A running session can be changed by the worker (another container)
        # or another phone: only terminal copies are safe to reuse (Task 125).
        if not self.db or (cached and cached.state not in NONTERMINAL_SESSION_STATES):
            return cached
        snapshot = (self.db.collection("users").document(uid)
                    .collection("smartChargingSessions").document(session_id).get())
        if not snapshot.exists:
            return None
        session = _session(snapshot.to_dict() or {})
        if session.owner_uid not in (None, uid):
            return None
        with self._lock:
            self._sessions.setdefault(uid, {})[session_id] = session
        return session

    def session_samples(self, uid: str, session_id: str) -> list[dict]:
        """QA 167: the stored 1-minute curve of a session (owner-scoped). A
        terminal copy cached from the history list carries no curve."""
        with self._lock:
            cached = self._sessions.get(uid, {}).get(session_id)
        if cached is not None and cached.telemetry_samples:
            return list(cached.telemetry_samples)
        if not self.db:
            return []
        snapshot = (self.db.collection("users").document(uid)
                    .collection("smartChargingSessions").document(session_id).get())
        data = (snapshot.to_dict() or {}) if snapshot.exists else {}
        if data.get("owner_uid") not in (None, uid):
            return []
        return [dict(item) for item in (data.get("telemetry_samples") or []) if isinstance(item, dict)]

    def get_session_or_charge_log(self, uid: str, session_id: str) -> ChargingSession | None:
        """Resolve Cloud runtime sessions and verified Direct-mode summaries.

        Direct mode owns hardware credentials locally, but its terminal
        ChargeLog is still an authenticated, owner-scoped input to personal
        calibration.  This compatibility resolver removes the old
        ``sessionNotFound`` dead-end without widening ownership.
        """
        session = self.get_session(uid, session_id)
        if session is not None or not self.db:
            return session
        snapshot = self.db.collection("ChargeLogs").document(session_id).get()
        if not snapshot.exists:
            return None
        data = snapshot.to_dict() or {}
        if data.get("ownerUid") != uid or data.get("source") != "shelly_smart_charging":
            return None
        try:
            session = _session_from_charge_log(data, snapshot.id, uid)
        except (KeyError, TypeError, ValueError):
            return None
        with self._lock:
            self._sessions.setdefault(uid, {})[session.session_id] = session
        return session

    def erase_session(self, uid: str, session_id: str) -> bool:
        """Privacy erase a terminal session and its raw telemetry only."""
        session = self.get_session(uid, session_id)
        log_data: dict = {}
        log = None
        if self.db:
            log = self.db.collection("ChargeLogs").document(session_id)
            snapshot = log.get()
            if snapshot.exists:
                log_data = snapshot.to_dict() or {}
                if log_data.get("ownerUid") != uid:
                    return False
        if session is None and not log_data:
            return False
        state = session.state if session is not None else str(
            log_data.get("sessionState") or log_data.get("status") or ""
        )
        if state in NONTERMINAL_SESSION_STATES:
            return False
        vehicle_id = session.vehicle_id if session is not None else str(
            log_data.get("vehicleId") or ""
        )
        with self._lock:
            self._sessions.get(uid, {}).pop(session_id, None)
            self._telemetry.pop((uid, session_id), None)
            if session is not None:
                self._idempotency.pop((uid, session.idempotency_key), None)
            if vehicle_id:
                self._training_samples.get((uid, vehicle_id), {}).pop(
                    session_id, None
                )
                self._processed_training_sessions.discard(
                    (uid, vehicle_id, session_id)
                )
        if not self.db:
            return True
        nested = (self.db.collection("users").document(uid)
                  .collection("smartChargingSessions").document(session_id))
        nested.delete()
        for child in log.collection("smartChargeTelemetry").stream():
            child.reference.delete()
        for child in log.collection("safetyEvents").stream():
            child.reference.delete()
        (self.db.collection("users").document(uid)
         .collection("chargingTrainingSamples").document(session_id).delete())
        log.delete()
        return True

    def hide_session(self, uid: str, session_id: str) -> ChargingSession | None:
        """Hide a terminal session from normal history without destroying it."""
        session = self.get_session(uid, session_id)
        if session is None or session.state in NONTERMINAL_SESSION_STATES:
            return None
        when = datetime.now(timezone.utc)
        session.hidden_at = when
        session.updated_at = when
        self.save_session(uid, session)
        if self.db:
            self.db.collection("ChargeLogs").document(session_id).set(
                {"hiddenByUserAt": when, "isDeleted": False, "updatedAt": when},
                merge=True,
            )
        return session

    def history(self, uid: str, limit: int = 20) -> list[ChargingSession]:
        with self._lock:
            self._last_history_skipped = 0
            cached = {item.session_id: item for item in self._sessions.get(uid, {}).values()}
        values: list[ChargingSession] = []
        if self.db:
            # ChargeLogs is the canonical durable history. Read it first so
            # terminal summaries restored from older sessions remain visible
            # even when their nested runtime session document is missing.
            # QA 149: always, not only when this process has nothing cached:
            # with one running charge in memory the cache came back alone and
            # the owner's habits read "1 charge in 60 days" with 8 on record.
            with self._lock:
                together = uid in self._no_charge_logs
            legacy = None
            if together:
                with ThreadPoolExecutor(max_workers=2) as pool:
                    logs_job = pool.submit(self._charge_log_history, uid, limit)
                    legacy_job = pool.submit(self._legacy_history, uid, limit)
                    values = logs_job.result()
                    try:
                        legacy = legacy_job.result()
                    except Exception:
                        # Read again below only if it is needed, as before.
                        legacy = None
            else:
                values = self._charge_log_history(uid, limit)
            with self._lock:
                if values:
                    self._no_charge_logs.discard(uid)
                else:
                    if len(self._no_charge_logs) > 10000:
                        self._no_charge_logs.clear()
                    self._no_charge_logs.add(uid)
            if not values:
                values, skipped = legacy if legacy is not None else self._legacy_history(uid, limit)
                with self._lock:
                    self._last_history_skipped = skipped
                    for session in values:
                        # Never replace a session this process holds: it may be
                        # newer than the stored copy (a running charge).
                        self._sessions.setdefault(uid, {}).setdefault(session.session_id, session)
                        self._idempotency[(uid, session.idempotency_key)] = session.session_id
        # The copy in memory wins for a session in both (fresher state).
        merged = {item.session_id: item for item in values}
        merged.update(cached)
        values = [item for item in merged.values() if item.hidden_at is None]
        # Legacy rows carry naive timestamps (Task 127: sorting them with
        # aware ones raised TypeError on real data).
        return sorted(values, key=lambda item: _aware(item.created_at), reverse=True)[:limit]

    def _legacy_history(self, uid: str, limit: int) -> tuple[list[ChargingSession], int]:
        """Runtime session documents, the fallback when ChargeLogs is empty."""
        snapshots = (self.db.collection("users").document(uid).collection("smartChargingSessions")
                     .order_by("created_at", direction="DESCENDING").limit(limit).stream())
        values: list[ChargingSession] = []
        skipped = 0
        for item in snapshots:
            try:
                values.append(_session(item.to_dict() or {}))
            except (KeyError, TypeError, ValueError):
                # A malformed legacy document must not hide valid history.
                skipped += 1
        return values, skipped

    def _charge_log_history(self, uid: str, limit: int = 100) -> list[ChargingSession]:
        if not self.db:
            return []
        try:
            snapshots = (self.db.collection("ChargeLogs")
                         .where("ownerUid", "==", uid)
                         .where("source", "==", "shelly_smart_charging")
                         .order_by("startTime", direction="DESCENDING")
                         .limit(limit).stream())
            values: list[ChargingSession] = []
            skipped = 0
            for snapshot in snapshots:
                data = snapshot.to_dict() or {}
                # Older ChargeLogs did not persist isDeleted.  Filtering this
                # flag in Python keeps those historical summaries visible;
                # putting it in the Firestore query would silently exclude
                # every legacy document missing the field.
                if data.get("isDeleted") is True or data.get("hiddenByUserAt") is not None:
                    continue
                try:
                    values.append(_session_from_charge_log(data, snapshot.id, uid))
                except (KeyError, TypeError, ValueError):
                    skipped += 1
            with self._lock:
                self._last_history_skipped += skipped
                for session in values:
                    # Never replace a session this process holds (QA 149).
                    self._sessions.setdefault(uid, {}).setdefault(session.session_id, session)
                    self._idempotency[(uid, session.idempotency_key)] = session.session_id
            return values
        except Exception:
            # Missing composite index or a temporary Firestore failure should
            # fall back to the nested runtime collection below.
            return []

    def history_page(
        self,
        uid: str,
        limit: int = 20,
        cursor: datetime | None = None,
        strategy: str | None = None,
        vehicle_id: str | None = None,
        include_hidden: bool = False,
    ) -> tuple[list[ChargingSession], str | None]:
        limit = min(50, max(1, int(limit)))
        # Junk logs (no energy, no confirmed reading) are skipped, so read a
        # few pages ahead to still fill one page (Task 126).
        fetch = min(100, (limit + 1) * 3)
        scanned_full = False
        scanned_last: datetime | None = None
        if self.db:
            # Query the canonical ChargeLogs collection. Runtime session
            # documents are retained as a compatibility fallback below.
            query = (self.db.collection("ChargeLogs")
                     .where("ownerUid", "==", uid)
                     .where("source", "==", "shelly_smart_charging")
                     .order_by("startTime", direction="DESCENDING"))
            # Apply filters before the Firestore limit so pagination cannot
            # discard valid records belonging to the requested vehicle or
            # strategy. Composite indexes are declared in firestore.indexes.
            if strategy:
                query = query.where("strategy", "==", strategy)
            if vehicle_id:
                query = query.where("vehicleId", "==", vehicle_id)
            if cursor is not None:
                query = query.where("startTime", "<", cursor)
            query = query.where("isDeleted", "==", False).limit(fetch)
            from_charge_logs = True
            try:
                snapshots = list(query.stream())
            except Exception:
                # Keep V3 deployments working while the new ChargeLogs
                # composite index is being built.
                from_charge_logs = False
                query = (self.db.collection("users").document(uid)
                         .collection("smartChargingSessions")
                         .order_by("created_at", direction="DESCENDING"))
                if strategy:
                    query = query.where("strategy", "==", strategy)
                if vehicle_id:
                    query = query.where("vehicle_id", "==", vehicle_id)
                if cursor is not None:
                    query = query.where("created_at", "<", cursor)
                snapshots = list(query.limit(fetch).stream())
            scanned_full = len(snapshots) >= fetch
            values = []
            skipped = 0
            for item in snapshots:
                try:
                    raw = item.to_dict() or {}
                    if from_charge_logs:
                        scanned_last = _date(raw.get("startTime")) or scanned_last
                    else:
                        scanned_last = _date(raw.get("created_at")) or scanned_last
                    if raw.get("isDeleted") is True:
                        continue
                    if not include_hidden and from_charge_logs and not history_quality.is_visible(raw):
                        continue
                    values.append(
                        _session_from_charge_log(raw, item.id, uid)
                        if from_charge_logs else _session(raw)
                    )
                except (KeyError, TypeError, ValueError):
                    skipped += 1
            # During the V3→V4 migration there can be no canonical ChargeLog
            # yet while the nested runtime collection already contains valid
            # sessions.  Treat an empty canonical result as a compatibility
            # miss (without doing so for a non-empty canonical page), so an
            # empty/temporarily backfilled ChargeLogs collection cannot hide
            # existing charging history.
            if from_charge_logs and not values:
                try:
                    legacy_query = (self.db.collection("users").document(uid)
                                    .collection("smartChargingSessions")
                                    .order_by("created_at", direction="DESCENDING"))
                    if strategy:
                        legacy_query = legacy_query.where("strategy", "==", strategy)
                    if vehicle_id:
                        legacy_query = legacy_query.where("vehicle_id", "==", vehicle_id)
                    if cursor is not None:
                        legacy_query = legacy_query.where("created_at", "<", cursor)
                    for item in legacy_query.limit(fetch).stream():
                        try:
                            values.append(_session(item.to_dict() or {}))
                        except (KeyError, TypeError, ValueError):
                            skipped += 1
                except Exception:
                    # Canonical history remains authoritative when the
                    # compatibility collection is unavailable.
                    pass
            with self._lock:
                self._last_history_skipped = skipped
            with self._lock:
                for session in values:
                    self._sessions.setdefault(uid, {})[session.session_id] = session
                    self._idempotency[(uid, session.idempotency_key)] = session.session_id
        else:
            with self._lock:
                values = list(self._sessions.get(uid, {}).values())
            values.sort(key=lambda item: item.created_at, reverse=True)
            if cursor is not None:
                values = [item for item in values if item.created_at < cursor]
            with self._lock:
                self._last_history_skipped = 0
        if not include_hidden:
            values = [item for item in values
                      if item.hidden_at is None and not session_is_junk(item)]
        if strategy:
            values = [item for item in values if item.strategy == strategy]
        if vehicle_id:
            values = [item for item in values if item.vehicle_id == vehicle_id]
        page = values[:limit]
        if len(values) > limit and page:
            next_cursor = page[-1].created_at.isoformat()
        elif scanned_full and scanned_last is not None:
            # The scan window was full of junk: continue after it.
            next_cursor = scanned_last.isoformat()
        else:
            next_cursor = None
        return page, next_cursor

    def save_consent(self, state: str, uid: str, expires_at: datetime) -> None:
        with self._lock:
            self._consent[state] = (uid, expires_at, False)

    def consume_consent(self, state: str, now: datetime) -> str | None:
        with self._lock:
            item = self._consent.get(state)
            if not item or item[2] or item[1] <= now:
                return None
            self._consent[state] = (item[0], item[1], True)
            return item[0]

    def append_audit(self, uid: str, event: str, **details) -> None:
        record = {"uid": uid, "event": event, "created_at": datetime.now().astimezone().isoformat(), **details}
        with self._lock:
            self._audits.append(record)
        if self.db:
            self.db.collection("smartChargingAudit").add(record)

    def get_personal_profile(self, uid: str, vehicle_id: str) -> PersonalChargingProfile | None:
        """Profiles are always keyed by owner and vehicle; vehicle id alone is never trusted."""
        key = (uid, vehicle_id)
        with self._lock:
            cached = self._personal_profiles.get(key)
        if cached or not self.db:
            return cached
        current = self.db.collection("AiVehicleProfiles").document(_profile_id(uid, vehicle_id))
        # Non-destructive migration path for profiles written by V2.
        legacy = (self.db.collection("users").document(uid)
                  .collection("personalChargingProfiles").document(vehicle_id))
        snapshot = _first_existing(self.db, current, legacy)
        if snapshot is None:
            return None
        data = snapshot.to_dict() or {}
        if data.get("ownerUid") != uid:
            return None
        profile = _profile(uid, vehicle_id, data)
        with self._lock:
            self._personal_profiles[key] = profile
        return profile

    def get_charge_reference(self, uid: str, vehicle_id: str) -> dict | None:
        """QA 167: the vehicle's normal charging (charge_anomaly), kept next
        to ``learned`` in the same profile document; one read per session."""
        key = (uid, vehicle_id)
        if not self.db:
            with self._lock:
                return self._charge_references.get(key)
        snapshot = self.db.collection("AiVehicleProfiles").document(_profile_id(uid, vehicle_id)).get()
        data = (snapshot.to_dict() or {}) if snapshot.exists else {}
        return data.get("chargeReference") if data.get("ownerUid") == uid else None

    def get_charge_monitor(self, uid: str, vehicle_id: str) -> dict | None:
        """QA 168: the owner's Giám sát sạc settings for one vehicle."""
        key = (uid, vehicle_id)
        if not self.db:
            with self._lock:
                return self._charge_monitors.get(key)
        snapshot = self.db.collection("AiVehicleProfiles").document(_profile_id(uid, vehicle_id)).get()
        data = (snapshot.to_dict() or {}) if snapshot.exists else {}
        return data.get("chargeMonitor") if data.get("ownerUid") == uid else None

    def save_charge_monitor(self, uid: str, vehicle_id: str, settings: dict) -> None:
        with self._lock:
            self._charge_monitors[(uid, vehicle_id)] = settings
        if self.db:
            self.db.collection("AiVehicleProfiles").document(_profile_id(uid, vehicle_id)).set(
                {"ownerUid": uid, "vehicleId": vehicle_id, "chargeMonitor": settings}, merge=True)

    def save_charge_reference(self, uid: str, vehicle_id: str, reference: dict) -> None:
        with self._lock:
            self._charge_references[(uid, vehicle_id)] = reference
        if self.db:
            self.db.collection("AiVehicleProfiles").document(_profile_id(uid, vehicle_id)).set(
                {"ownerUid": uid, "vehicleId": vehicle_id, "chargeReference": reference}, merge=True)

    def save_personal_profile(self, profile: PersonalChargingProfile) -> None:
        key = (profile.owner_uid, profile.vehicle_id)
        with self._lock:
            self._personal_profiles[key] = profile
        if self.db:
            self.db.collection("AiVehicleProfiles").document(
                _profile_id(profile.owner_uid, profile.vehicle_id)
            ).set(profile.to_dict(), merge=True)

    def delete_personal_profile(self, uid: str, vehicle_id: str) -> None:
        with self._lock:
            self._personal_profiles.pop((uid, vehicle_id), None)
            self._charge_references.pop((uid, vehicle_id), None)
            self._training_samples.pop((uid, vehicle_id), None)
            # Training samples are privacy-scoped. Forget processed markers so
            # a future opt-in starts as a genuinely new profile.
            self._processed_training_sessions = {
                item for item in self._processed_training_sessions
                if not (item[0] == uid and item[1] == vehicle_id)
            }
        if self.db:
            root = self.db.collection("users").document(uid)
            profile_doc = self.db.collection("AiVehicleProfiles").document(_profile_id(uid, vehicle_id))
            # QA 170 R-48: the owner's Giám sát sạc settings are choices, not
            # learned data; keep them when the AI data is erased.
            snapshot = profile_doc.get()
            data = (snapshot.to_dict() or {}) if snapshot.exists else {}
            monitor = data.get("chargeMonitor") if data.get("ownerUid") == uid else None
            profile_doc.delete()
            if isinstance(monitor, dict):
                profile_doc.set({"ownerUid": uid, "vehicleId": vehicle_id, "chargeMonitor": monitor})
            root.collection("personalChargingProfiles").document(vehicle_id).delete()
            samples = root.collection("chargingTrainingSamples").where("vehicleId", "==", vehicle_id).stream()
            for sample in samples:
                sample.reference.delete()
            self.db.collection("personalChargingTrainingJobs").document(
                f"{uid}_{vehicle_id}"
            ).delete()

    def save_training_sample(self, uid: str, session: ChargingSession, payload: dict) -> None:
        if not self.db:
            with self._lock:
                self._processed_training_sessions.add((uid, session.vehicle_id, session.session_id))
            return
        value = dict(payload)
        value.update({
            "ownerUid": uid,
            "vehicleId": session.vehicle_id,
            "sessionId": session.session_id,
            "updatedAt": datetime.now(timezone.utc),
        })
        with self._lock:
            self._training_samples.setdefault((uid, session.vehicle_id), {}).setdefault(
                session.session_id, dict(value)
            )
        ref = (self.db.collection("users").document(uid)
               .collection("chargingTrainingSamples").document(session.session_id))
        # Training samples are immutable: duplicate ingestion is a no-op and
        # can never overwrite the original provenance/label.
        try:
            ref.create(value)
        except Exception as error:
            if "already exists" not in str(error).lower() and "already-exists" not in str(error).lower():
                raise
        # Mark only after Firestore accepted the immutable sample (or
        # confirmed it already exists). A transient write failure must remain
        # retryable instead of being mistaken for a processed session.
        with self._lock:
            self._processed_training_sessions.add((uid, session.vehicle_id, session.session_id))

    # -- Task 127: rides and battery/ODO readings ---------------------------
    def save_trip_samples(self, uid: str, vehicle_id: str, samples: list[dict]) -> int:
        """Upsert rides keyed by their id (re-importing a file is a no-op)."""
        now = datetime.now(timezone.utc)
        rows = []
        for sample in samples:
            value = {**sample, "ownerUid": uid, "vehicleId": vehicle_id,
                     "createdAt": sample.get("createdAt") or now.isoformat()}
            rows.append(value)
        with self._lock:
            bucket = self._trip_samples.setdefault((uid, vehicle_id), {})
            fresh = [row for row in rows if row["id"] not in bucket]
            for row in rows:
                bucket.setdefault(row["id"], row)
        if self.db:
            collection = self.db.collection("users").document(uid).collection("tripSamples")
            # Count new rides against Firestore, not this process's cache
            # (a re-import after a restart is all duplicates).
            try:
                existing = {snapshot.id for snapshot in
                            self.db.get_all([collection.document(row["id"]) for row in rows])
                            if snapshot.exists}
                fresh = [row for row in rows if row["id"] not in existing]
            except Exception:
                pass
            for start in range(0, len(rows), 400):
                batch = self.db.batch()
                for row in rows[start:start + 400]:
                    batch.set(collection.document(row["id"]), row, merge=True)
                batch.commit()
        return len(fresh)

    def trip_samples(self, uid: str, vehicle_id: str, limit: int = 1000) -> list[dict]:
        with self._lock:
            cached = list(self._trip_samples.get((uid, vehicle_id), {}).values())
        if not self.db:
            return [item for item in cached if not item.get("excluded")][-limit:]
        try:
            snapshots = (self.db.collection("users").document(uid).collection("tripSamples")
                         .where("vehicleId", "==", vehicle_id).limit(limit).stream())
            values = [snapshot.to_dict() or {} for snapshot in snapshots]
        except Exception:
            return [item for item in cached if not item.get("excluded")][-limit:]
        values = [item for item in values
                  if item.get("ownerUid") == uid and item.get("vehicleId") == vehicle_id
                  and not item.get("excluded")]
        with self._lock:
            self._trip_samples[(uid, vehicle_id)] = {str(item.get("id")): item for item in values}
        return sorted(values, key=lambda item: str(item.get("at") or item.get("createdAt") or ""))

    def update_vehicle_fields(self, uid: str, vehicle_id: str, fields: dict) -> None:
        """Latest battery/ODO reading on the owner's vehicle (owner checked
        by the caller through vehicle_for_owner)."""
        if self.db and fields:
            self.db.collection("Vehicles").document(vehicle_id).set(fields, merge=True)

    def add_battery_reading(self, uid: str, vehicle_id: str, reading: dict) -> dict:
        value = {**reading, "ownerUid": uid, "vehicleId": vehicle_id}
        with self._lock:
            self._battery_readings.setdefault((uid, vehicle_id), {})[value["id"]] = value
        if self.db:
            (self.db.collection("users").document(uid).collection("batteryReadings")
             .document(value["id"]).set(value))
        return value

    def battery_readings(self, uid: str, vehicle_id: str, limit: int = 20) -> list[dict]:
        """Newest first, voided readings excluded."""
        with self._lock:
            cached = list(self._battery_readings.get((uid, vehicle_id), {}).values())
        values = cached
        if self.db and not cached:
            try:
                snapshots = (self.db.collection("users").document(uid).collection("batteryReadings")
                             .where("vehicleId", "==", vehicle_id)
                             .order_by("at", direction="DESCENDING").limit(limit).stream())
                values = [snapshot.to_dict() or {} for snapshot in snapshots]
                with self._lock:
                    bucket = self._battery_readings.setdefault((uid, vehicle_id), {})
                    for item in values:
                        bucket.setdefault(str(item.get("id")), item)
            except Exception:
                values = cached
        values = [item for item in values if item.get("ownerUid") == uid and not item.get("voidedAt")]
        return sorted(values, key=lambda item: str(item.get("at") or ""), reverse=True)[:limit]

    def void_battery_reading(self, uid: str, vehicle_id: str, reading_id: str) -> bool:
        """Undo = soft void (the reading and its ride stop counting)."""
        now = datetime.now(timezone.utc).isoformat()
        with self._lock:
            item = self._battery_readings.get((uid, vehicle_id), {}).get(reading_id)
            if item is not None:
                item["voidedAt"] = now
            ride = self._trip_samples.get((uid, vehicle_id), {}).get(f"seg_{reading_id}")
            if ride is not None:
                ride["excluded"] = True
        if self.db:
            root = self.db.collection("users").document(uid)
            ref = root.collection("batteryReadings").document(reading_id)
            snapshot = ref.get()
            data = (snapshot.to_dict() or {}) if snapshot.exists else {}
            if data.get("ownerUid") != uid or data.get("vehicleId") != vehicle_id:
                return item is not None
            ref.set({"voidedAt": now}, merge=True)
            ride_ref = root.collection("tripSamples").document(f"seg_{reading_id}")
            if ride_ref.get().exists:
                ride_ref.set({"excluded": True}, merge=True)
            return True
        return item is not None

    def training_samples(self, uid: str, vehicle_id: str) -> list[dict]:
        """Return immutable, owner/vehicle-scoped samples for candidate validation."""
        with self._lock:
            cached = list(self._training_samples.get((uid, vehicle_id), {}).values())
        if not self.db:
            return cached
        try:
            snapshots = (self.db.collection("users").document(uid)
                         .collection("chargingTrainingSamples")
                         .where("vehicleId", "==", vehicle_id).stream())
            values = []
            for snapshot in snapshots:
                data = snapshot.to_dict() or {}
                if data.get("ownerUid") != uid or data.get("vehicleId") != vehicle_id:
                    continue
                # Developers can exclude a bad label through Firebase Admin
                # without mutating the immutable raw measurement.
                if data.get("trainingExcluded") is True:
                    continue
                values.append(data)
            with self._lock:
                # Firestore is authoritative here. Rebuild the bucket so an
                # Admin-side trainingExcluded change takes effect without a
                # worker restart.
                bucket: dict[str, dict] = {}
                for value in values:
                    session_id = str(value.get("sessionId") or "")
                    if session_id:
                        bucket[session_id] = value
                self._training_samples[(uid, vehicle_id)] = bucket
                return list(bucket.values())
        except Exception:
            # Training is an optional background task; never block charging on
            # a temporary Firestore read failure.
            return cached

    def review_training_sample(
        self,
        uid: str,
        vehicle_id: str,
        session_id: str,
        *,
        training_excluded: bool,
        developer_note: str,
        duration_seconds_override: float | None,
        predicted_minutes_override: float | None,
        reviewed_by: str | None,
    ) -> dict | None:
        """Apply a tightly scoped developer training override.

        Raw device measurements remain immutable. Overrides are recorded next
        to the sample and only used by the training worker, preserving an
        auditable original record.
        """
        if not self.db:
            return None
        ref = (self.db.collection("users").document(uid)
               .collection("chargingTrainingSamples").document(session_id))
        snapshot = ref.get()
        if not snapshot.exists:
            return None
        data = snapshot.to_dict() or {}
        if data.get("ownerUid") != uid or data.get("vehicleId") != vehicle_id:
            return None
        update = {
            "trainingExcluded": bool(training_excluded),
            "developerNote": developer_note[:500],
            "trainingDurationSecondsOverride": duration_seconds_override,
            "trainingPredictedMinutesOverride": predicted_minutes_override,
            "trainingReviewedAt": datetime.now(timezone.utc),
            "trainingReviewedBy": reviewed_by or uid,
        }
        ref.set(update, merge=True)
        with self._lock:
            self._training_samples.pop((uid, vehicle_id), None)
        return {**data, **update}

    def training_sample_processed(
        self, uid: str, session_id: str, vehicle_id: str | None = None
    ) -> bool:
        with self._lock:
            if vehicle_id and (uid, vehicle_id, session_id) in self._processed_training_sessions:
                return True
        if not self.db:
            return False
        snapshot = (self.db.collection("users").document(uid)
                    .collection("chargingTrainingSamples").document(session_id).get())
        # The immutable sample document is the idempotency marker regardless
        # of whether its candidate was promoted, rejected, or used only for
        # power calibration. This prevents duplicate training after restart.
        processed = snapshot.exists
        if processed:
            with self._lock:
                self._processed_training_sessions.add((uid, vehicle_id or "", session_id))
        return processed

    def enqueue_personal_training(self, uid: str, vehicle_id: str, session_id: str) -> None:
        if not self.db:
            return
        self.db.collection("personalChargingTrainingJobs").document(f"{uid}_{vehicle_id}").set({
            "ownerUid": uid,
            "vehicleId": vehicle_id,
            "triggerSessionId": session_id,
            "state": "pending",
            "updatedAt": datetime.now(timezone.utc),
        }, merge=True)

    def save_telemetry(self, uid: str, session_id: str, point: dict) -> None:
        key = (uid, session_id)
        value = dict(point)
        value["ownerUid"] = uid
        with self._lock:
            self._telemetry.setdefault(key, []).append(value)
        if self.db:
            stamp = str(value.get("timestamp") or datetime.now(timezone.utc).isoformat())
            doc_id = stamp.replace(":", "-").replace(".", "-")
            (self.db.collection("ChargeLogs").document(session_id)
             .collection("smartChargeTelemetry").document(doc_id).set(value, merge=True))

    def telemetry(self, uid: str, session_id: str, *, after: str | None = None,
                  limit: int = 120) -> list[dict]:
        limit = min(600, max(1, int(limit)))
        with self._lock:
            cached = list(self._telemetry.get((uid, session_id), []))
            cached_session = self._sessions.get(uid, {}).get(session_id)
        if cached_session and cached_session.telemetry_samples:
            values = [_expand_compact_sample(item, cached_session.transport, session_id)
                      for item in cached_session.telemetry_samples]
            return _limit_samples([item for item in values
                                   if not after or str(item.get("timestamp", "")) > after], limit, after)
        if cached or not self.db:
            values = [dict(item) for item in cached if isinstance(item, dict)]
            values.sort(key=lambda value: str(value.get("timestamp") or value.get("startedAt") or ""))
            return [item for item in values
                    if not after or str(item.get("timestamp") or item.get("startedAt") or "") > after][-limit:]
        runtime = (self.db.collection("users").document(uid)
                   .collection("smartChargingSessions").document(session_id).get())
        runtime_data = runtime.to_dict() or {} if runtime.exists else {}
        compact = runtime_data.get("telemetry_samples") or runtime_data.get("telemetrySamples")
        if isinstance(compact, list) and compact:
            values = [_expand_compact_sample(item, runtime_data.get("transport"), session_id)
                      for item in compact if isinstance(item, dict)]
            return _limit_samples([item for item in values
                                   if not after or str(item.get("timestamp", "")) > after], limit, after)
        parent = self.db.collection("ChargeLogs").document(session_id).get()
        parent_data = parent.to_dict() or {}
        if not parent.exists or parent_data.get("ownerUid") != uid:
            return []
        values: list[dict] = []
        # Direct mode persists ten 30-second samples in a five-minute chunk
        # (`points`). Easy/Server and Direct must expose the same point-level
        # contract to charts and reconciliation. Keep supporting the older
        # flat-document format as a compatibility path.
        chunks = parent.reference.collection("smartChargeTelemetry").limit(limit).stream()
        for item in chunks:
            data = item.to_dict() or {}
            if data.get("ownerUid") not in (None, uid):
                continue
            if data.get("sessionId") not in (None, session_id):
                continue
            points = data.get("points")
            if isinstance(points, list):
                for point in points:
                    if not isinstance(point, dict):
                        continue
                    value = dict(point)
                    value.setdefault("ownerUid", uid)
                    value.setdefault("sessionId", session_id)
                    values.append(value)
            elif data:
                values.append(data)
        values.sort(key=lambda value: str(value.get("timestamp") or value.get("startedAt") or ""))
        return [item for item in values
                if not after or str(item.get("timestamp") or item.get("startedAt") or "") > after][-limit:]

def _limit_samples(values: list[dict], limit: int, after) -> list[dict]:
    """With a cursor (live paging) keep the newest; without one, thin the
    whole session evenly so a long charge is not cut to its end (QA 167)."""
    if len(values) <= limit:
        return values
    if after:
        return values[-limit:]
    step = (len(values) - 1) / (limit - 1) if limit > 1 else len(values)
    return [values[round(index * step)] for index in range(limit)] if limit > 1 else values[-1:]


def _expand_compact_sample(value: dict, transport=None, session_id=None) -> dict:
    """Expand minute-level runtime samples to the chart API contract."""
    timestamp = value.get("timestamp") or value.get("t")
    if isinstance(timestamp, (int, float)):
        timestamp = datetime.fromtimestamp(timestamp, timezone.utc).isoformat()
    power = float(value.get("powerAverageW", value.get("p", 0)) or 0)
    return {
        "sessionId": value.get("sessionId", session_id),
        "timestamp": str(timestamp or datetime.now(timezone.utc).isoformat()),
        "elapsedSeconds": int(value.get("elapsedSeconds", value.get("elapsed_s", 0)) or 0),
        "powerAverageW": power,
        "powerMinimumW": float(value.get("powerMinimumW", power) or 0),
        "powerMaximumW": float(value.get("powerMaximumW", power) or 0),
        "voltageV": float(value.get("voltageV", value.get("v", 0)) or 0),
        "currentA": float(value.get("currentA", value.get("a", 0)) or 0),
        # The plug's temperature (server samples: temp_shelly; QA 167 fix).
        "temperatureC": next((value.get(key) for key in ("temperatureC", "temp_shelly", "temp_bat")
                              if value.get(key) is not None), None),
        "sessionEnergyWh": value.get("sessionEnergyWh", value.get("wh")),
        "energyMinuteWh": value.get("energyMinuteWh", value.get("bm")),
        "energyWh": float(value.get("energyWh", value.get("e_wh", 0)) or 0),
        "estimatedSoc": value.get("estimatedSoc", value.get("est_soc")),
        "relay": bool(value.get("relay", True)),
        "timerRemainingSeconds": value.get("timerRemainingSeconds"),
        "transport": value.get("transport", transport),
        "quality": value.get("quality", "good"),
    }


def _date(value):
    if hasattr(value, "to_datetime"):
        try:
            value = value.to_datetime()
        except Exception:
            return None
    if isinstance(value, datetime):
        return value if value.tzinfo else value.replace(tzinfo=timezone.utc)
    if isinstance(value, str):
        try:
            return datetime.fromisoformat(value.replace("Z", "+00:00"))
        except ValueError:
            return None
    return None


def _required_date(data: dict, key: str) -> datetime:
    value = _date(data.get(key))
    if value is None:
        raise ValueError(f"invalid session date: {key}")
    return value


def _session(data: dict) -> ChargingSession:
    return ChargingSession(
        session_id=str(data["session_id"]), device_id=str(data["device_id"]), vehicle_id=str(data["vehicle_id"]),
        state=str(data["state"]), start_soc=float(data["start_soc"]), target_soc=float(data["target_soc"]),
        predicted_minutes=int(data["predicted_minutes"]), prediction_source=str(data.get("prediction_source") or "unknown"),
        predicted_duration_seconds=int(data.get("predicted_duration_seconds") or int(data["predicted_minutes"]) * 60),
        prediction_confidence=data.get("prediction_confidence"), created_at=_required_date(data, "created_at"), updated_at=_required_date(data, "updated_at"),
        ai_stop_at=_required_date(data, "ai_stop_at"), effective_stop_at=_required_date(data, "effective_stop_at"),
        absolute_safety_stop_at=_required_date(data, "absolute_safety_stop_at"), idempotency_key=str(data["idempotency_key"]),
        strategy=str(data.get("strategy") or "ai_target"),
        model_key=str(data.get("model_key") or "charging_time"),
        model_version=str(data.get("model_version") or "unknown"),
        runtime_health=str(data.get("runtime_health") or "unknown"),
        prediction_warnings=list(data.get("prediction_warnings") or []),
        fallback_reason=data.get("fallback_reason"),
        prediction_analyzed_at=_date(data.get("prediction_analyzed_at")),
        estimated_soc=data.get("estimated_soc"), baseline_energy_wh=data.get("baseline_energy_wh"),
        last_meter_energy_wh=data.get("last_meter_energy_wh"), energy_used_wh=float(data.get("energy_used_wh") or 0),
        energy_quality=str(data.get("energy_quality") or "good"),
        estimated_stored_energy_wh=data.get("estimated_stored_energy_wh"),
        charging_efficiency=float(data.get("charging_efficiency") or .90),
        capacity_source=data.get("capacity_source"), capacity_revision=data.get("capacity_revision"),
        soc_estimate_source=data.get("soc_estimate_source"),
        soc_estimate_quality=str(data.get("soc_estimate_quality") or "unavailable"),
        soc_estimation_version=int(data.get("soc_estimation_version") or 1),
        relay_verified=bool(data.get("relay_verified")), timer_verified=bool(data.get("timer_verified")), transport=str(data.get("transport") or "shelly_cloud"),
        stopped_at=_date(data.get("stopped_at")), stop_reason=data.get("stop_reason"), version=int(data.get("version") or 1), last_error=data.get("last_error"),
        eta_candidates=[EtaCandidate(
            source=str(item.get("source") or "unknown"),
            duration_seconds=int(item.get("durationSeconds") or item.get("duration_seconds") or 0),
            weight=float(item.get("weight") or 0), confidence=float(item.get("confidence") or 0),
            available=bool(item.get("available", True)), reason=item.get("reason"),
        ) for item in (data.get("eta_candidates") or []) if isinstance(item, dict)],
        fusion_reason=str(data.get("fusion_reason") or "global_ai_only"),
        profile_version=data.get("profile_version"), adapter_version=data.get("adapter_version"),
        safety_events=[SmartChargeSafetyEvent(
            kind=str(item.get("kind") or "unknown"), severity=str(item.get("severity") or "warning"),
            message=str(item.get("message") or ""), observed_value=item.get("observedValue"),
            created_at=_date(item.get("createdAt")) or datetime.now(timezone.utc),
        ) for item in (data.get("safety_events") or []) if isinstance(item, dict)],
        actual_end_soc=data.get("actual_end_soc"), training_eligible=bool(data.get("training_eligible")),
        telemetry_coverage=float(data.get("telemetry_coverage") or 0),
        owner_uid=data.get("owner_uid"),
        personalization_stage=str(data.get("personalization_stage") or "base"),
        base_ai_minutes=data.get("base_ai_minutes"), physics_minutes=data.get("physics_minutes"),
        personal_minutes=data.get("personal_minutes"), final_minutes=data.get("final_minutes"),
        fusion_weights=dict(data.get("fusion_weights") or {}),
        effective_capacity_wh=data.get("effective_capacity_wh"), nominal_capacity_wh=data.get("nominal_capacity_wh"),
        state_of_health=data.get("state_of_health"), shelly_temperature_c=data.get("shelly_temperature_c"),
        battery_temperature_c=data.get("battery_temperature_c"), average_power_w=data.get("average_power_w"),
        peak_power_w=data.get("peak_power_w"), average_voltage_v=data.get("average_voltage_v"),
        average_current_a=data.get("average_current_a"), user_stop_reason=str(data.get("user_stop_reason") or "none"),
        training_state=str(data.get("personal_ai_training_state") or "pending"),
        training_reason=data.get("personal_ai_training_reason"),
        telemetry_samples=[dict(item) for item in
                           (data.get("telemetry_samples") or data.get("telemetrySamples") or [])
                           if isinstance(item, dict)][-600:],
        hidden_at=_date(data.get("hidden_at")),
        safety_policy_version=str(data.get("safety_policy_version") or "v4-default"),
        stop_mode=str(data.get("stop_mode") or "timer"),
        model_wh_per_pct=_opt_float(data.get("model_wh_per_pct")),
        target_energy_wh=_opt_float(data.get("target_energy_wh")),
        soc_correction_pct=_opt_float(data.get("soc_correction_pct")) or 0.0,
        carried_offset_pct=_opt_float(data.get("carried_offset_pct")),
        idle_since=_date(data.get("idle_since")),
        unsafe_samples=int(data.get("unsafe_samples") or 0),
        soc_error=_opt_float(data.get("soc_error")),
        end_odo_km=_opt_float(data.get("end_odo_km")),
        gauge_trust_level=data.get("gauge_trust_level") or None,
        start_odo_km=_opt_float(data.get("start_odo_km")),
        start_soc_source=data.get("start_soc_source") or None,
        start_soc_age_min=_opt_float(data.get("start_soc_age_min")),
        link_lost_since=_date(data.get("link_lost_since")),
        link_gap_count=int(data.get("link_gap_count") or 0),
        link_gap_seconds=float(data.get("link_gap_seconds") or 0),
        link_alert_sent=bool(data.get("link_alert_sent")),
        last_link_error=data.get("last_link_error"),
        tail_since=_date(data.get("tail_since")),
        tail_entry_w=_opt_float(data.get("tail_entry_w")),
        full_detected_at=_date(data.get("full_detected_at")),
        end_soc_source=str(data.get("end_soc_source") or "estimate"),
        relay_on_at=_date(data.get("relay_on_at")),
        temperature_start_c=_opt_float(data.get("temperature_start_c")),
        shelly_temperature_max_c=_opt_float(data.get("shelly_temperature_max_c")),
        anomaly_state=dict(data.get("anomaly_state") or {}),
        anomaly_events=list(data.get("anomaly_events") or []),
        anomaly_report=data.get("anomaly_report") or None,
    )


def _aware(value: datetime) -> datetime:
    return value if value.tzinfo else value.replace(tzinfo=timezone.utc)


def _opt_float(value) -> float | None:
    try:
        number = float(value)
    except (TypeError, ValueError):
        return None
    return number if math.isfinite(number) else None


def _preview(data: dict) -> ChargePreview:
    """Read the durable preview form written by :meth:`save_preview`."""
    def value(snake: str, camel: str | None = None, default=None):
        return data.get(snake, data.get(camel or snake, default))

    return ChargePreview(
        preview_id=str(value("preview_id", "previewId")),
        vehicle_id=str(value("vehicle_id", "vehicleId")),
        current_soc=float(value("current_soc", "currentSoc")),
        target_soc=float(value("target_soc", "targetSoc")),
        predicted_minutes=int(value("predicted_minutes", "predictedMinutes")),
        predicted_duration_seconds=int(value("predicted_duration_seconds", "predictedDurationSeconds")),
        predicted_stop_at=_date(value("predicted_stop_at", "predictedStopAt")) or datetime.now(timezone.utc),
        model_source=str(value("model_source", "modelSource") or "unknown"),
        model_key=str(value("model_key", "modelKey") or "charging_time"),
        model_version=str(value("model_version", "modelVersion") or "unknown"),
        runtime_health=str(value("runtime_health", "runtimeHealth") or "unknown"),
        confidence=value("confidence"),
        warnings=list(value("warnings", default=[]) or []),
        fallback_reason=value("fallback_reason", "fallbackReason"),
        analyzed_at=_date(value("analyzed_at", "analyzedAt")) or datetime.now(timezone.utc),
        ai_charge_eligible=bool(value("ai_charge_eligible", "aiChargeEligible")),
        expires_at=_date(value("expires_at", "expiresAt")) or datetime.now(timezone.utc),
        eta_candidates=[EtaCandidate(
            source=str(item.get("source") or "unknown"),
            duration_seconds=int(item.get("durationSeconds") or item.get("duration_seconds") or 0),
            weight=float(item.get("weight") or 0),
            confidence=float(item.get("confidence") or 0),
            available=bool(item.get("available", True)),
            reason=item.get("reason"),
        ) for item in (value("eta_candidates", "etaCandidates", []) or []) if isinstance(item, dict)],
        fusion_reason=str(value("fusion_reason", "fusionReason") or "global_ai_only"),
        profile_version=value("profile_version", "profileVersion"),
        adapter_version=value("adapter_version", "adapterVersion"),
        capacity_confidence=value("capacity_confidence", "capacityConfidence"),
        efficiency_confidence=value("efficiency_confidence", "efficiencyConfidence"),
        effective_capacity_wh=value("effective_capacity_wh", "effectiveCapacityWh"),
        personalization_stage=str(value("personalization_stage", "personalizationStage") or "base"),
        guardrail_clamped=bool(value("guardrail_clamped", "guardrailClamped", False)),
        guardrail_warnings=list(value("guardrail_warnings", "guardrailWarnings", []) or []),
        stop_mode=str(value("stop_mode", "stopMode") or "timer"),
        estimate_low_seconds=value("estimate_low_seconds", "estimateLowSeconds"),
        estimate_high_seconds=value("estimate_high_seconds", "estimateHighSeconds"),
        wh_per_pct=_opt_float(value("wh_per_pct", "whPerPct")),
        soc_correction_pct=_opt_float(value("soc_correction_pct", "socCorrectionPct")) or 0.0,
        carried_offset_pct=_opt_float(value("carried_offset_pct", "carriedOffsetPct")),
        charge_power_w=_opt_float(value("charge_power_w", "chargePowerW")),
        power_source=value("power_source", "powerSource"),
        soc_mae=_opt_float(value("soc_mae", "socMae")),
        learned_samples=int(value("learned_samples", "learnedSamples", 0) or 0),
        device_timer_seconds=value("device_timer_seconds", "deviceTimerSeconds"),
        gauge_trust=(dict(value("gauge_trust", "gaugeTrust"))
                     if isinstance(value("gauge_trust", "gaugeTrust"), dict) else None),
        drift_margin_pct=_opt_float(value("drift_margin_pct", "driftMarginPct")) or 0.0,
        start_odo_km=_opt_float(value("start_odo_km", "startOdoKm")),
    )


def session_is_junk(session: ChargingSession) -> bool:
    """Runtime-session twin of ``history_quality.classify`` (Task 126)."""
    if session.state in NONTERMINAL_SESSION_STATES or session.actual_end_soc is not None:
        return False
    return float(session.energy_used_wh or 0) < history_quality.JUNK_MAX_ENERGY_WH


def _session_from_charge_log(data: dict, document_id: str, uid: str) -> ChargingSession:
    """Adapt a canonical ChargeLog/summary into the runtime session contract.

    Older restored logs may contain only the summary fields, while newer logs
    also embed ``smartChargingSession``. Prefer the embedded immutable session
    and fill missing values from the summary without inventing another vehicle.
    """
    embedded = data.get("smartChargingSession")
    if isinstance(embedded, dict):
        normalized = dict(embedded)
        normalized.setdefault("owner_uid", uid)
        normalized.setdefault("vehicle_id", data.get("vehicleId"))
        normalized.setdefault("session_id", data.get("sessionId") or document_id)
        # Older logs kept the user's reading and ODO only at the top level.
        if normalized.get("actual_end_soc") is None:
            normalized["actual_end_soc"] = history_quality.confirmed_end_soc(data)
        normalized.setdefault("end_odo_km", data.get("endOdoKm"))
        normalized.setdefault("gauge_trust_level", data.get("gaugeTrustLevel"))
        normalized.setdefault("start_odo_km", data.get("startOdoKm"))
        normalized.setdefault("start_soc_source", data.get("startSocSource"))
        normalized.setdefault("start_soc_age_min", data.get("startSocAgeMin"))
        # Older embedded sessions carry naive local times and, after a later
        # rewrite, 0 Wh while the summary kept the measured energy.
        start_time, end_time = _date(data.get("startTime")), _date(data.get("endTime"))
        embedded_created = _date(normalized.get("created_at"))
        if start_time is not None and start_time.tzinfo and (
                embedded_created is None or embedded_created.tzinfo is None):
            normalized["created_at"] = start_time
            normalized["started_at"] = start_time
            if end_time is not None and end_time.tzinfo:
                normalized["stopped_at"] = end_time
        summary_energy = history_quality.energy_wh(data)
        if summary_energy and not _opt_float(normalized.get("energy_used_wh")):
            normalized["energy_used_wh"] = summary_energy
        try:
            return _session(normalized)
        except (KeyError, TypeError, ValueError):
            pass
    now = datetime.now(timezone.utc)
    created = _date(data.get("startTime")) or _date(data.get("createdAt")) or now
    updated = _date(data.get("updatedAt")) or _date(data.get("actualStopAt")) or created
    stopped = _date(data.get("actualStopAt")) or _date(data.get("endTime"))
    target = float(data.get("targetBatteryPercent") or data.get("targetSoc") or data.get("startBatteryPercent") or 0)
    start = float(data.get("startBatteryPercent") or data.get("startSoc") or 0)
    duration_seconds = int(data.get("predictedDurationSeconds") or
                           round(float(data.get("finalEtaMinutes") or data.get("predictedMinutes") or 1) * 60))
    duration_seconds = max(1, duration_seconds)
    state_value = str(data.get("sessionState") or data.get("status") or "completed")
    if state_value == "terminal":
        state_value = "completed"
    if state_value not in (*NONTERMINAL_SESSION_STATES, "completed", "cancelled", "interrupted", "failed"):
        state_value = "completed" if stopped else "active"
    planned = _date(data.get("plannedStopAt")) or created + timedelta(seconds=duration_seconds)
    absolute = created + timedelta(hours=10)
    return ChargingSession(
        session_id=str(data.get("sessionId") or document_id),
        device_id=str(data.get("shellyDeviceId") or data.get("deviceId") or "unknown"),
        vehicle_id=str(data.get("vehicleId") or ""), state=state_value,
        start_soc=start, target_soc=target,
        predicted_minutes=max(1, int(round(duration_seconds / 60))),
        predicted_duration_seconds=duration_seconds,
        prediction_source=str(data.get("predictionSource") or "unknown"),
        prediction_confidence=data.get("predictionConfidence"),
        created_at=created, updated_at=updated,
        ai_stop_at=planned, effective_stop_at=planned,
        absolute_safety_stop_at=absolute,
        idempotency_key=f"legacy-log-{data.get('sessionId') or document_id}",
        strategy=str(data.get("strategy") or "ai_target"),
        model_key=str(data.get("modelKey") or "charging_time"),
        model_version=str(data.get("modelVersion") or "unknown"),
        runtime_health=str(data.get("runtimeHealth") or "unknown"),
        prediction_warnings=list(data.get("predictionWarnings") or []),
        fallback_reason=data.get("fallbackReason"),
        prediction_analyzed_at=_date(data.get("predictionAnalyzedAt")),
        estimated_soc=data.get("estimatedEndSoc"),
        baseline_energy_wh=None,
        energy_used_wh=float(data.get("gridEnergyWh") or data.get("energyWh") or 0),
        energy_quality=str(data.get("energyQuality") or "partial"),
        relay_verified=bool(data.get("relayVerified") or data.get("relay_verified")),
        timer_verified=bool(data.get("timerVerified") or data.get("timer_verified")),
        transport=str(data.get("controlTransport") or data.get("transport") or "shelly_cloud"),
        stopped_at=stopped, stop_reason=data.get("stopReason"),
        version=int(data.get("version") or 1),
        eta_candidates=[EtaCandidate(
            source=str(item.get("source") or "unknown"),
            duration_seconds=int(item.get("durationSeconds") or item.get("duration_seconds") or 0),
            weight=float(item.get("weight") or 0), confidence=float(item.get("confidence") or 0),
            available=bool(item.get("available", True)), reason=item.get("reason"),
        ) for item in (data.get("etaCandidates") or []) if isinstance(item, dict)],
        fusion_reason=str(data.get("etaFusionReason") or "global_ai_only"),
        profile_version=data.get("personalProfileVersion"),
        adapter_version=data.get("personalAdapterVersion"),
        actual_end_soc=history_quality.confirmed_end_soc(data),
        stop_mode=str(data.get("stopMode") or "timer"),
        target_energy_wh=_opt_float(data.get("targetEnergyWh")),
        model_wh_per_pct=_opt_float(data.get("modelWhPerPct")),
        soc_correction_pct=_opt_float(data.get("socCorrectionPct")) or 0.0,
        carried_offset_pct=_opt_float(data.get("carriedOffsetPct")),
        soc_error=_opt_float(data.get("socError")),
        end_odo_km=_opt_float(data.get("endOdoKm")),
        gauge_trust_level=data.get("gaugeTrustLevel") or None,
        start_odo_km=_opt_float(data.get("startOdoKm")),
        start_soc_source=data.get("startSocSource") or None,
        start_soc_age_min=_opt_float(data.get("startSocAgeMin")),
        training_eligible=bool(data.get("trainingEligible")),
        telemetry_coverage=float(data.get("telemetryCoverage") or 0),
        owner_uid=uid,
        personalization_stage=str(data.get("personalizationStage") or "base"),
        base_ai_minutes=data.get("baseAiMinutes"), physics_minutes=data.get("physicsMinutes"),
        personal_minutes=data.get("personalMinutes"), final_minutes=data.get("finalEtaMinutes"),
        fusion_weights=dict(data.get("fusionWeights") or {}),
        effective_capacity_wh=data.get("effectiveCapacityWh"), nominal_capacity_wh=data.get("nominalCapacityWh"),
        state_of_health=data.get("stateOfHealth"), shelly_temperature_c=data.get("shellyTemperatureC"),
        shelly_temperature_max_c=data.get("shellyTemperatureMaxC"),
        average_power_w=data.get("averagePowerW"), peak_power_w=data.get("peakPowerW"),
        average_voltage_v=data.get("averageVoltageV"), average_current_a=data.get("averageCurrentA"),
        user_stop_reason=str(data.get("userStopReason") or "none"),
        training_state=str(data.get("personalAiTrainingState") or "pending"),
        training_reason=data.get("personalAiTrainingReason"), hidden_at=_date(data.get("hiddenByUserAt")),
        safety_policy_version=str(data.get("safetyPolicyVersion") or "v4-default"),
    )


def _profile(uid: str, vehicle_id: str, data: dict) -> PersonalChargingProfile:
    correction = data.get("correction") if isinstance(data.get("correction"), dict) else {}
    quality = data.get("quality") if isinstance(data.get("quality"), dict) else {}
    return PersonalChargingProfile(
        owner_uid=uid, vehicle_id=vehicle_id,
        # QA 170 R-47: Giám sát sạc settings and the charge reference share this
        # document, so it can exist without the field; missing means on, like a
        # vehicle with no document at all (service.set_learning_consent default).
        consent_enabled=data.get("consentEnabled") is not False,
        auto_train=data.get("autoTrain") is not False,
        valid_sessions=int(data.get("validSessions") or 0),
        power_sessions=int(data.get("powerSessions") or 0),
        eta_bias_ratio=float(data.get("etaBiasRatio") or 0),
        median_power_w=(float(data["medianPowerW"]) if data.get("medianPowerW") is not None else None),
        efficiency=float(data.get("efficiency") or 0.90),
        usable_capacity_wh=(float(data["usableCapacityWh"]) if data.get("usableCapacityWh") is not None else None),
        validation_mape=(float(data["validationMape"]) if data.get("validationMape") is not None else None),
        adapter_version=str(data.get("adapterVersion") or "personal-v0"),
        active=bool(data.get("active")),
        profile_version=int(data.get("profileVersion") or 0),
        base_model_version=str(data.get("baseModelVersion") or "unknown"),
        training_segments=int(data.get("trainingSegments") or 0),
        nominal_capacity_wh=(float(data["nominalCapacityWh"]) if data.get("nominalCapacityWh") is not None else None),
        estimated_effective_capacity_wh=(float(data["estimatedEffectiveCapacityWh"]) if data.get("estimatedEffectiveCapacityWh") is not None else None),
        capacity_confidence=float(data.get("capacityConfidence") or 0),
        state_of_health=(float(data["stateOfHealth"]) if data.get("stateOfHealth") is not None else None),
        global_time_scale=float(correction.get("globalTimeScale") or 1),
        global_time_bias_minutes=float(correction.get("globalTimeBiasMinutes") or 0),
        power_scale=float(correction.get("powerScale") or 1),
        soc_bands=dict(data.get("socBands") or {}),
        quality_confidence=float(quality.get("confidence") or 0),
        last_training_error=quality.get("lastTrainingError"),
        last_trained_at=_date(data.get("lastTrainedAt")),
        updated_at=_date(data.get("updatedAt")) or datetime.now(timezone.utc),
        learned=dict(data.get("learned") or {}),
        consent_source=str(data.get("consentSource") or "user"),
        trip_model=dict(data.get("tripModel") or {}),
        trip_trained_ids=[str(item) for item in (data.get("tripTrainedIds") or [])],
        training_reports=dict(data.get("trainingReports") or {}),
    )


def _first_existing(db, *refs):
    """The first of ``refs`` that exists, read in one round trip.

    QA 170 R-04: a vehicle without a learning profile read the current path,
    then the V2 path, one after the other (about 1 s each from Azure East
    Asia). ``get_all`` asks for both at once; a store without it (tests,
    fakes) reads them in order as before."""
    get_all = getattr(db, "get_all", None)
    if get_all is None:
        for ref in refs:
            snapshot = ref.get()
            if snapshot.exists:
                return snapshot
        return None
    found = {}
    for snapshot in get_all(list(refs)):
        if snapshot.exists:
            found[snapshot.reference.path] = snapshot
    for ref in refs:
        if ref.path in found:
            return found[ref.path]
    return None


def _profile_id(uid: str, vehicle_id: str) -> str:
    return hashlib.sha256(f"{uid}:{vehicle_id}".encode("utf-8")).hexdigest()


def _invalidates_shelly_docs(method):
    def wrapper(self, uid, *args, **kwargs):
        try:
            return method(self, uid, *args, **kwargs)
        finally:
            self._invalidate_shelly_docs(uid)
    wrapper.__name__ = method.__name__
    wrapper.__doc__ = method.__doc__
    return wrapper


# Every method that writes users/{uid}/shellyDevices drops the cached snapshot.
for _name in ("save_binding", "revoke_binding",
              "enroll_connection_code", "migrate_legacy_profile_secrets", "save_synced_profile",
              "verify_synced_profile", "revoke_synced_profile"):
    setattr(SmartChargeRepository, _name, _invalidates_shelly_docs(getattr(SmartChargeRepository, _name)))
