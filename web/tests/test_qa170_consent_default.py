"""QA 170 R-47: saving Giám sát sạc settings (or the first charge reference)
created the AI profile document without ``consentEnabled``, which then read as
"learning off" and silently stopped AI cá nhân and Sức khỏe pin for new users.

The fake store merges like Firestore ``set(merge=True)``; the in-memory
repository keeps these in separate dicts and never showed the bug."""
from shelly.repositories import SmartChargeRepository


class _Snapshot:
    def __init__(self, data):
        self._data = data
        self.exists = data is not None

    def to_dict(self):
        return dict(self._data or {})


class _Doc:
    def __init__(self, store, key):
        self.store, self.key = store, key

    def get(self):
        return _Snapshot(self.store.get(self.key))

    def set(self, data, merge=False):
        base = dict(self.store.get(self.key) or {}) if merge else {}
        base.update(data)
        self.store[self.key] = base

    def delete(self):
        self.store.pop(self.key, None)

    def collection(self, name):
        return _Collection(self.store, f"{self.key}/{name}")


class _Collection:
    def __init__(self, store, path):
        self.store, self.path = store, path

    def document(self, doc_id):
        return _Doc(self.store, f"{self.path}/{doc_id}")

    def where(self, *_args):
        return self

    def stream(self):
        return iter(())


class _Db:
    def __init__(self):
        self.store = {}

    def collection(self, name):
        return _Collection(self.store, name)


def _repo():
    return SmartChargeRepository(firestore_db=_Db())


def test_monitor_settings_alone_keep_learning_on():
    repo = _repo()
    repo.save_charge_monitor("u", "v", {"warnings": True, "sensitivity": "high"})
    profile = repo.get_personal_profile("u", "v")
    assert profile is not None and profile.consent_enabled is True


def test_first_charge_reference_keeps_learning_on():
    repo = _repo()
    repo.save_charge_reference("u", "v", {"values": {"powerW": 448}})
    assert repo.get_personal_profile("u", "v").consent_enabled is True


def test_an_owner_who_turned_learning_off_stays_off():
    repo = _repo()
    repo.save_charge_monitor("u", "v", {"warnings": True})
    db = repo.db
    db.collection("AiVehicleProfiles").document(
        next(k.split("/")[1] for k in db.store if k.startswith("AiVehicleProfiles/"))
    ).set({"consentEnabled": False}, merge=True)
    repo._personal_profiles.clear()
    assert repo.get_personal_profile("u", "v").consent_enabled is False


def test_erasing_ai_data_keeps_the_owners_warning_settings():
    """QA 170 R-48: erase drops the learned data, not the owner's choices."""
    repo = _repo()
    repo.save_charge_monitor("u", "v", {"warnings": False, "sensitivity": "low"})
    repo.save_charge_reference("u", "v", {"values": {"powerW": 448}})
    repo.delete_personal_profile("u", "v")
    repo._charge_monitors.clear()
    assert repo.get_charge_monitor("u", "v") == {"warnings": False, "sensitivity": "low"}
    assert repo.get_charge_reference("u", "v") is None
    assert repo.get_personal_profile("u", "v").consent_enabled is True
