from __future__ import annotations

import os
import secrets
import threading
import sys
import time
import uuid
import math
from copy import deepcopy
from datetime import datetime, timedelta, timezone

from .models import (
    ChargePreview,
    ChargingSession,
    DeviceBinding,
    EtaCandidate,
    PersonalChargingProfile,
    SmartChargeSafetyEvent,
    SmartChargeSafetyPolicy,
    NONTERMINAL_SESSION_STATES,
    utcnow,
)
from .providers import ProviderError
from . import charge_ai, charge_anomaly, charge_model
from .charging_fusion import fuse_charging_eta
from .personalization import evaluate_training, update_profile
from .personal_model_registry import PersonalModelRegistry
from .learning import VehicleLearningMixin, start_reading_provenance
from .night import NIGHT_STRATEGY, NightChargingMixin, night_violation


class SmartChargeError(RuntimeError):
    def __init__(self, code: str, message: str, status: int = 400, retryable: bool = False):
        super().__init__(message)
        self.code = code
        self.message = message
        self.status = status
        self.retryable = retryable


IDLE_STATUS_CACHE_SECONDS = 10
# Reads that verify an ON command before giving up on the plug. The reads come
# about 1-2.4 s apart, so four of them cover only about 5 s: a real timed start
# (15:36 UTC, 30/11/2026) was declared `timerNotArmed` after four reads that
# all showed the relay off, and a retry minutes later worked. Whether Cloud
# status lagged or the plug never switched is not known; ten reads cover about
# 15 s, as the target start already did.
ON_READBACK_ATTEMPTS = 10
# A failed *read* with these codes says nothing about the relay: the shared
# Cloud slot was busy or rate limited. Marking the session unknown made the
# next reconcile run recovery_off and cut a healthy charge (Task108).
TRANSIENT_READ_CODES = frozenset({"cloudQueueBusy", "cloudRateLimited", "cloudRateLimiterUnavailable"})
# Task 122: OFF was accepted but Cloud status has not shown it yet. The
# session stays "stopping" with the user's reason; reconcile finishes it as a
# manual stop instead of sending a second OFF / recording recovery_off.
OFF_PENDING_READBACK = "offPendingReadback"
OFF_READBACK_GRACE_SECONDS = 25
# An ON command (claim → set → readback) is in flight for at most ~20 s; a
# status poll must not finalize that session from a pre-ON relay reading.
COMMAND_IN_FLIGHT_GRACE_SECONDS = 60
MEMBERSHIP_CACHE_SECONDS = 60
# A relay seen OFF this close to (or after) the planned stop is a normal
# timer completion; earlier than that it was switched off before the plan.
PLANNED_STOP_TOLERANCE_SECONDS = 20


def _minute_keys(status) -> dict:
    """QA 167: per-minute energy (Wh), its device minute and the plug's flags."""
    keys = {}
    if getattr(status, "energy_minute_wh", None) is not None and getattr(status, "minute_ts", None) is not None:
        keys["bm"] = round(float(status.energy_minute_wh), 3)
        keys["mts"] = int(status.minute_ts)
    if getattr(status, "errors", None):
        keys["err"] = list(status.errors)
    return keys


VN_TZ = timezone(timedelta(hours=7))  # quiet hours are the owner's local time


def anomaly_warnings_enabled() -> bool:
    """QA 167: warnings go out only after the owner reviewed the shadow run
    and set CHARGE_ANOMALY_WARNINGS (API and worker); alarms always act."""
    return os.environ.get("CHARGE_ANOMALY_WARNINGS", "").strip().lower() in {"1", "on", "true", "yes"}
# QA 140 (charge by clock time): a phone clock this far from the server's is
# corrected with the request's clientTime; closer, the network delay would
# only add error.
CLIENT_CLOCK_SKEW_SECONDS = 5
# The shortest end time accepted while charging; sooner, Dừng sạc is the tool.
MIN_STOP_AT_LEAD_SECONDS = 60
# Owners read end times on Vietnam time (UTC+7, no daylight saving).
VN_TZ = timezone(timedelta(hours=7))


def _vn_clock(instant: datetime) -> str:
    return instant.astimezone(VN_TZ).strftime("%H:%M")
# Target charging (Task 126): energy delivered during this lead (worker poll
# half-interval + Cloud OFF latency) counts as already delivered, so the
# outlet switches off within a fraction of 1 % of the target.
TARGET_LEAD_SECONDS = 20
# Owner's choice (13/11/2026): one charge runs at most 7 hours, timed or to a
# target (the Shelly ceiling of a target charge included). It was 10 hours.
SESSION_MAX_MINUTES = charge_model.SESSION_MAX_MINUTES
TIMED_MAX_MINUTES = SESSION_MAX_MINUTES
GAUGE_SETTLE_MIN_WH = 30.0  # the same line as a junk session (history_quality)
# Ride-through (Task 126): a failed READ while a verified charge runs is a
# connection gap, not an unknown relay. The Shelly keeps its own ceiling timer,
# so the charge stays bounded; cutting it on reconnect (old recovery_off) lost
# real charges after Wi-Fi/Cloud blips. Identity/auth errors still escalate.
LINK_RIDE_THROUGH_CODES = TRANSIENT_READ_CODES | frozenset(
    {"deviceOffline", "providerRejected", "malformedProviderResponse", "cloudQueueBusy"})
LINK_ALERT_SECONDS = 300
# QA 140: every minute (was 2), so the closed-app notification stays live.
PROGRESS_PUSH_SECONDS = 60
CONFIRMATION_WINDOW_DAYS = 7


class _StageTimer:
    """Milliseconds per command stage, recorded in the audit (Task 123)."""

    def __init__(self):
        self._start = self._last = time.perf_counter()
        self._marks: dict[str, int] = {}

    def mark(self, name: str) -> None:
        now = time.perf_counter()
        self._marks[name] = int((now - self._last) * 1000)
        self._last = now

    def result(self) -> dict:
        return {**self._marks, "total": int((self._last - self._start) * 1000)}


def _parallel(jobs: dict) -> dict:
    from concurrent.futures import ThreadPoolExecutor
    with ThreadPoolExecutor(max_workers=len(jobs)) as pool:
        return {name: pool.submit(job) for name, job in jobs.items()}
CAPABILITIES_CACHE_SECONDS = 30


class SmartChargeService(VehicleLearningMixin, NightChargingMixin):
    def __init__(self, repository, provider, predictor, sleeper=time.sleep, clock=utcnow,
                 model_registry=None, push_notifier=None, progress_notifier=None):
        self.repository = repository
        self.provider = provider
        self.predictor = predictor
        self.sleep = sleeper
        self.clock = clock
        self.model_registry = model_registry or PersonalModelRegistry(
            getattr(repository, "db", None)
        )
        # The ten-hour limit is a hard safety boundary, not merely a default.
        # Clamp deployment configuration so an accidental environment value
        # can never permit a longer device timer or deadline.
        try:
            configured_max = int(os.environ.get("SMART_CHARGE_MAX_MINUTES", str(SESSION_MAX_MINUTES)))
        except (TypeError, ValueError):
            configured_max = SESSION_MAX_MINUTES
        self.max_minutes = max(1, min(configured_max, SESSION_MAX_MINUTES))
        self.safety_policy = SmartChargeSafetyPolicy()
        self._unsafe_samples: dict[tuple[str, str], int] = {}
        self._last_telemetry_at: dict[str, datetime] = {}
        self._last_checkpoint_at: dict[str, datetime] = {}
        self._membership_cache: dict[tuple[str, str], tuple[datetime, bool]] = {}
        self.push_notifier = push_notifier
        # Task 126: worker-only "charging now" progress pushes (app closed).
        self.progress_notifier = progress_notifier
        self._last_progress_push: dict[str, datetime] = {}
        # QA 135: Pinova Premium gates (billing.EntitlementService); None in
        # tests and local tools means everything is allowed.
        self.entitlements = None

    def require_feature(self, uid: str, feature: str) -> None:
        """Premium gate for something *new* (never for Stop or safety)."""
        if self.entitlements is None or self.entitlements.allows(uid, feature):
            return
        from billing.features import required_tier
        tier = required_tier(feature)
        raise SmartChargeError(
            "premiumRequired",
            f"Tính năng này cần gói {'Ultra' if tier == 'ultra' else 'Pro'}.",
            403,
        )

    def _code_refresh_required(self, uid: str, device_id: str) -> bool:
        """Display hint for /live: cached 60 s (two Firestore reads per poll
        before Task 125); a legacy binding without membership is not an error."""
        key = (uid, device_id)
        now = self.clock()
        cached = self._membership_cache.get(key)
        if cached and (now - cached[0]).total_seconds() < MEMBERSHIP_CACHE_SECONDS:
            return cached[1]
        try:
            value = bool(self.repository.device_membership(uid, device_id).get("codeRefreshRequired"))
        except Exception:
            return cached[1] if cached else False
        self._membership_cache[key] = (now, value)
        return value

    def _emit_state_push(self, uid, session):
        """Background data-only push after a verified ON (Task 123): other
        phones of the account refresh at once instead of at the next poll."""
        notifier = self.push_notifier
        if not notifier:
            return
        kwargs = dict(session_id=session.session_id, vehicle_id=getattr(session, "vehicle_id", None),
                      state=session.state, silent=True)

        def deliver():
            try:
                notifier(uid, **kwargs)
            except TypeError:
                pass  # notifier without silent support (worker/tests)
            except Exception:
                pass  # a hint only; polling still converges

        threading.Thread(target=deliver, name="smart-charge-state-push", daemon=True).start()

    def _emit_push(self, uid, session):
        if self.push_notifier and session.state in {'completed', 'cancelled', 'interrupted', 'failed'}:
            notifier = self.push_notifier
            kwargs = dict(
                session_id=session.session_id,
                vehicle_id=getattr(session, 'vehicle_id', None),
                state=session.state,
                target_percent=getattr(session, 'target_soc', None),
            )
            # Task 126: why it ended + the estimate, for the right text and
            # the "type the real %" prompt.
            extra = dict(
                stop_reason=session.stop_reason,
                estimated_soc=session.estimated_soc,
                energy_wh=session.energy_used_wh,
                # 29/11/2026: "11% → 100% · 2.14 kWh · 5 giờ 30 phút".
                start_soc=session.start_soc,
                duration_seconds=(
                    ((session.stopped_at or session.updated_at) - session.created_at).total_seconds()
                    if session.created_at else None),
            )

            def deliver():
                try:
                    try:
                        notifier(uid, **kwargs, **extra)
                    except TypeError:
                        notifier(uid, **kwargs)  # notifiers without the extras
                except Exception:
                    # Notification delivery must never roll back durable charging state.
                    pass

            # Task 123: FCM token reads + send (~1 s) ran before the OFF
            # response. The session is already durable; deliver in background.
            threading.Thread(target=deliver, name="smart-charge-push", daemon=True).start()

    def invalidate_capabilities(self) -> None:
        self.__dict__["_capabilities_cache"] = {}

    def capabilities(self, uid: str, vehicle_id: str | None = None, *, max_age_seconds: float = 0,
                     verify_live: bool = True) -> dict:
        """Display readiness. Polling may reuse a result for ``max_age_seconds``;
        every mutating request clears the cache and ON re-verifies live anyway."""
        cache = self.__dict__.setdefault("_capabilities_cache", {})
        key = (uid, vehicle_id, verify_live)
        if max_age_seconds > 0:
            cached = cache.get(key)
            if cached and time.monotonic() - cached[0] <= max_age_seconds:
                return dict(cached[1])
        value = self._capabilities_uncached(uid, vehicle_id, verify_live=verify_live)
        cache[key] = (time.monotonic(), dict(value))
        return value

    def _capabilities_uncached(self, uid: str, vehicle_id: str | None = None, *,
                               verify_live: bool = True) -> dict:
        binding = self.binding(uid, vehicle_id)
        status = bool(getattr(self.provider, "supports_status", False))
        manual_off = bool(getattr(self.provider, "supports_manual_off", False))
        manual_on = bool(getattr(self.provider, "supports_manual_on", False))
        timer = bool(getattr(self.provider, "supports_device_timer", False))
        power = bool(binding and binding.power_meter_verified)
        safe_boot = bool(binding and binding.safe_boot_verified)
        no_load = bool(binding and binding.no_load_test_verified)
        staging_disabled = os.environ.get("AZURE_STAGING_HARDWARE_DISABLED", "0") == "1"
        blocked_code = "STAGING_HARDWARE_DISABLED" if staging_disabled else None
        cached_ready = getattr(self.repository, "worker_health_ready_cached", None)
        worker_ready = (cached_ready(self.clock()) if cached_ready else
                        self.repository.worker_health_ready(self.clock()))
        if binding and not staging_disabled:
            try:
                shared_session = self.repository.shared_device_session(uid, binding.device_id)
                if shared_session and shared_session.state in NONTERMINAL_SESSION_STATES:
                    blocked_code = (
                        "relayUnverified" if shared_session.state in {"unknown", "stopping", "onUnverified"}
                        else "activeSessionConflict"
                    )
            except (PermissionError, RuntimeError):
                blocked_code = "deviceCoordinationUnavailable"
        if blocked_code is None and not worker_ready:
            blocked_code = "workerUnavailable"
        if blocked_code is None and binding and power and safe_boot and no_load and verify_live:
            verifier = getattr(self.provider, "verify_control_readiness", None)
            if verifier is None:
                blocked_code = "safetyVerificationRequired"
            else:
                try:
                    verifier(binding)
                except ProviderError as error:
                    blocked_code = error.code
        can_start = not staging_disabled and blocked_code is None
        if blocked_code and binding:
            # Sanitized diagnostics (Task108): code only, no ids or credentials.
            print(f"[smart-charge] capabilities blocked code={blocked_code} "
                  f"power={power} safeBoot={safe_boot} noLoad={no_load} worker={worker_ready}", flush=True)
        return {
            "canReadStatus": status,
            "canManualOn": manual_on and timer and can_start,
            "canManualOff": manual_off,
            "supportsDeviceTimer": timer,
            "canReadPower": power,
            "canConfigureSafeBoot": False,
            "cloudAvailable": binding is not None and status,
            "lanAvailable": False,
            "safeBootVerified": safe_boot,
            "noLoadTestVerified": no_load,
            "readyForControl": bool(
                can_start and binding and status and manual_off and manual_on and timer and power and safe_boot and no_load
            ),
            "controlBlockedCode": blocked_code,
            "workerReady": worker_ready,
            "provider": self.provider.name,
        }

    def binding(self, uid: str, vehicle_id: str | None = None) -> DeviceBinding | None:
        # Migrate the unambiguous V3 single-device shape before resolving a
        # vehicle-scoped request. Ambiguous accounts remain unbound.
        self.repository.migrate_single_vehicle_binding(uid)
        binding = self.repository.get_binding(uid, vehicle_id)
        if binding is None and self.provider.name == "legacy":
            device_id = os.environ.get("SHELLY_LEGACY_DEVICE_ID", "").strip()
            if device_id:
                binding = DeviceBinding(
                    device_id=device_id,
                    display_name=os.environ.get("SHELLY_LEGACY_DEVICE_NAME", "Shelly sạc xe"),
                    model="S3PL-00112EU",
                    generation=3,
                    provider="legacy",
                    online=True,
                    power_meter_verified=True,
                )
                self.repository.save_binding(uid, binding)
        return binding

    def create_preview(self, uid: str, payload: dict) -> ChargePreview:
        vehicle_id = str(payload.get("vehicleId") or "").strip()
        current = float(payload.get("currentSoc", -1))
        target = float(payload.get("targetSoc", -1))
        if not vehicle_id:
            raise SmartChargeError("invalidPreview", "Thiếu vehicleId")
        vehicle = self._owned_vehicle(uid, vehicle_id)
        if not 0 <= current < target <= 100:
            raise SmartChargeError("invalidSoc", "Target SOC phải lớn hơn SOC hiện tại và không quá 100%")
        trusted_payload = self._prediction_payload(payload, vehicle)
        if not _optional_float(trusted_payload.get("estimatedCapacityWh")):
            raise SmartChargeError(
                "capacityUnavailable",
                "Xe chưa có dung lượng pin đã được xác minh; hãy cập nhật catalog hoặc dùng Sạc theo giờ.",
                409,
            )
        if self.predictor is None:
            preview = self._charge_model_preview(uid, vehicle_id, trusted_payload, current, target)
            preview.start_odo_km = (_start_odo(payload.get("currentOdoKm"))
                                    or self._recent_odo(uid, vehicle_id, self.clock()))
            self.repository.save_preview(uid, preview)
            self.repository.append_audit(uid, "preview_created", preview_id=preview.preview_id)
            return preview
        result = self.predictor(trusted_payload)
        global_seconds = int(round(float(
            result.get("predictedDurationSeconds")
            or float(result.get("predictedMinutes") or 0) * 60
        )))
        profile = self.repository.get_personal_profile(uid, vehicle_id)
        model_version = str(result.get("modelVersion") or "unknown")
        if profile and profile.consent_enabled and profile.base_model_version != model_version:
            if profile.base_model_version != "unknown":
                profile.quality_confidence *= 0.70
            profile.base_model_version = model_version
            profile.updated_at = self.clock()
            self.repository.save_personal_profile(profile)
        fusion = fuse_charging_eta(trusted_payload, result, global_seconds, profile)
        candidates = fusion.candidates
        seconds = fusion.duration_seconds
        if seconds <= 0 or seconds > self.max_minutes * 60:
            raise SmartChargeError("unsafeDuration", "Thời gian sạc dự kiến phải lớn hơn 0 và không vượt quá 7 giờ")
        minutes = int(round(seconds / 60))
        if minutes <= 0:
            raise SmartChargeError("unsafeDuration", "Thời gian sạc dự kiến phải lớn hơn 0 và không vượt quá 7 giờ")
        now = self.clock()
        source = str(result.get("modelSource") or "physics_fallback")
        runtime_health = str(result.get("runtimeHealth") or ("loaded" if source == "ai_model" else "fallback"))
        eligible = bool(result.get("aiChargeEligible", source == "ai_model" and runtime_health == "loaded"))
        preview = ChargePreview(
            preview_id=secrets.token_urlsafe(24),
            vehicle_id=vehicle_id,
            current_soc=current,
            target_soc=target,
            predicted_minutes=minutes,
            predicted_duration_seconds=seconds,
            predicted_stop_at=now + timedelta(seconds=seconds),
            model_source=source,
            model_key=str(result.get("modelKey") or "charging_time"),
            model_version=model_version,
            runtime_health=runtime_health,
            confidence=float(result["confidence"]) if result.get("confidence") is not None else None,
            warnings=[str(item) for item in result.get("warnings", [])],
            fallback_reason=(str(result["fallbackReason"]) if result.get("fallbackReason") else None),
            analyzed_at=_datetime(result.get("analyzedAt")) or now,
            ai_charge_eligible=eligible,
            expires_at=now + timedelta(minutes=10),
            eta_candidates=candidates,
            fusion_reason=fusion.reason,
            profile_version=(f"profile-v{profile.profile_version}" if profile and profile.consent_enabled else None),
            adapter_version=(profile.adapter_version if profile and profile.active else None),
            capacity_confidence=_optional_float(payload.get("capacityConfidence")),
            efficiency_confidence=_optional_float(payload.get("efficiencyConfidence")),
            effective_capacity_wh=fusion.effective_capacity_wh,
            personalization_stage=fusion.stage,
            guardrail_clamped=fusion.clamped,
            guardrail_warnings=list(fusion.warnings),
        )
        self.repository.save_preview(uid, preview)
        self.repository.append_audit(uid, "preview_created", preview_id=preview.preview_id)
        return preview

    def estimate_charge(self, uid: str, vehicle_id: str, current: float, target: float,
                        history_power_w: float | None = None) -> dict:
        """Read-only charge estimate for BatteryBot (Task 126): same model as
        the preview, nothing stored, no permission to switch ON."""
        vehicle = self._owned_vehicle(uid, vehicle_id)
        if not 0 <= current < target <= 100:
            raise SmartChargeError("invalidSoc", "Mức muốn sạc phải cao hơn pin hiện tại và tối đa 100%")
        payload = self._prediction_payload({"historyPowerW": history_power_w}, vehicle)
        preview = self._charge_model_preview(uid, vehicle_id, payload, current, target)
        return {
            "fromSoc": current, "toSoc": target,
            "minutes": preview.predicted_minutes,
            "lowMinutes": round((preview.estimate_low_seconds or 0) / 60),
            "highMinutes": round((preview.estimate_high_seconds or 0) / 60),
            "powerW": preview.charge_power_w, "powerSource": preview.power_source,
            "whPerPct": preview.wh_per_pct, "learnedSamples": preview.learned_samples,
            "socMae": preview.soc_mae, "source": preview.model_source,
            "safetyCeilingMinutes": round((preview.device_timer_seconds or 0) / 60),
        }

    def learned_profile(self, uid: str, vehicle_id: str) -> charge_model.LearnedProfile | None:
        """Learned charge values; ``None`` when the owner turned learning off."""
        profile = self.repository.get_personal_profile(uid, vehicle_id)
        if profile is not None and not profile.consent_enabled:
            return None
        return charge_model.LearnedProfile.from_dict(profile.learned if profile else None)

    def _charge_model_preview(self, uid: str, vehicle_id: str, payload: dict,
                              current: float, target: float) -> ChargePreview:
        """Task 126 preview: one physics model + what this vehicle taught it."""
        learned = self.learned_profile(uid, vehicle_id)
        params = charge_model.params_for(
            capacity_wh=_optional_float(payload.get("estimatedCapacityWh")),
            soh_pct=_optional_float(payload.get("stateOfHealth")),
            learned=learned,
            live_power_w=_optional_float(payload.get("livePowerW")),
            spec_power_w=_optional_float(payload.get("historyPowerW")),
        )
        if params is None:
            raise SmartChargeError("capacityUnavailable",
                                   "Xe chưa có dung lượng pin đã được xác minh.", 409)
        # QA 147: only what the owner's training selected; 0 for most vehicles.
        # QA 148: the layers come with the plan that can train.
        layers_allowed = (learned is not None and learned.layer != "base"
                          and (self.entitlements is None
                               or self.entitlements.allows(uid, "learning_train")))
        correction = (charge_ai.correction(learned, current, target, self.clock())
                      if layers_allowed else 0.0)
        # QA 157/158: the further the gauge is from its last full charge, the
        # more it may have drifted: charge a little more (the owner prefers too
        # much to too little). A negative correction asks for more energy.
        trust = self._gauge_trust(uid, vehicle_id, learned)
        margin = charge_ai.drift_margin(learned, current, target, trust)
        correction = round(correction - margin, 2)
        estimate = charge_model.estimate(params, max(0.0, current + correction), target)
        seconds = estimate.seconds
        if seconds <= 0 or seconds > self.max_minutes * 60:
            raise SmartChargeError("unsafeDuration",
                                   "Thời gian sạc dự kiến vượt giới hạn 7 giờ của một phiên. Hãy chọn mục tiêu thấp hơn.")
        device_timer = charge_model.ceiling_seconds(seconds, self.max_minutes)
        samples = params.samples
        stage = "personalized" if samples >= 3 else ("calibrating" if samples >= 1 else "base")
        if params.soc_mae is not None and samples >= 2:
            confidence = max(50.0, min(95.0, 95.0 - params.soc_mae * 5))
        else:
            confidence = 60.0
        warnings = []
        if params.power_source == "default":
            warnings.append("Chưa đo được công suất sạc của xe; thời gian là ước tính thô cho tới lần sạc đầu.")
        if params.source == "vehicle":
            warnings.append("Chưa có lần sạc nào được xác nhận %; nhập % trên đồng hồ xe sau khi sạc để tăng độ chính xác.")
        now = self.clock()
        version = learned.version if learned else 0
        return ChargePreview(
            preview_id=secrets.token_urlsafe(24),
            vehicle_id=vehicle_id,
            current_soc=current,
            target_soc=target,
            predicted_minutes=max(1, int(round(seconds / 60))),
            predicted_duration_seconds=seconds,
            predicted_stop_at=now + timedelta(seconds=seconds),
            model_source="personal_physics" if params.source == "personal" else "physics",
            model_key="charge_model",
            model_version=f"cm1-v{version}",
            runtime_health="loaded",
            confidence=confidence,
            warnings=warnings,
            fallback_reason=None,
            analyzed_at=now,
            ai_charge_eligible=True,
            expires_at=now + timedelta(minutes=10),
            eta_candidates=[EtaCandidate("physics", seconds, 1.0, confidence / 100)],
            fusion_reason="charge_model",
            profile_version=f"profile-v{version}" if version else None,
            adapter_version=None,
            effective_capacity_wh=round(params.wh_per_pct * 100 * charge_model.DEFAULT_EFFICIENCY, 1),
            personalization_stage=stage,
            stop_mode="target",
            estimate_low_seconds=estimate.low_seconds,
            estimate_high_seconds=estimate.high_seconds,
            wh_per_pct=round(params.wh_per_pct, 3),
            soc_correction_pct=correction,
            carried_offset_pct=learned.gauge_offset_pct if learned else None,
            charge_power_w=round(params.power_w, 1),
            power_source=params.power_source,
            soc_mae=params.soc_mae,
            learned_samples=samples,
            device_timer_seconds=device_timer,
            gauge_trust=trust,
            drift_margin_pct=margin,
        )

    def _vehicle_sessions(self, uid: str, vehicle_id: str, limit: int = 60) -> list | None:
        """This vehicle's recent charges, or None when the history cannot be read."""
        try:
            return [item for item in self.repository.history(uid, limit=limit)
                    if item.vehicle_id == vehicle_id]
        except Exception:
            return None

    def _recent_odo(self, uid: str, vehicle_id: str, now: datetime) -> float | None:
        """The odometer of a reading taken in the last 2 hours (QA 158)."""
        try:
            for item in self.repository.battery_readings(uid, vehicle_id, limit=5):
                at = item.get("at")
                when = datetime.fromisoformat(str(at).replace("Z", "+00:00")) if at else None
                if when is not None and when.tzinfo is None:
                    when = when.replace(tzinfo=timezone.utc)
                if when is None or now - when > timedelta(hours=2):
                    return None
                odo = _start_odo(item.get("odoKm"))
                if odo is not None:
                    return odo
        except Exception:
            return None
        return None

    def _gauge_trust(self, uid: str, vehicle_id: str, learned, *,
                     before: datetime | None = None) -> dict:
        """QA 158: every real charge counts (timed ones and charges without a
        typed %), not only the labelled ones."""
        return charge_ai.gauge_trust(learned, self._vehicle_sessions(uid, vehicle_id),
                                     before=before, now=self.clock())

    def _require_ready_to_energize(self, binding: DeviceBinding, status, *,
                                   live_context_verified: bool = False,
                                   worker_checked: bool = False) -> None:
        """Server-side gate: a client readiness flag cannot authorize ON.

        [live_context_verified] means [status] came from the provider's full
        live safety context (prepare_on), so the separate readiness read is
        skipped; the ON command re-checks that context inside its slot.
        """
        if not worker_checked:
            self.require_worker_ready()
        if binding.model != "S3PL-00112EU" or binding.generation != 3:
            raise SmartChargeError("unsupportedDevice", "Bộ sạc chưa được hỗ trợ", 409)
        if not (binding.power_meter_verified and binding.safe_boot_verified and binding.no_load_test_verified):
            raise SmartChargeError("safetyVerificationRequired", "Cần kiểm tra an toàn bộ sạc trước khi bật", 409)
        if not self._status_matches_device(status, binding.device_id):
            raise SmartChargeError("deviceUnverified", "Chưa xác minh được đúng bộ sạc", 409)
        if status.relay is not False:
            raise SmartChargeError("relayAlreadyOn", "Bộ sạc đang bật; hãy kiểm tra phiên hiện tại", 409)
        if not 190 <= status.voltage_v <= 255:
            raise SmartChargeError("unsafeVoltage", "Điện áp bộ sạc ngoài ngưỡng an toàn", 409)
        if live_context_verified:
            return
        verifier = getattr(self.provider, "verify_control_readiness", None)
        if verifier is None:
            raise SmartChargeError("safetyVerificationRequired", "Cần kiểm tra lại an toàn bộ sạc", 409)
        try:
            verifier(binding)
        except ProviderError as error:
            raise self._provider_error(error) from error

    def _prepare_energize(self, binding: DeviceBinding):
        """One fresh device read for the readiness gate and the ON command.

        Providers with `prepare_on` (vault Cloud) return a live safety
        context whose status is reused; others keep the legacy two reads.
        Returns (status, context-or-None).
        """
        preparer = getattr(self.provider, "prepare_on", None)
        try:
            if preparer is None:
                status = self.provider.get_status(binding)
                self._require_ready_to_energize(binding, status)
                return status, None
            # One worker check (it was read twice) alongside the device read.
            jobs = _parallel({"worker": self.require_worker_ready,
                              "context": lambda: preparer(binding)})
            jobs["worker"].result()
            context = jobs["context"].result()
        except ProviderError as exc:
            raise self._provider_error(exc) from exc
        status = context["status"]
        self._require_ready_to_energize(binding, status, live_context_verified=True,
                                        worker_checked=True)
        return status, context

    def _send_on(self, binding: DeviceBinding, duration_seconds: int, context) -> None:
        sender = getattr(self.provider, "turn_on_with_context", None)
        if context is not None and sender is not None:
            sender(binding, duration_seconds, context)
        else:
            self.provider.turn_on_with_timer(binding, duration_seconds)

    @staticmethod
    def _log_readback(attempt: int, attempts: int, status=None, error=None) -> None:
        """Diagnostics only: one console line per readback that was not accepted."""
        try:
            if error is not None:
                print(f"[shelly-readback] attempt={attempt + 1}/{attempts} error={error}", flush=True)
                return
            print(f"[shelly-readback] attempt={attempt + 1}/{attempts} "
                  f"relay={getattr(status, 'relay', None)} "
                  f"timer={getattr(status, 'timer_remaining', None)} "
                  f"power={getattr(status, 'power_w', None)}", flush=True)
        except Exception:
            pass

    def _read_until(self, binding: DeviceBinding, accept, attempts: int):
        """Readback that tolerates Cloud lag and transient read errors.

        Returns the first status satisfying [accept] or None. Commands are
        never resent here; only status is read again.
        """
        for attempt in range(attempts):
            last = attempt == attempts - 1
            try:
                current = self.provider.get_status(binding)
            except ProviderError as error:
                if error.code in TRANSIENT_READ_CODES and not last:
                    self._log_readback(attempt, attempts, error=error.code)
                    self.sleep(1)
                    continue
                raise
            if accept(current):
                return current
            self._log_readback(attempt, attempts, status=current)
            if not last:
                self.sleep(1)
        return None

    def require_worker_ready(self) -> None:
        if os.environ.get("AZURE_STAGING_HARDWARE_DISABLED", "0") == "1":
            raise SmartChargeError("STAGING_HARDWARE_DISABLED", "Điều khiển đang bị khóa trong môi trường kiểm thử", 503)
        if not self.repository.worker_health_ready(self.clock()):
            raise SmartChargeError("workerUnavailable", "Giám sát sạc chưa sẵn sàng. Hãy thử lại sau.", 503, True)

    def _status_matches_device(self, status, device_id: str) -> bool:
        observed = getattr(status, "device_id", None)
        return bool(
            isinstance(observed, str) and observed.strip() and device_id
            and self.repository._device_owner_doc_id(observed) == self.repository._device_owner_doc_id(device_id)
            and getattr(status, "online", None) is True
            and type(getattr(status, "relay", None)) is bool
        )

    def session_binding(self, uid: str, session: ChargingSession) -> DeviceBinding | None:
        """Resolve the immutable session device, never a vehicle's new binding."""
        if not session.device_id or session.owner_uid not in (None, uid):
            return None
        key = self.repository._device_owner_doc_id(session.device_id)
        matches = [b for b in self.repository.list_bindings(uid)
                   if b.revoked_at is None and self.repository._device_owner_doc_id(b.device_id) == key]
        exact = [b for b in matches if b.vehicle_id == session.vehicle_id]
        candidates = exact or matches
        return candidates[0] if len(candidates) == 1 else None

    def _defer_terminal_writes(self) -> bool:
        """Only with the real datastore; in-memory tests stay synchronous."""
        return bool(getattr(self.repository, "db", None))

    def _device_stop_at(self, session: ChargingSession, status, duration_seconds: int | None):
        """When the Shelly timer really ends (QA 140).

        Best: the device's own timer start + duration (``timer_ends_at``),
        true however old the Cloud snapshot is. Else: when the Cloud accepted
        ON plus the timer length sent. A "seconds left" read from a snapshot
        that can be 30-40 s old is no longer used: it made the app count past
        the moment the outlet switched off.
        """
        ends_at = getattr(status, "timer_ends_at", None)
        if ends_at:
            return datetime.fromtimestamp(float(ends_at), timezone.utc)
        if session.relay_on_at is not None and duration_seconds:
            return session.relay_on_at + timedelta(seconds=int(duration_seconds))
        return None

    def _anchor_stop_to_device_timer(self, session: ChargingSession, status, *, duration_seconds: int | None,
                                     manual: bool = False) -> None:
        """Planned stop = when the verified Shelly timer actually ends.

        The session is created before the Cloud ON round trips, so its first
        stop time is a little early; this moves it to the device's end, in
        either direction, never past the absolute safety deadline.
        """
        device_stop = self._device_stop_at(session, status, duration_seconds)
        if device_stop is None or device_stop <= self.clock():
            return
        device_stop = min(device_stop, session.absolute_safety_stop_at)
        session.effective_stop_at = device_stop
        if manual:
            session.ai_stop_at = device_stop

    def _finished_outcome(self, session: ChargingSession, now, status=None) -> str | None:
        """Why this charge had already finished when its relay is seen OFF.

        QA 146: the server's own OFF can be seen first by another reader (/live
        while the worker stops, or a poll after Cloud status lagged), which used
        to record a charge left to finish by itself as "interrupted".
        """
        energy = float(session.energy_used_wh or 0)
        reading = _optional_float(getattr(status, "energy_wh", None))
        if reading is not None and session.last_meter_energy_wh is not None:
            energy += max(0.0, reading - session.last_meter_energy_wh)
        reached = (session.stop_mode == "target" and session.target_energy_wh is not None
                   and charge_model.target_reached(energy, session.target_energy_wh, 0, 0))
        # QA 148: a charge to 100 % keeps its full-battery result and label.
        if reached and session.target_soc < charge_model.FULL_TARGET_PCT:
            return "target_reached"
        if (session.tail_since is not None
                and self._tail_follows_taper(session, float(session.peak_power_w or 0))):
            return "battery_full"
        if reached:
            return "target_reached"
        if (session.idle_since is not None
                and (now - session.idle_since).total_seconds() >= charge_model.idle_cutoff_seconds(session.stop_mode)):
            return "charger_idle"
        return None

    def _finalize_relay_off(self, uid: str, session: ChargingSession, state: str, stop_reason: str,
                            now, **finalize) -> ChargingSession:
        """Record a relay seen OFF; a full battery gets its usual label."""
        full = stop_reason == "battery_full"
        if full:
            session.estimated_soc = 100.0
            session.end_soc_source = "taper_full"
            session.full_detected_at = now
        done = self._finalize_session(uid, session, state=state, stop_reason=stop_reason, **finalize)
        if full and done.state == "completed":
            try:
                self.queue_charge_label(uid, done, label_source="taper_full")
            except Exception:
                pass  # learning never affects the verified OFF
        return done

    def _relay_off_outcome(self, session: ChargingSession, now, status=None) -> tuple[str, str]:
        """A charge that had finished, timer completion, or an OFF before the plan."""
        finished = self._finished_outcome(session, now, status)
        if finished is not None:
            return "completed", finished
        near_timer = now >= session.effective_stop_at - timedelta(seconds=PLANNED_STOP_TOLERANCE_SECONDS)
        if session.stop_mode == "target":
            # The device timer is only the safety ceiling of a target charge:
            # reaching it means the target was not seen in time.
            return ("interrupted", "ceiling_timer") if near_timer else ("interrupted", "relay_off")
        if near_timer:
            return "completed", "planned_timer"
        return "interrupted", "relay_off"

    def _target_outcome(self, uid: str, session: ChargingSession, status, now) -> str | None:
        """Why a target charge should end now, or ``None`` to keep charging."""
        power = max(0.0, float(status.power_w or 0))
        # QA 148: a charge to 100 % ends on the charger's full signal. Cutting on
        # energy could stop it before full (a low Wh/% stopped at about 87 %), so
        # the gauge never reset and no automatic label was made. The device timer
        # still bounds it.
        if (session.target_energy_wh is not None
                and session.target_soc < charge_model.FULL_TARGET_PCT
                and charge_model.target_reached(session.energy_used_wh, session.target_energy_wh,
                                                power, TARGET_LEAD_SECONDS)):
            return "target_reached"
        return self._idle_outcome(uid, session, power, now)

    def _idle_outcome(self, uid: str, session: ChargingSession, power: float, now) -> str | None:
        """``charger_idle`` once the scooter drew under IDLE_POWER_W for the
        mode's hold (Sạc AI 3 minutes; a timed charge 10 minutes, chosen by the
        owner 29/11/2026 so a scooter plugged in a little late still charges)."""
        if power < charge_model.IDLE_POWER_W:
            if session.idle_since is None:
                session.idle_since = now
                # Persist at once: the next poll may run in another process.
                self._checkpoint_session(uid, session, force=True)
            hold = charge_model.idle_cutoff_seconds(session.stop_mode)
            idle = (now - session.idle_since).total_seconds()
            charged_for = (now - session.created_at).total_seconds()
            if idle >= hold and charged_for >= hold:
                # The scooter charger stopped drawing power: full, or never
                # plugged in. Keeping the outlet on serves nothing.
                return "charger_idle"
        elif session.idle_since is not None:
            session.idle_since = None
        return None

    def _full_outcome(self, uid: str, session: ChargingSession, status, now) -> str | None:
        """``battery_full`` once the charger's near-full power tail held long
        enough (any stop mode). Abrupt drops to ~0 W (scooter unplugged) are
        not a full battery: the tail must follow a taper or still trickle."""
        if (now - session.created_at).total_seconds() < charge_model.FULL_MIN_CHARGE_SECONDS:
            return None
        power = max(0.0, float(status.power_w or 0))
        peak = max(float(session.peak_power_w or 0), power)
        since, full = charge_model.full_tail_update(session.tail_since, peak_w=peak,
                                                    power_w=power, now=now)
        if since != session.tail_since:
            session.tail_since = since
            session.tail_entry_w = power if since is not None else None
            # Persist at once: the next poll may run in another process.
            self._checkpoint_session(uid, session, force=True)
        if not full:
            return None
        return "battery_full" if self._tail_follows_taper(session, peak) else None

    @staticmethod
    def _tail_follows_taper(session: ChargingSession, peak: float) -> bool:
        if (session.tail_entry_w or 0) >= 5:
            return True
        since = session.tail_since.timestamp() if session.tail_since else None
        for item in reversed(session.telemetry_samples[-90:]):
            t = _optional_float(item.get("t"))
            p = _optional_float(item.get("p")) or 0.0
            if since is not None and t is not None and t >= since:
                continue
            if charge_model.FULL_TAIL_W <= p <= peak * 0.7:
                return True
        return False

    def _remaining_seconds(self, session: ChargingSession, status) -> int | None:
        """Target charge: energy left at the measured power (same model as the
        preview). Timed charge: the Shelly timer."""
        if session.stop_mode == "target" and session.model_wh_per_pct and session.estimated_soc is not None:
            if (session.target_soc >= charge_model.FULL_TARGET_PCT
                    and session.estimated_soc >= charge_model.FULL_TARGET_PCT - 1):
                return None  # waiting for the charger's full signal: no honest ETA
            power = float(status.power_w or 0)
            if power < charge_model.IDLE_POWER_W:
                power = float(session.average_power_w or 0)
            if power <= 0:
                return None
            params = charge_model.ChargeParams(wh_per_pct=session.model_wh_per_pct, power_w=power)
            return charge_model.estimate(params, session.estimated_soc, session.target_soc).seconds
        remaining = int(status.timer_remaining or 0)
        return remaining if remaining > 0 else None

    def _maybe_push_progress(self, uid: str, session: ChargingSession, status, now) -> None:
        """Every minute from the worker only: the phone keeps its "charging
        now" notification fresh even when Android has killed the app."""
        notifier = self.progress_notifier
        if notifier is None or getattr(self, "_worker_lease_guard", None) is None:
            return
        last = self._last_progress_push.get(session.session_id)
        if last is not None and (now - last).total_seconds() < PROGRESS_PUSH_SECONDS:
            return
        self._last_progress_push[session.session_id] = now
        from .push_notifications import progress_payload
        if status is None:
            payload = progress_payload(session, None, None)
            payload["link"] = "lost"
        else:
            payload = progress_payload(session, status, self._remaining_seconds(session, status))

        def deliver():
            try:
                notifier(uid, payload=payload)
            except Exception:
                pass  # a display hint only; the cutoff never depends on it

        threading.Thread(target=deliver, name="smart-charge-progress", daemon=True).start()

    def _record_live_sample(self, session: ChargingSession, status, now) -> None:
        """Server-mode curve: one compact sample per minute (Task 126).

        The app does not post telemetry in server mode, so these samples are
        the only charging curve: coverage, average power and taper learning.
        """
        samples = session.telemetry_samples
        last_t = _optional_float(samples[-1].get("t")) if samples else None
        if last_t is not None and now.timestamp() - last_t < 55:
            return
        power = max(0.0, float(status.power_w or 0))
        elapsed = max(0, int((now - session.created_at).total_seconds()))
        session.telemetry_samples = [*samples[-599:], {
            "t": int(now.timestamp()),
            "elapsed_s": elapsed,
            "v": float(status.voltage_v or 0),
            "a": float(status.current_a or 0),
            "p": power,
            "e_wh": float(status.energy_wh or 0),
            "wh": round(session.energy_used_wh, 2),
            "temp_shelly": status.temperature_c,
            "est_soc": session.estimated_soc,
            "relay": True,
            "transport": "server_cloud",
            **_minute_keys(status),
        }]
        count = len(session.telemetry_samples)
        session.telemetry_coverage = min(1.0, count / max(1, math.ceil(elapsed / 60)))
        charging = [item for item in session.telemetry_samples
                    if float(item.get("p") or 0) >= charge_model.IDLE_POWER_W]
        if charging:
            session.average_power_w = sum(float(item["p"]) for item in charging) / len(charging)
        session.peak_power_w = max(session.peak_power_w or 0, power)
        if status.voltage_v:
            session.average_voltage_v = _running_average(session.average_voltage_v, float(status.voltage_v), count)
        if status.temperature_c is not None:
            session.shelly_temperature_c = float(status.temperature_c)
            if session.temperature_start_c is None:
                session.temperature_start_c = float(status.temperature_c)
            session.shelly_temperature_max_c = max(session.shelly_temperature_max_c or float(status.temperature_c),
                                                   float(status.temperature_c))

    def note_read_failure(self, uid: str, session: ChargingSession, code: str) -> ChargingSession:
        """A status read failed for [session]: ride through or escalate."""
        if session.state == "active" and code in LINK_RIDE_THROUGH_CODES:
            return self._note_link_lost(uid, session, code)
        if code in TRANSIENT_READ_CODES:
            return session
        return self.mark_session_unknown(uid, session, code)

    def _note_link_lost(self, uid: str, session: ChargingSession, code: str) -> ChargingSession:
        now = self.clock()
        changed = False
        if session.link_lost_since is None:
            session.link_lost_since = now
            session.link_gap_count += 1
            session.link_alert_sent = False
            changed = True
        if session.last_link_error != code:
            session.last_link_error = code
            changed = True
        lost_for = (now - session.link_lost_since).total_seconds()
        alert = not session.link_alert_sent and lost_for >= LINK_ALERT_SECONDS
        if alert:
            session.link_alert_sent = True
            changed = True
        if changed:
            self._checkpoint_session(uid, session, force=True)
        if alert:
            self._push_link_event(uid, session, "lost", lost_for)
        # Keep the "charging now" notification alive with the gap shown.
        self._maybe_push_progress(uid, session, None, now)
        return session

    def _note_link_ok(self, uid: str, session: ChargingSession, now) -> None:
        if session.link_lost_since is None:
            return
        gap = max(0.0, (now - session.link_lost_since).total_seconds())
        session.link_gap_seconds += gap
        alerted = session.link_alert_sent
        session.link_lost_since = None
        session.link_alert_sent = False
        self._checkpoint_session(uid, session, force=True)
        self.repository.append_audit(uid, "smart_charge_link_restored", session_id=session.session_id,
                                     gap_seconds=int(gap), code=session.last_link_error)
        if alerted:
            self._push_link_event(uid, session, "restored", gap)

    def _push_link_event(self, uid: str, session: ChargingSession, state: str, seconds: float) -> None:
        notifier = self.progress_notifier
        if notifier is None:
            return
        payload = {
            "event": "smart_charge_link", "state": state,
            "sessionId": str(session.session_id), "vehicleId": str(session.vehicle_id or ""),
            "seconds": str(int(seconds)),
            "ceilingAt": session.effective_stop_at.isoformat(),
        }

        def deliver():
            try:
                notifier(uid, payload=payload)
            except Exception:
                pass

        threading.Thread(target=deliver, name="smart-charge-link", daemon=True).start()

    def _link_lost_live(self, session: ChargingSession, binding) -> dict:
        """Last verified readings while Shelly is unreachable (marked stale)."""
        now = self.clock()
        last = session.telemetry_samples[-1] if session.telemetry_samples else {}
        remaining = max(0, int((session.effective_stop_at - now).total_seconds()))
        status = {
            "online": False, "relay": True, "stale": True,
            "power_w": float(last.get("p") or 0), "voltage_v": float(last.get("v") or 0),
            "current_a": float(last.get("a") or 0), "temperature_c": last.get("temp_shelly"),
            "energy_wh": float(last.get("e_wh") or 0), "timer_remaining": remaining,
            "device_id": binding.device_id, "error": session.last_link_error,
        }
        since = session.link_lost_since or now
        return {
            "status": status,
            "session": session.to_dict(),
            "active": True,
            "capabilities": None,
            "binding": {"deviceId": binding.device_id, "connectionMode": binding.connection_mode,
                        "provider": binding.provider, "displayName": binding.display_name},
            "link": {"state": "lost", "since": since.isoformat(),
                     "seconds": int((now - since).total_seconds()),
                     "ceilingAt": session.effective_stop_at.isoformat()},
        }

    def mark_session_unknown(self, uid: str, session: ChargingSession, code: str) -> ChargingSession:
        if session.state not in NONTERMINAL_SESSION_STATES:
            return session
        session.state = "unknown"
        session.relay_verified = False
        session.last_error = code
        session.updated_at = self.clock()
        session.version += 1
        self.repository.save_session(uid, session)
        return session

    def _backup_stop_session(self, uid: str, session: ChargingSession, *,
                             state: str, stop_reason: str) -> ChargingSession:
        binding = self.session_binding(uid, session)
        if binding is None:
            return self.mark_session_unknown(uid, session, "bindingChanged")
        session.state = "stopping"
        session.relay_verified = False
        session.updated_at = self.clock()
        session.version += 1
        self.repository.save_session(uid, session)
        try:
            lease_guard = getattr(self, "_worker_lease_guard", None)
            if lease_guard is not None:
                lease_guard()
            self.provider.turn_off(binding)
            readback = self.provider.get_status(binding)
        except ProviderError as error:
            return self.mark_session_unknown(uid, session, error.code)
        return self._finalize_session(uid, session, state=state,
                                      stop_reason=stop_reason, status=readback)

    def release_control(self, uid: str, device_id: str, operation_id: str) -> None:
        bindings = [b for b in self.repository.list_bindings(uid)
                    if b.revoked_at is None and self.repository._device_owner_doc_id(b.device_id) == self.repository._device_owner_doc_id(device_id)]
        if len(bindings) != 1:
            raise SmartChargeError("deviceNotFound", "Chưa xác minh được đúng liên kết Shelly", 404)
        try:
            status = self.provider.get_status(bindings[0])
        except ProviderError as error:
            raise self._provider_error(error) from error
        if not self._status_matches_device(status, device_id) or status.relay is not False:
            raise SmartChargeError("offReadbackRequired", "Chưa đọc lại được Shelly đã tắt. Quyền điều khiển vẫn được giữ.", 503, True)
        try:
            released = self.repository.release_lan_operation_after_off(uid, device_id, operation_id)
        except Exception as error:
            raise SmartChargeError("controlReleaseUnavailable", "Chưa xác minh được quyền điều khiển. Hãy thử lại.", 503, True) from error
        if not released:
            raise SmartChargeError("activeSessionConflict", "Quyền điều khiển vẫn được giữ cho thao tác đang hoạt động.", 409)
        self.repository.append_audit(uid, "shelly_control_released", operation_id=operation_id)

    def start(self, uid: str, preview_id: str, idempotency_key: str, *,
              strategy: str | None = None) -> ChargingSession:
        if not idempotency_key or len(idempotency_key) > 160:
            raise SmartChargeError("invalidIdempotencyKey", "Thiếu Idempotency-Key")
        existing = self.repository.get_by_idempotency(uid, idempotency_key)
        if existing:
            return existing
        preview = self.repository.get_preview(uid, preview_id)
        now = self.clock()
        if not preview or preview.expires_at <= now:
            raise SmartChargeError("previewExpired", "Dự đoán đã hết hạn; hãy dự đoán lại", 409)
        binding = self.binding(uid, preview.vehicle_id)
        if not binding:
            raise SmartChargeError("notConfigured", "Shelly chưa được kết nối", 409)
        if binding.connection_mode != "server_cloud":
            raise SmartChargeError("wrongConnectionMode", "Thiết bị đang dùng Advanced Direct", 409)
        active = self.repository.current_session(uid, device_id=binding.device_id)
        if active:
            raise SmartChargeError("activeSessionConflict", "Đang có một phiên sạc hoạt động", 409)
        if preview.stop_mode == "target":
            self.require_feature(uid, "target_charging")
        if not preview.ai_charge_eligible:
            raise SmartChargeError(
                "aiPredictionUnavailable",
                "Model AI thật chưa sẵn sàng; chỉ được Bật Sạc với timer thủ công.",
                409,
            )
        vehicle = self._owned_vehicle(uid, preview.vehicle_id)
        if not self.provider.supports_device_timer:
            raise SmartChargeError(
                "providerTimerUnsupported",
                "Provider chưa được xác minh hỗ trợ timer trên Shelly",
                503,
            )
        status, on_context = self._prepare_energize(binding)
        # Preserve the canonical server-side duration (seconds) from the
        # preview. Reconstructing it from rounded minutes caused the device
        # timer to drift from the ETA shown to the user.
        duration = int(preview.predicted_duration_seconds or 0)
        target_mode = preview.stop_mode == "target" and bool(preview.wh_per_pct)
        if target_mode:
            # The server cuts at the target; the Shelly timer is the ceiling
            # that still switches off if the server is unreachable.
            duration = int(preview.device_timer_seconds or charge_model.ceiling_seconds(duration, self.max_minutes))
        if duration <= 0 or duration > self.max_minutes * 60:
            raise SmartChargeError(
                "unsafeDuration",
                "Thời gian sạc dự kiến phải lớn hơn 0 và không vượt quá 7 giờ",
                400,
            )
        session = ChargingSession(
            session_id=str(uuid.uuid4()),
            device_id=binding.device_id,
            vehicle_id=preview.vehicle_id,
            state="arming",
            start_soc=preview.current_soc,
            target_soc=preview.target_soc,
            # Do not present the starting SOC as an estimate when no trusted
            # capacity is available. Target-SOC mode is blocked by preview;
            # timed charging remains usable with an explicitly unavailable SOC.
            estimated_soc=preview.current_soc if preview.effective_capacity_wh else None,
            predicted_minutes=preview.predicted_minutes,
            predicted_duration_seconds=preview.predicted_duration_seconds,
            prediction_source=preview.model_source,
            prediction_confidence=preview.confidence,
            # QA 135: a night plan's session keeps its own strategy, which
            # turns on the stricter night limits in _apply_safety.
            strategy=(strategy if strategy == NIGHT_STRATEGY and target_mode
                      else "target_soc" if target_mode else "ai_target"),
            model_key=preview.model_key,
            model_version=preview.model_version,
            runtime_health=preview.runtime_health,
            prediction_warnings=list(preview.warnings),
            fallback_reason=preview.fallback_reason,
            prediction_analyzed_at=preview.analyzed_at,
            created_at=now,
            updated_at=now,
            ai_stop_at=(now + timedelta(seconds=preview.predicted_duration_seconds)
                        if target_mode else preview.predicted_stop_at),
            effective_stop_at=(now + timedelta(seconds=duration)
                               if target_mode else preview.predicted_stop_at),
            absolute_safety_stop_at=now + timedelta(minutes=self.max_minutes),
            idempotency_key=idempotency_key,
            baseline_energy_wh=status.energy_wh,
            last_meter_energy_wh=status.energy_wh,
            charging_efficiency=.90,
            capacity_source="personal_calibration" if preview.personalization_stage == "personal" else "vehicle_catalog",
            soc_estimate_source="shelly_energy" if preview.effective_capacity_wh else "unavailable",
            soc_estimate_quality="live" if preview.effective_capacity_wh else "unavailable",
            soc_estimation_version=2,
            eta_candidates=list(preview.eta_candidates),
            fusion_reason=preview.fusion_reason,
            profile_version=preview.profile_version,
            adapter_version=preview.adapter_version,
            owner_uid=uid,
            personalization_stage=preview.personalization_stage,
            base_ai_minutes=_candidate_minutes(preview.eta_candidates, "global_ai"),
            physics_minutes=_candidate_minutes(preview.eta_candidates, "physics"),
            personal_minutes=_candidate_minutes(preview.eta_candidates, "personal"),
            final_minutes=preview.predicted_duration_seconds / 60,
            fusion_weights={item.source: item.weight for item in preview.eta_candidates},
            effective_capacity_wh=preview.effective_capacity_wh,
            nominal_capacity_wh=_optional_float(vehicle.get("nominalCapacityWh")),
            state_of_health=_optional_float(vehicle.get("stateOfHealth")),
            safety_policy_version=self.safety_policy.version,
            stop_mode="target" if target_mode else "timer",
            model_wh_per_pct=preview.wh_per_pct if target_mode else None,
            soc_correction_pct=preview.soc_correction_pct if target_mode else 0.0,
            carried_offset_pct=preview.carried_offset_pct,
            gauge_trust_level=(preview.gauge_trust or {}).get("level"),
            start_odo_km=preview.start_odo_km,
            target_energy_wh=(round(preview.wh_per_pct * max(
                0.0, preview.target_soc - preview.current_soc - preview.soc_correction_pct), 2)
                              if target_mode else None),
            hardware_timeout_seconds=duration,
        )
        if target_mode:
            session.average_power_w = preview.charge_power_w
        # QA 166: where the start % came from and how old it was.
        session.start_soc_source, session.start_soc_age_min = start_reading_provenance(
            vehicle, session.start_soc, now)
        self._anomaly_setup(uid, session, vehicle, preview.wh_per_pct)
        if not self.repository.claim_device_session(uid, session.device_id, session.session_id):
            raise SmartChargeError("activeSessionConflict", "Shelly đang được dùng bởi một phiên khác", 409)
        self.repository.save_session(uid, session)
        try:
            self._send_on(binding, duration, on_context)
            session.relay_on_at = self.clock()
            verified = self._read_until(
                binding,
                lambda current: (self._status_matches_device(current, binding.device_id)
                                 and current.relay is True and current.timer_remaining > 0),
                ON_READBACK_ATTEMPTS,
            )
            if verified is not None:
                if verified.temperature_c is not None and verified.temperature_c >= self.safety_policy.cutoff_temperature_c:
                    raise ProviderError("overtemperature", f"Shelly quá nhiệt ({verified.temperature_c}°C >= {self.safety_policy.cutoff_temperature_c}°C)")
                if verified.power_w > self.safety_policy.cutoff_power_w:
                    raise ProviderError("overpower", f"Công suất vượt ngưỡng ({verified.power_w}W > {self.safety_policy.cutoff_power_w}W)")

            if not verified:
                raise ProviderError("timerNotArmed", "Không xác minh được timer trên Shelly")
            self._anchor_stop_to_device_timer(session, verified, duration_seconds=duration)
            session.state = "active"
            session.relay_verified = True
            session.timer_verified = True
            session.updated_at = self.clock()
            session.version += 1
            self._commit_started_session(uid, session, binding)
            # ChargeLogs are materialized at terminal state; the runtime
            # session is the single active source during charging.
            self.repository.append_audit(uid, "session_started", session_id=session.session_id, device_id=binding.device_id)
            self._emit_state_push(uid, session)
            return session
        except ProviderError as exc:
            off_verified = False
            try:
                self.provider.turn_off(binding)
                off_status = self.provider.get_status(binding)
                off_verified = self._status_matches_device(off_status, binding.device_id) and off_status.relay is False
            except ProviderError:
                pass
            session.state = "failed" if off_verified else "unknown"
            session.relay_verified = off_verified
            session.stop_reason = "command_failed"
            session.last_error = exc.code
            session.stopped_at = self.clock() if off_verified else None
            session.updated_at = self.clock()
            session.version += 1
            self.repository.save_session(uid, session)
            if off_verified:
                self.repository.upsert_charge_log(uid, session)
            self.repository.append_audit(uid, "session_start_failed", session_id=session.session_id, error=exc.code)
            if off_verified:
                self._emit_push(uid, session)
            raise self._provider_error(exc) from exc

    def _read_status(self, binding):
        """Polling read: may reuse a seconds-old idle (relay OFF) status."""
        try:
            return self.provider.get_status(binding, max_age_seconds=IDLE_STATUS_CACHE_SECONDS)
        except TypeError:
            return self.provider.get_status(binding)  # providers without a cache

    def status(self, uid: str, vehicle_id: str | None = None):
        binding = self.binding(uid, vehicle_id)
        if not binding:
            raise SmartChargeError("notConfigured", "Shelly chưa được kết nối", 404)
        try:
            status = self._read_status(binding)
            self._apply_safety(uid, binding, status)
            self._reconcile_with_status(uid, status, vehicle_id)
            return status
        except ProviderError as exc:
            raise self._provider_error(exc) from exc

    def live(self, uid: str, vehicle_id: str | None = None) -> dict:
        """Single live request for charger status and active session."""
        # Keep status and session reconciliation in one provider read. Calling
        # ``status`` and then ``current_session`` separately caused duplicate
        # Firestore reads on every foreground poll.
        binding = self.binding(uid, vehicle_id)
        if not binding:
            raise SmartChargeError("notConfigured", "Shelly chưa được kết nối", 404)
        try:
            status = self._read_status(binding)
            # One active-session query per poll, shared by the safety check
            # and reconcile (two queries while charging before Task 125).
            sessions = self.repository.active_sessions(uid)
            self._apply_safety(uid, binding, status, sessions)
            mine = [s for s in sessions if not vehicle_id or s.vehicle_id == vehicle_id]
            session = (self._reconcile_with_status(uid, status, vehicle_id, session=mine[0])
                       if mine else None)
        except ProviderError as exc:
            running = next((s for s in self.repository.active_sessions(uid)
                            if (not vehicle_id or s.vehicle_id == vehicle_id)
                            and s.device_id == binding.device_id and s.state == "active"), None)
            if running is not None and exc.code in LINK_RIDE_THROUGH_CODES:
                self.note_read_failure(uid, running, exc.code)
                return self._link_lost_live(running, binding)
            raise self._provider_error(exc) from exc
        try:
            # Light readiness only: no extra live Cloud check inside a poll that
            # must answer within the app timeout. ON re-verifies live anyway.
            capabilities = self.capabilities(uid, vehicle_id, max_age_seconds=CAPABILITIES_CACHE_SECONDS,
                                             verify_live=False)
        except Exception:
            capabilities = None  # live status stays usable; app keeps its last capabilities
        # QA 140: count down to an instant, not to "seconds left" in a status
        # that may be old; serverTime lets the app correct its own clock.
        timer_ends_at = None
        if session is not None and session.state == "active":
            timer_ends_at = session.effective_stop_at
        elif getattr(status, "relay", False) and getattr(status, "timer_ends_at", None):
            timer_ends_at = datetime.fromtimestamp(float(status.timer_ends_at), timezone.utc)
        return {
            "status": {**(status.to_dict() if hasattr(status, "to_dict") else status),
                       "codeRefreshRequired": self._code_refresh_required(uid, binding.device_id)},
            "session": session.to_dict() if session else None,
            "active": bool(session and session.state in NONTERMINAL_SESSION_STATES),
            "timerEndsAt": timer_ends_at.isoformat() if timer_ends_at else None,
            "serverTime": self.clock().isoformat(),
            "capabilities": capabilities,
            "binding": {"deviceId": binding.device_id, "connectionMode": binding.connection_mode,
                        "provider": binding.provider, "displayName": binding.display_name},
        }

    def _finalize_session(
        self,
        uid: str,
        session: ChargingSession,
        *,
        state: str,
        stop_reason: str,
        status=None,
        meter_energy_wh: float | None = None,
        user_stop_reason: str | None = None,
    ) -> ChargingSession:
        """Apply every terminal transition through one durable, idempotent path.

        Hardware commands and readback happen before this method.  This method
        only records the observed result, includes the final meter reading,
        releases the device lease through the repository and emits push after
        persistence.  A repeated terminal callback therefore cannot create a
        second history item or move the vehicle SOC backwards.
        """
        if session.state not in NONTERMINAL_SESSION_STATES:
            return session
        # Telemetry and an old relay value are not proof of OFF. Never make a
        # session terminal (which releases the device lease) without a fresh
        # readback of the immutable device attached to this session.
        if status is None:
            binding = self.session_binding(uid, session)
            if binding is None:
                return self.mark_session_unknown(uid, session, "bindingChanged")
            try:
                status = self.provider.get_status(binding)
            except ProviderError:
                return self.mark_session_unknown(uid, session, "relayUnverified")
        if not self._status_matches_device(status, session.device_id) or status.relay is not False:
            return self.mark_session_unknown(uid, session, "relayUnverified")
        now = self.clock()
        # Zero is a valid meter reading, so never use a truthy fallback here.
        final_energy = meter_energy_wh
        if final_energy is None and status is not None:
            final_energy = status.energy_wh
        if final_energy is not None:
            self._ingest_energy(session, final_energy)
        if session.end_soc_source == "taper_full":
            # The charger's full tail is the measurement; energy maths is not.
            session.estimated_soc = 100.0
        session.state = state
        session.stop_reason = stop_reason
        if user_stop_reason is not None:
            session.user_stop_reason = user_stop_reason
        session.stopped_at = now
        session.updated_at = now
        session.relay_verified = True
        session.version += 1
        self._anomaly_finish(uid, session)
        try:
            self.repository.save_session(uid, session)
        except RuntimeError as error:
            # Another path (deferred stop write, live poll, worker) closed it
            # first with the same verified OFF: report the stored result.
            if str(error) != "sessionAlreadyTerminal":
                raise
            stored = self.repository.get_session(uid, session.session_id)
            if stored is None or stored.state in NONTERMINAL_SESSION_STATES:
                raise
            return stored
        self.repository.upsert_charge_log(uid, session)
        self._spend_gauge_offset(uid, session)
        # save_session releases both the in-memory and Firestore device lease.
        self._emit_push(uid, session)
        return session

    def _spend_gauge_offset(self, uid: str, session: ChargingSession) -> None:
        """QA 148: what the gauge owed was settled by this charge, labelled or not.
        Without this an old offset moved a later cutoff too. Never affects the OFF."""
        if not session.carried_offset_pct or session.energy_used_wh < GAUGE_SETTLE_MIN_WH:
            return
        try:
            profile = self.repository.get_personal_profile(uid, session.vehicle_id)
            learned = charge_model.LearnedProfile.from_dict(profile.learned if profile else None)
            if profile is None or not learned.gauge_offset_pct:
                return
            updated_at = _datetime(learned.gauge_offset_at)
            if updated_at is not None and updated_at > session.created_at:
                return  # a newer reading already replaced it
            learned.gauge_offset_pct = 0.0
            learned.gauge_offset_at = (session.stopped_at or self.clock()).isoformat()
            profile.learned = learned.to_dict()
            self.repository.save_personal_profile(profile)
        except Exception as error:
            print(f"[smart-charge] gauge offset not cleared ({type(error).__name__})",
                  file=sys.stderr, flush=True)

    def stop(
        self,
        uid: str,
        session_id: str | None = None,
        *,
        expected_version: int | None = None,
        user_stop_reason: str = "none",
        vehicle_id: str | None = None,
        expected_device_id: str | None = None,
    ) -> ChargingSession | None:
        # An explicit session id must resolve that exact session. Using the
        # account-wide first active session breaks when two physical Shellys
        # charge different vehicles concurrently.
        session = (
            self.repository.get_session(uid, session_id)
            if session_id
            else self.repository.current_session(uid, vehicle_id=vehicle_id)
        )
        if session_id and (session is None or session.state not in NONTERMINAL_SESSION_STATES):
            raise SmartChargeError("sessionNotFound", "Không tìm thấy phiên sạc", 404)
        binding = (self.session_binding(uid, session)
                   if session else self.binding(uid, vehicle_id))
        if not binding:
            raise SmartChargeError("notConfigured", "Shelly chưa được kết nối", 404)
        if expected_device_id is not None and (not isinstance(expected_device_id, str) or
                not expected_device_id.strip() or
                self.repository._device_owner_doc_id(expected_device_id) != self.repository._device_owner_doc_id(binding.device_id)):
            raise SmartChargeError("bindingChanged", "Liên kết đã thay đổi; hãy xác nhận yêu cầu mới", 409)
        if session and binding.device_id != session.device_id:
            raise SmartChargeError("bindingChanged", "Liên kết bộ sạc đã thay đổi; không thể điều khiển sai thiết bị", 409)
        if session and expected_version is not None and session.version != expected_version:
            raise SmartChargeError("versionConflict", "Phiên sạc đã thay đổi; hãy đồng bộ lại", 409)
        allowed_reasons = {"need_vehicle", "enough_charge", "safety_concern", "other", "none"}
        if user_stop_reason not in allowed_reasons:
            raise SmartChargeError("invalidStopReason", "Lý do dừng sạc không hợp lệ")
        timer = _StageTimer()
        if session:
            session.state = "stopping"
            session.relay_verified = False
            session.updated_at = self.clock()
            session.version += 1
            self.repository.save_session(uid, session)
        timer.mark("mark_stopping")
        try:
            self.provider.turn_off(binding)
            timer.mark("off")
            observed = []

            def off_seen(current):
                observed.append(current)
                return self._status_matches_device(current, binding.device_id) and current.relay is False

            try:
                verified = self._read_until(binding, off_seen, 5)
            except ProviderError:
                verified = None
            # Only plain Cloud lag (the right online device still reporting
            # ON) becomes a pending stop. Offline, wrong-device or unreadable
            # replies keep the strict path below.
            lagging = bool(observed) and self._status_matches_device(observed[-1], binding.device_id)                 and observed[-1].relay is True
            if not verified and session and lagging:
                # OFF was accepted; never send it again from here. Reconcile
                # (live poll / worker) completes the manual stop on readback.
                session.state = "stopping"
                session.relay_verified = False
                session.last_error = OFF_PENDING_READBACK
                session.user_stop_reason = user_stop_reason
                session.updated_at = self.clock()
                session.version += 1
                self.repository.save_session(uid, session)
                self.repository.append_audit(uid, "relay_off_sent_pending_readback",
                                             session_id=session.session_id, reason="manual")
                return session
            if not verified:
                raise ProviderError("relayUnverified", "Không xác minh được relay OFF")
            timer.mark("readback")
        except ProviderError as exc:
            if session:
                session.state = "unknown"
                session.relay_verified = False
                session.last_error = exc.code
                session.updated_at = self.clock()
                session.version += 1
                self.repository.save_session(uid, session)
            raise self._provider_error(exc) from exc
        if session and self._defer_terminal_writes():
            # Task 123: OFF is verified by our own readback. The durable
            # terminal write (session, ChargeLog, lock release, push; ~2.8 s
            # to nam5) runs after the response. If it fails or the process
            # stops, the session stays "stopping" and the next /live or
            # worker reconcile closes it as cancelled/manual on relay OFF.
            reply = deepcopy(session)
            reply.state, reply.stop_reason = "cancelled", "manual"
            reply.user_stop_reason = user_stop_reason
            reply.relay_verified = True
            reply.stopped_at = reply.updated_at = self.clock()
            timings = timer.result()

            def finish_terminal():
                try:
                    self._finalize_session(
                        uid, session, state="cancelled", stop_reason="manual",
                        status=verified, user_stop_reason=user_stop_reason,
                    )
                except RuntimeError:
                    pass  # already closed by a concurrent reconcile
                except Exception as error:  # reconcile will finish it
                    print(f"[smart-charge] deferred stop write failed ({type(error).__name__})",
                          file=sys.stderr, flush=True)
                try:
                    self.repository.append_audit(uid, "relay_off_verified", session_id=session.session_id,
                                                 reason="manual", timings_ms=timings)
                except Exception:
                    pass

            threading.Thread(target=finish_terminal, name="smart-charge-stop", daemon=True).start()
            return reply
        if session:
            try:
                self._finalize_session(
                    uid, session, state="cancelled", stop_reason="manual",
                    status=verified, user_stop_reason=user_stop_reason,
                )
            except RuntimeError:
                # A live poll or the worker saw the same OFF first and already
                # closed the session (it is "stopping", so as a manual stop).
                # OFF is verified by our own readback: report that session.
                current = self.repository.get_session(uid, session.session_id)
                if current is None or current.state in NONTERMINAL_SESSION_STATES:
                    raise
                session = current
            timer.mark("finalize")
            self.repository.append_audit(uid, "relay_off_verified", session_id=session.session_id, reason="manual",
                                         timings_ms=timer.result())
        return session

    def personal_profile(self, uid: str, vehicle_id: str) -> PersonalChargingProfile:
        vehicle = self._owned_vehicle(uid, vehicle_id)
        profile = self.repository.get_personal_profile(uid, vehicle_id)
        # No stored profile = learning on by default (Task 126): confirming a
        # battery reading is the opt-in, the switch can still turn it off.
        return profile or PersonalChargingProfile(
            owner_uid=uid,
            vehicle_id=vehicle_id,
            consent_enabled=True,
            consent_source="default",
            nominal_capacity_wh=_optional_float(vehicle.get("nominalCapacityWh")),
            state_of_health=_optional_float(vehicle.get("stateOfHealth")),
        )

    def update_personal_consent(self, uid: str, vehicle_id: str, enabled: bool) -> PersonalChargingProfile:
        if not vehicle_id.strip():
            raise SmartChargeError("invalidVehicle", "Thiếu vehicleId")
        self._owned_vehicle(uid, vehicle_id)
        profile = self.personal_profile(uid, vehicle_id)
        profile.consent_enabled = bool(enabled)
        profile.consent_source = "user"
        profile.updated_at = self.clock()
        if not enabled:
            profile.active = False
        self.repository.save_personal_profile(profile)
        self.repository.append_audit(uid, "personal_ai_consent_changed", vehicle_id=vehicle_id, enabled=enabled)
        return profile

    def delete_personal_profile(self, uid: str, vehicle_id: str) -> None:
        self._owned_vehicle(uid, vehicle_id)
        self.repository.delete_personal_profile(uid, vehicle_id)
        self.repository.append_audit(uid, "personal_ai_deleted", vehicle_id=vehicle_id)

    def privacy_erase_session(self, uid: str, session_id: str, confirmation: str) -> None:
        """Irreversible erase guarded by an explicit session-id confirmation."""
        if not session_id or confirmation.strip() != session_id:
            raise SmartChargeError(
                "eraseConfirmationRequired",
                "Nhập đúng mã phiên để xác nhận xóa vĩnh viễn.",
                400,
            )
        session = self.repository.get_session(uid, session_id)
        # Restored/legacy terminal summaries may only exist in ChargeLogs.
        # The repository performs the authoritative owner + terminal checks
        # against that document, so do not reject those records here.
        if session is not None and session.state in NONTERMINAL_SESSION_STATES:
            raise SmartChargeError(
                "activeSessionProtected",
                "Không thể xóa phiên đang sạc; hãy tắt và xác minh OFF trước.",
                409,
            )
        if not self.repository.erase_session(uid, session_id):
            raise SmartChargeError(
                "sessionNotFound",
                "Không tìm thấy phiên sạc thuộc tài khoản này hoặc phiên vẫn đang hoạt động.",
                404,
            )
        self.repository.append_audit(uid, "smart_charge_privacy_erased", session_id=session_id)

    def hide_session(self, uid: str, session_id: str):
        session = self.repository.get_session(uid, session_id)
        if session is None:
            raise SmartChargeError("sessionNotFound", "Không tìm thấy phiên sạc", 404)
        if session.state in NONTERMINAL_SESSION_STATES:
            raise SmartChargeError(
                "activeSessionProtected",
                "Không thể ẩn phiên đang sạc; hãy tắt và xác minh OFF trước.",
                409,
            )
        hidden = self.repository.hide_session(uid, session_id)
        if hidden is None:
            raise SmartChargeError("hideFailed", "Không thể ẩn phiên sạc", 503)
        self.repository.append_audit(uid, "smart_charge_history_hidden", session_id=session_id)
        return hidden

    def client_instant(self, raw, client_time=None) -> datetime | None:
        """An instant sent by the app (ISO 8601), moved onto the server clock
        when the phone's clock is off by more than a few seconds."""
        def parse(value):
            if value in (None, ""):
                return None
            try:
                parsed = datetime.fromisoformat(str(value).replace("Z", "+00:00"))
            except ValueError:
                return None
            return parsed if parsed.tzinfo else parsed.replace(tzinfo=timezone.utc)
        instant = parse(raw)
        if instant is None:
            if raw not in (None, ""):
                raise SmartChargeError("invalidStopAt", "Giờ ngắt không hợp lệ")
            return None
        sent = parse(client_time)
        if sent is not None:
            skew = self.clock() - sent
            if abs(skew.total_seconds()) > CLIENT_CLOCK_SKEW_SECONDS:
                instant += skew
        return instant

    def _seconds_until(self, instant: datetime) -> int:
        return int(round((instant - self.clock()).total_seconds()))

    def update_stop_at(self, uid: str, session_id: str, stop_at: datetime | None) -> ChargingSession:
        """Move the end of a running timed charge (QA 140), later or sooner.

        The Shelly auto-off is re-armed for the time left through the same
        live checks as ON (``extend_timer``) and read back in the command
        slot; only a verified readback moves the session's end. Never past
        the session's absolute 10-hour limit; ending within a minute is a
        Stop, not an edit.
        """
        if stop_at is None:
            raise SmartChargeError("invalidStopAt", "Thiếu giờ ngắt")
        session = self.repository.get_session(uid, session_id)
        if session is None or session.owner_uid not in (None, uid):
            raise SmartChargeError("sessionNotFound", "Không tìm thấy phiên sạc", 404)
        if session.state != "active":
            raise SmartChargeError("sessionNotActive", "Phiên sạc không còn chạy.", 409)
        if session.strategy != "manual_timed" or session.stop_mode == "target":
            raise SmartChargeError(
                "notTimedSession",
                "Chỉ đổi được giờ ngắt của phiên sạc theo giờ. Phiên sạc đến % tự ngắt theo mức pin.", 409)
        now = self.clock()
        if self._seconds_until(stop_at) < MIN_STOP_AT_LEAD_SECONDS:
            raise SmartChargeError(
                "stopAtTooSoon",
                "Giờ ngắt phải sau bây giờ ít nhất 1 phút. Muốn tắt ngay, hãy bấm Dừng sạc.")
        if stop_at > session.absolute_safety_stop_at:
            raise SmartChargeError(
                "safetyLimitReached",
                "Một phiên sạc theo giờ tối đa 7 giờ; giờ ngắt muộn nhất là "
                f"{_vn_clock(session.absolute_safety_stop_at)}.", 409)
        if abs((stop_at - session.effective_stop_at).total_seconds()) < 30:
            return session
        binding = self.session_binding(uid, session)
        extender = getattr(self.provider, "extend_timer", None)
        if binding is None or extender is None:
            raise SmartChargeError("stopAtUnavailable", "Bộ sạc này chưa hỗ trợ đổi giờ ngắt khi đang sạc.", 409)
        previous = session.effective_stop_at
        try:
            # Taken again right before the command: the checks above cost time.
            seconds = max(MIN_STOP_AT_LEAD_SECONDS, self._seconds_until(stop_at))
            extender(binding, int(seconds))
            rearmed_at = self.clock()
            verified = self._read_until(
                binding,
                lambda s: (self._status_matches_device(s, binding.device_id) and s.relay is True
                           and abs(int(s.timer_remaining or 0) - seconds) <= 30),
                5,
            )
        except ProviderError as exc:
            self.repository.append_audit(uid, "stop_at_failed", session_id=session.session_id, error=exc.code)
            if exc.code == "relayNotOn":
                raise SmartChargeError(
                    "sessionNotActive", "Phiên sạc vừa kết thúc nên không đổi được giờ ngắt.", 409) from exc
            raise SmartChargeError(
                "timerNotExtended",
                f"Chưa đổi được hẹn giờ của ổ sạc; vẫn ngắt lúc {_vn_clock(previous)}.",
                503, True) from exc
        if verified is None:
            self.repository.append_audit(uid, "stop_at_unverified", session_id=session.session_id)
            raise SmartChargeError(
                "timerNotExtended",
                "Chưa xác nhận được hẹn giờ mới của ổ sạc. Xem giờ ngắt trên thẻ sạc.", 503, True)
        ends_at = getattr(verified, "timer_ends_at", None)
        device_stop = (datetime.fromtimestamp(float(ends_at), timezone.utc) if ends_at
                       else rearmed_at + timedelta(seconds=int(seconds)))
        session.effective_stop_at = min(device_stop, session.absolute_safety_stop_at)
        session.ai_stop_at = session.effective_stop_at
        started = session.relay_on_at or session.created_at
        session.predicted_duration_seconds = int((session.effective_stop_at - started).total_seconds())
        session.predicted_minutes = max(1, int(round(session.predicted_duration_seconds / 60)))
        session.hardware_timeout_seconds = int((session.effective_stop_at - session.created_at).total_seconds())
        # The session may have ended while the auto-off was re-armed (Stop on
        # another phone): never leave that outlet ON without a session.
        latest = self.repository.get_session(uid, session.session_id)
        if latest is None or latest.state != "active":
            self._settle_failed_raise(uid, session.session_id, binding, action="đổi giờ ngắt")
        session.updated_at = now
        session.version += 1
        try:
            self.repository.save_session(uid, session)
        except RuntimeError:
            self._settle_failed_raise(uid, session.session_id, binding, action="đổi giờ ngắt")
            raise
        self.repository.append_audit(uid, "stop_at_updated", session_id=session.session_id,
                                     previous=previous.isoformat(), stop_at=session.effective_stop_at.isoformat())
        self._emit_state_push(uid, session)
        return session

    def update_target(self, uid: str, session_id: str, target_soc) -> ChargingSession:
        """Change the target of a running target charge (QA 135, Pro).

        Lower: the server cuts at the new target on its next read. Higher:
        the Shelly auto-off (the ceiling that still switches off if the
        server is unreachable) is re-armed for the extra time through the
        same live safety checks as ON, and only a verified readback changes
        the target; otherwise the old target stays and the owner is told.
        Never past the session's absolute 10-hour limit.
        """
        self.require_feature(uid, "target_edit")
        try:
            target = float(target_soc)
        except (TypeError, ValueError):
            raise SmartChargeError("invalidSoc", "Mục tiêu không hợp lệ") from None
        if not math.isfinite(target) or not 1 <= target <= 100:
            raise SmartChargeError("invalidSoc", "Mục tiêu phải từ 1 đến 100%")
        target = float(round(target))
        session = self.repository.get_session(uid, session_id)
        if session is None or session.owner_uid not in (None, uid):
            raise SmartChargeError("sessionNotFound", "Không tìm thấy phiên sạc", 404)
        if session.state != "active":
            raise SmartChargeError("sessionNotActive", "Phiên sạc không còn chạy.", 409)
        if session.stop_mode != "target" or not session.model_wh_per_pct:
            raise SmartChargeError(
                "notTargetSession",
                "Chỉ sửa được mục tiêu của phiên sạc đến %. Phiên hẹn giờ tự ngắt theo thời gian.", 409)
        now = self.clock()
        current = float(session.estimated_soc if session.estimated_soc is not None else session.start_soc)
        if target < current + 2:
            raise SmartChargeError(
                "targetBelowCurrent",
                f"Mục tiêu phải cao hơn mức pin hiện tại (khoảng {round(current)}%) ít nhất 2%.")
        old = float(session.target_soc)
        if abs(target - old) < 0.5:
            return session
        power = float(session.average_power_w or 0)
        params = charge_model.ChargeParams(wh_per_pct=session.model_wh_per_pct,
                                           power_w=power if power > 0 else charge_model.DEFAULT_POWER_W)
        seconds_left = charge_model.estimate(params, current, target).seconds
        extended = None
        if target > old:
            safety_left = int((session.absolute_safety_stop_at - now).total_seconds())
            ceiling = min(charge_model.ceiling_seconds(seconds_left, self.max_minutes), safety_left)
            if ceiling < 60:
                raise SmartChargeError(
                    "safetyLimitReached",
                    "Phiên sạc đã gần giới hạn an toàn 7 giờ; không nâng thêm mục tiêu.", 409)
            if now + timedelta(seconds=ceiling) > session.effective_stop_at + timedelta(seconds=30):
                binding = self.session_binding(uid, session)
                extender = getattr(self.provider, "extend_timer", None)
                if binding is None or extender is None:
                    raise SmartChargeError("targetRaiseUnavailable",
                                           "Bộ sạc này chưa hỗ trợ nâng mục tiêu khi đang sạc.", 409)
                try:
                    extender(binding, int(ceiling))
                    rearmed_at = self.clock()
                    verified = self._read_until(
                        binding,
                        lambda s: (self._status_matches_device(s, binding.device_id) and s.relay is True
                                   and int(s.timer_remaining or 0) >= ceiling - 30),
                        5,
                    )
                except ProviderError as exc:
                    self.repository.append_audit(uid, "target_raise_failed", session_id=session.session_id,
                                                 error=exc.code)
                    if exc.code == "relayNotOn":
                        # QA 138: switched off meanwhile (target reached, Stop
                        # on another phone); the extension sent nothing.
                        raise SmartChargeError(
                            "sessionNotActive", "Phiên sạc vừa kết thúc nên không đổi được mục tiêu.", 409) from exc
                    raise SmartChargeError(
                        "timerNotExtended",
                        f"Chưa gia hạn được giới hạn an toàn của ổ sạc; mục tiêu giữ nguyên {round(old)}%.",
                        503, True) from exc
                if verified is None:
                    self.repository.append_audit(uid, "target_raise_unverified", session_id=session.session_id)
                    raise SmartChargeError(
                        "timerNotExtended",
                        f"Chưa xác nhận được giới hạn an toàn mới của ổ sạc; mục tiêu giữ nguyên {round(old)}%.",
                        503, True)
                ends_at = getattr(verified, "timer_ends_at", None)
                device_stop = (datetime.fromtimestamp(float(ends_at), timezone.utc) if ends_at
                               else rearmed_at + timedelta(seconds=int(ceiling)))
                session.effective_stop_at = min(device_stop, session.absolute_safety_stop_at)
                session.hardware_timeout_seconds = int(
                    (session.effective_stop_at - session.created_at).total_seconds())
                extended = binding
                # QA 138: the session may have ended while the auto-off was
                # being re-armed (target reached, Stop on another phone).
                latest = self.repository.get_session(uid, session.session_id)
                if latest is None or latest.state != "active":
                    self._settle_failed_raise(uid, session.session_id, extended)
        session.target_soc = target
        session.target_energy_wh = round(
            session.model_wh_per_pct * max(0.0, target - session.start_soc - session.soc_correction_pct), 2)
        session.ai_stop_at = now + timedelta(seconds=seconds_left)
        session.updated_at = now
        session.version += 1
        try:
            self.repository.save_session(uid, session)
        except RuntimeError:
            if extended is not None:
                self._settle_failed_raise(uid, session.session_id, extended)
            raise
        self.repository.append_audit(uid, "target_updated", session_id=session.session_id,
                                     previous=round(old), target=round(target))
        self._emit_state_push(uid, session)
        return session

    def _settle_failed_raise(self, uid: str, session_id: str, binding: DeviceBinding,
                             action: str = "đổi mục tiêu") -> None:
        """QA 138: the auto-off was re-armed but the session moved on before
        the save (it ended at the old target, or Stop ran elsewhere). Never
        leave that outlet ON without a running session: switch it OFF and
        read it back. A concurrent update of a still-running session is left
        alone (the server keeps cutting at the stored target)."""
        stored = self.repository.get_session(uid, session_id)
        if stored is not None and stored.state == "active":
            return
        self.repository.append_audit(uid, "target_raise_rolled_back", session_id=session_id)
        try:
            self.provider.turn_off(binding)
            off = self._read_until(binding, lambda s: s.relay is False, 5)
        except ProviderError:
            off = None
        if off is None:
            self.repository.append_audit(uid, "target_raise_off_unverified", session_id=session_id)
            raise SmartChargeError(
                "relayUnverified",
                "Phiên sạc đã kết thúc nhưng chưa xác minh được ổ đã tắt. Hãy bấm Dừng sạc hoặc rút phích.",
                503, True)
        raise SmartChargeError("sessionNotActive",
                               f"Phiên sạc vừa kết thúc trước khi {action}; ổ sạc đã tắt.", 409)

    def confirm_actual_soc(self, uid: str, session_id: str, actual_soc: float,
                           odo_km: float | None = None, *,
                           ridden_since_charge: bool = False) -> ChargingSession:
        """Record the % the user read on the scooter and learn from it.

        QA 148: a reading taken after riding is not the end of this charge. It is
        kept in the history but never trained on.
        """
        if not math.isfinite(actual_soc) or not 0 <= actual_soc <= 100:
            raise SmartChargeError("invalidSoc", "% pin thực tế phải từ 0 đến 100")
        session = self.repository.get_session_or_charge_log(uid, session_id)
        if session is None:
            raise SmartChargeError("sessionNotFound", "Không tìm thấy phiên sạc", 404)
        if session.state in NONTERMINAL_SESSION_STATES:
            raise SmartChargeError("sessionNotFinished",
                                   "Phiên sạc chưa kết thúc; hãy nhập % sau khi sạc xong.", 409)
        now = self.clock()
        ended = session.stopped_at or session.updated_at
        if (now - ended).total_seconds() > CONFIRMATION_WINDOW_DAYS * 86400:
            raise SmartChargeError("confirmationExpired",
                                   "Chỉ nhập được % thực tế trong 7 ngày sau khi sạc.", 409)
        if actual_soc < session.start_soc - 5:
            raise SmartChargeError("invalidSoc", "% sau khi sạc không thể thấp hơn % lúc bắt đầu.")
        estimated = session.estimated_soc
        session.actual_end_soc = float(actual_soc)
        session.soc_error = (round(float(estimated) - float(actual_soc), 1)
                             if estimated is not None and not ridden_since_charge else None)
        if odo_km is not None and math.isfinite(odo_km) and 0 <= odo_km <= 999999:
            session.end_odo_km = float(odo_km)
        gain = session.actual_end_soc - session.start_soc
        if gain > 0 and session.energy_used_wh > 0:
            session.wh_per_soc_percent = round(session.energy_used_wh / gain, 2)
        session.end_soc_source = "user"
        decision = ("ridden_after_charge" if ridden_since_charge
                    else self._learn_from_confirmation(uid, session))
        session.training_eligible = decision == "queued"
        session.training_state = "queued" if decision == "queued" else "skipped"
        session.training_reason = decision
        session.updated_at = now
        session.version += 1
        self.repository.save_session(uid, session)
        self.repository.upsert_charge_log(uid, session)
        self.repository.append_audit(uid, "actual_soc_confirmed", session_id=session.session_id,
                                     decision=decision)
        if session.end_odo_km is not None and session.vehicle_id:
            try:
                self.add_battery_reading(uid, session.vehicle_id, {
                    "soc": session.actual_end_soc, "odoKm": session.end_odo_km,
                    "source": "charge_end", "sessionId": session.session_id,
                    "at": ended.isoformat()}, with_status=False)
            except Exception:
                pass  # the reading is optional; the confirmation is saved
        return session

    def _learn_from_confirmation(self, uid: str, session: ChargingSession) -> str:
        """Queue the owner's reading for the next training (Task 127)."""
        decision = self.queue_charge_label(uid, session, label_source="user")
        if decision == "queued":
            sample_wh = charge_model.wh_per_pct_sample(session.energy_used_wh, session.start_soc,
                                                       float(session.actual_end_soc or 0))
            self.repository.save_training_sample(uid, session, {
                "state": "queued",
                "trainingDecision": decision,
                "eligibleForTargetTraining": True,
                "socGain": float(session.actual_end_soc or 0) - session.start_soc,
                "energyWh": session.energy_used_wh,
                "whPerPct": sample_wh,
                "socError": session.soc_error,
                "telemetryCoverage": session.telemetry_coverage,
            })
        return decision


    def ingest_personal_session(self, uid: str, session_id: str) -> dict:
        session = self.repository.get_session_or_charge_log(uid, session_id)
        if session is None:
            raise SmartChargeError("sessionNotFound", "Không tìm thấy phiên sạc", 404)
        self._owned_vehicle(uid, session.vehicle_id)
        decision = evaluate_training(session)
        session.training_eligible = decision.eligible
        session.training_state = "pending" if decision.eligible else "skipped"
        session.training_reason = decision.reason
        if decision.eligible or decision.power_eligible:
            self._update_personal_calibration(uid, session, decision)
        else:
            self.repository.save_session(uid, session)
            self.repository.upsert_charge_log(uid, session)
            self._emit_push(uid, session)
        profile = self.repository.get_personal_profile(uid, session.vehicle_id)
        return {
            "sessionId": session_id,
            "state": session.training_state,
            "reason": session.training_reason,
            "profileVersion": profile.profile_version if profile else None,
        }

    def record_telemetry(self, uid: str, session_id: str, payload: dict) -> dict:
        # Resolve the requested session explicitly. Using the account-wide
        # first active session drops telemetry when two distinct Shellys are
        # charging different vehicles concurrently.
        session = self.repository.get_session(uid, session_id)
        if session is None or session.state not in NONTERMINAL_SESSION_STATES:
            raise SmartChargeError("sessionNotFound", "Không tìm thấy phiên sạc đang hoạt động", 404)
        now = self.clock()
        last = self._last_telemetry_at.get(session_id)
        # Ingest every meter sample in memory so SOC keeps advancing between
        # durable checkpoints. Only retain one compact chart sample per minute.
        sample_due = (
            last is None
            or (now - last).total_seconds() >= 60
            or payload.get("relay") is False
        )
        self._ingest_energy(session, float(payload.get("energyWh") or 0))
        relay_value = payload.get("relay")
        relay_on = True if relay_value is None else bool(relay_value)
        point = {
            "sessionId": session_id,
            "timestamp": now.isoformat(),
            "elapsedSeconds": max(0, int((now - session.created_at).total_seconds())),
            "powerAverageW": float(payload.get("powerW") or 0),
            "powerMinimumW": float(payload.get("powerW") or 0),
            "powerMaximumW": float(payload.get("powerW") or 0),
            "voltageV": float(payload.get("voltageV") or 0),
            "currentA": float(payload.get("currentA") or 0),
            "temperatureC": payload.get("temperatureC"),
            "shellyTemperatureC": payload.get("shellyTemperatureC", payload.get("temperatureC")),
            "batteryTemperatureC": payload.get("batteryTemperatureC"),
            "energyWh": float(payload.get("energyWh") or 0),
            "estimatedSoc": session.estimated_soc,
            "socSource": session.soc_estimate_source or "unavailable",
            "targetSoc": session.target_soc,
            "relay": relay_on,
            "timerRemainingSeconds": int(payload.get("timerRemainingSeconds") or 0),
            "transport": str(payload.get("transport") or session.transport),
            "quality": "good",
            "expireAt": now + timedelta(days=365),
        }
        # Compact samples live on the runtime session and are checkpointed
        # once per minute; counting them avoids a Firestore read/write pair on
        # every status sample.
        count = len(session.telemetry_samples)
        expected = max(1, math.ceil(max(1, point["elapsedSeconds"]) / 30))
        session.telemetry_coverage = min(1.0, count / expected)
        session.shelly_temperature_c = _optional_float(point.get("shellyTemperatureC"))
        session.battery_temperature_c = _optional_float(point.get("batteryTemperatureC"))
        session.average_power_w = _running_average(session.average_power_w, point["powerAverageW"], count)
        session.peak_power_w = max(session.peak_power_w or 0, point["powerMaximumW"])
        session.average_voltage_v = _running_average(session.average_voltage_v, point["voltageV"], count)
        session.average_current_a = _running_average(session.average_current_a, point["currentA"], count)
        if sample_due:
            sample = {
                "t": int(now.timestamp()),
                "elapsed_s": point["elapsedSeconds"],
                "v": point["voltageV"],
                "a": point["currentA"],
                "p": point["powerAverageW"],
                "e_wh": point["energyWh"],
                "temp_shelly": point.get("shellyTemperatureC"),
                "temp_bat": point.get("batteryTemperatureC"),
                "est_soc": point.get("estimatedSoc"),
                "relay": point["relay"],
                "transport": point["transport"],
            }
            session.telemetry_samples = [*session.telemetry_samples[-599:], sample]
            self._last_telemetry_at[session_id] = now
        session.updated_at = now
        if not relay_on:
            state, stop_reason = (("cancelled", "manual") if session.state == "stopping"
                                  else self._relay_off_outcome(session, now))
            self._finalize_relay_off(uid, session, state, stop_reason, now,
                                     meter_energy_wh=float(payload.get("energyWh", 0)))
        else:
            self._checkpoint_session(uid, session)
        return {"recorded": sample_due, "coverage": session.telemetry_coverage}

    def _checkpoint_session(self, uid: str, session: ChargingSession, *, force: bool = False) -> bool:
        """Persist one compact runtime snapshot at most once per minute."""
        now = self.clock()
        last = self._last_checkpoint_at.get(session.session_id)
        terminal = session.state not in NONTERMINAL_SESSION_STATES
        if not force and not terminal and last and (now - last).total_seconds() < 60:
            return False
        self.repository.save_session(uid, session)
        self._last_checkpoint_at[session.session_id] = now
        return True


    def _update_personal_calibration(self, uid: str, session: ChargingSession, decision) -> None:
        profile = self.repository.get_personal_profile(uid, session.vehicle_id)
        if profile is None or not profile.consent_enabled or not (
            decision.eligible or decision.power_eligible
        ):
            return
        if self.repository.training_sample_processed(
            uid, session.session_id, session.vehicle_id
        ):
            return
        # Build the next calibration on a copy.  The currently promoted
        # profile remains untouched until the candidate has passed validation.
        calibrated = update_profile(deepcopy(profile), session, decision, self.clock())
        sample = {
            "state": "candidate",
            "eligibleForTargetTraining": decision.eligible,
            "interrupted": session.state != "completed",
            "durationSeconds": max(0, int(((session.stopped_at or session.updated_at) - session.created_at).total_seconds())),
            "predictedMinutes": session.predicted_minutes,
            "socGain": decision.actual_soc_gain,
            "energyWh": session.energy_used_wh,
            "telemetryCoverage": session.telemetry_coverage,
            "qualityScore": decision.quality_score,
            "coveredSocBands": list(decision.covered_bands),
            "targetReached": session.actual_end_soc is not None and session.actual_end_soc >= session.target_soc,
        }
        if decision.eligible:
            rows = self.repository.training_samples(uid, session.vehicle_id)
            # The current sample is not persisted yet, so include it in the
            # held-out validation set explicitly and keep provenance immutable.
            rows = [*rows, {**sample, "sessionId": session.session_id}]
            _candidate_profile, candidate = self.model_registry.build_candidate(
                calibrated,
                uid,
                session.vehicle_id,
                rows,
                session.model_version,
                source_session_id=session.session_id,
            )
            promotion = self.model_registry.promote_or_reject(
                _candidate_profile, candidate
            )
            if promotion.status == "promoted":
                profile = calibrated
                profile.profile_version = promotion.candidate.profile_version
                profile.adapter_version = f"personal-v{profile.profile_version}"
                profile.active = profile.valid_sessions >= 3
                profile.base_model_version = session.model_version
                self.repository.save_personal_profile(profile)
                sample["state"] = "trained"
                sample["trainingDecision"] = "promoted"
                session.training_state = "trained"
                session.training_reason = (
                    "partial_curve" if session.state != "completed" else "completed_curve"
                )
            else:
                sample["state"] = "rejected"
                sample["trainingDecision"] = promotion.reason
                session.training_state = "rejected"
                session.training_reason = promotion.reason
        else:
            # Power/energy-only calibration is allowed without an end-SOC
            # target label, but it must never promote an ETA model.
            self.repository.save_personal_profile(calibrated)
            sample["state"] = "power_only"
            session.training_state = "power_only"
            session.training_reason = "power_and_energy_only"
        self.repository.save_training_sample(uid, session, sample)
        self.repository.save_session(uid, session)
        self.repository.upsert_charge_log(uid, session)
        if decision.eligible and session.training_state == "trained" and profile.valid_sessions >= 5:
            self.repository.enqueue_personal_training(uid, session.vehicle_id, session.session_id)

    def _owned_vehicle(self, uid: str, vehicle_id: str) -> dict:
        vehicle = self.repository.vehicle_for_owner(uid, vehicle_id)
        if vehicle is None:
            raise SmartChargeError("vehicleForbidden", "Xe không thuộc tài khoản này", 403)
        return vehicle

    def _prediction_payload(self, payload: dict, vehicle: dict) -> dict:
        result = dict(payload)
        # Identity and capacity provenance come from the owned vehicle record,
        # never from ownerUid supplied by a client.
        result.pop("ownerUid", None)
        for key in ("nominalCapacityWh", "stateOfHealth", "vinfastModelId"):
            if vehicle.get(key) is not None:
                result[key] = vehicle[key]
        # Onboarding stores placeholder SoH (100%) so the vehicle can be
        # created immediately.  Do not let that unverified value influence
        # physics ETA or personal calibration; legacy records without the
        # provenance flag retain their historical behavior.
        if vehicle.get("hasSohData") is False:
            result.pop("stateOfHealth", None)
        # QA 148: the vehicle record decides, as the comment above says. An older
        # app could send a capacity the catalog has since corrected.
        if vehicle.get("nominalCapacityWh"):
            result["estimatedCapacityWh"] = vehicle["nominalCapacityWh"]
        return result

    def _ingest_energy(self, session: ChargingSession, meter_energy_wh: float) -> None:
        """Accumulate Shelly's lifetime meter without losing energy on reset."""
        reading = max(0.0, float(meter_energy_wh or 0))
        if session.baseline_energy_wh is None:
            session.baseline_energy_wh = reading
            session.last_meter_energy_wh = reading
            return
        last = (session.last_meter_energy_wh
                if session.last_meter_energy_wh is not None
                else session.baseline_energy_wh)
        if reading >= last:
            session.energy_used_wh = max(0.0, session.energy_used_wh) + reading - last
            session.last_meter_energy_wh = reading
        else:
            threshold = max(25.0, abs(last) * .20)
            if reading < last - threshold:
                session.last_meter_energy_wh = reading
                session.baseline_energy_wh = reading
                session.energy_quality = "meter_reset"
        if session.model_wh_per_pct:
            session.estimated_stored_energy_wh = session.energy_used_wh * charge_model.DEFAULT_EFFICIENCY
            params = charge_model.ChargeParams(wh_per_pct=session.model_wh_per_pct, power_w=1)
            session.estimated_soc = charge_model.soc_after(params, session.start_soc, session.energy_used_wh)
            if session.soc_correction_pct and session.target_energy_wh:
                # Reaches the target exactly when the corrected energy is in.
                share = min(1.0, session.energy_used_wh / session.target_energy_wh)
                session.estimated_soc = min(100.0, max(
                    session.start_soc, session.estimated_soc + session.soc_correction_pct * share))
            if session.stop_mode == "target" and session.target_soc >= charge_model.FULL_TARGET_PCT:
                # QA 148: only the charger's full signal says 100 %.
                session.estimated_soc = min(charge_model.FULL_TARGET_PCT - 1, session.estimated_soc)
            session.soc_estimate_source = "shelly_energy"
            session.soc_estimate_quality = "live" if session.energy_quality == "good" else "partial"
            session.soc_estimation_version = 3
            return
        capacity = session.effective_capacity_wh or session.nominal_capacity_wh
        if capacity is None or capacity <= 0:
            session.estimated_soc = None
            session.estimated_stored_energy_wh = None
            session.soc_estimate_source = "unavailable"
            session.soc_estimate_quality = "unavailable"
            session.soc_estimation_version = 2
            return
        efficiency = min(.98, max(.65, session.charging_efficiency or .90))
        stored = session.energy_used_wh * efficiency
        session.estimated_stored_energy_wh = stored
        session.estimated_soc = min(100.0, max(session.start_soc,
            session.start_soc + stored / capacity * 100))
        session.soc_estimate_source = "shelly_energy"
        session.soc_estimate_quality = "live" if session.energy_quality == "good" else "partial"
        session.soc_estimation_version = 2

    # ----------------------------------------------------- QA 167 anomalies

    def _anomaly_setup(self, uid: str, session: ChargingSession, vehicle: dict, wh_per_pct) -> None:
        """One reference read per session: what this vehicle normally does,
        unless the owner turned learning off (then the session's own baseline)."""
        try:
            learn, reference = True, None
            if session.vehicle_id and session.vehicle_id != "manual":
                profile = self.repository.get_personal_profile(uid, session.vehicle_id)
                learn = profile is None or profile.consent_enabled
                reference = self.repository.get_charge_reference(uid, session.vehicle_id) if learn else None
            settings = charge_anomaly.clean_settings(
                self.repository.get_charge_monitor(uid, session.vehicle_id)
                if session.vehicle_id and session.vehicle_id != "manual" else None)
            session.anomaly_state = {
                "ref": {"values": charge_anomaly.reference_values(reference)},
                "ctx": {"startedAt": session.created_at.timestamp(), "startSoc": session.start_soc,
                        "trust": session.gauge_trust_level or "low", "whPerPct": _optional_float(wh_per_pct),
                        "ratedW": _optional_float((vehicle or {}).get("chargerRatedW")),
                        "warningsLive": (charge_anomaly.warnings_live(reference, anomaly_warnings_enabled())
                                         and settings["warnings"]),
                        "sensitivity": settings["sensitivity"], "settings": settings,
                        "learn": bool(learn) and session.vehicle_id not in (None, "", "manual")},
            }
        except Exception:
            session.anomaly_state = {}  # never blocks a charge; hard limits still apply

    def _anomaly_step(self, uid: str, session: ChargingSession, status) -> list[tuple[str, float, str]]:
        state = dict(session.anomaly_state or {})
        if not state.get("ctx"):
            return []
        read = {"relay": status.relay, "powerW": status.power_w, "voltageV": status.voltage_v,
                "tempC": status.temperature_c, "energyWh": session.energy_used_wh,
                "minuteWh": getattr(status, "energy_minute_wh", None),
                "minuteTs": getattr(status, "minute_ts", None), "errors": getattr(status, "errors", ())}
        try:
            detector, raised = charge_anomaly.step(state.get("det"), read, state.get("ref"), state["ctx"],
                                                   self.clock().timestamp())
        except Exception:
            return []
        state["det"] = detector
        session.anomaly_state = state
        if not raised:
            return []
        cuts = []
        for event in raised:
            if event["level"] == "alarm" and event["kind"] in charge_anomaly.CUT_KINDS:
                event["action"] = "cut"
                cuts.append(("anomaly_" + event["kind"], float(event.get("observed") or 0.0), event["message"]))
            elif event["level"] == "alarm":
                event["action"] = "notified"
                self._emit_anomaly_push(uid, session, event)
            elif event["level"] == "warning" and not event.get("shadow"):
                # QA 168: the owner's kinds and quiet hours (warnings only).
                settings = state["ctx"].get("settings")
                local = self.clock().astimezone(VN_TZ)
                if not charge_anomaly.wanted(settings, event["kind"]):
                    event["action"] = "muted"
                elif charge_anomaly.in_quiet_hours(settings, local.hour * 60 + local.minute):
                    event["action"] = "quiet"
                else:
                    event["action"] = "notified"
                    self._emit_anomaly_push(uid, session, event)
        session.anomaly_events = list(detector.get("events", {}).values())[-charge_anomaly.EVENTS_MAX:]
        if not cuts:
            self.repository.save_session(uid, session)  # the cut path saves it
        return cuts

    def _emit_anomaly_push(self, uid: str, session: ChargingSession, event: dict) -> None:
        notifier = getattr(self, "anomaly_alert", None)
        if not notifier:
            return
        payload = dict(event)

        def deliver():
            try:
                notifier(uid, session_id=session.session_id, vehicle_id=session.vehicle_id, event=payload)
            except Exception:
                pass  # a notice only; the charge and the cut never depend on it

        threading.Thread(target=deliver, name="smart-charge-anomaly-push", daemon=True).start()

    def _anomaly_finish(self, uid: str, session: ChargingSession) -> None:
        """The process and the score parts; the vehicle's reference learns
        from every session without an alarm (charge_anomaly.update_reference)."""
        state = session.anomaly_state or {}
        if not state.get("ctx") or float(session.energy_used_wh or 0) < 30:
            return
        try:
            events = list(session.anomaly_events or [])
            session.anomaly_report = charge_anomaly.session_report(
                session.telemetry_samples, events, state.get("ref"))
            if state["ctx"].get("learn") and session.energy_quality == "good":
                stored = self.repository.get_charge_reference(uid, session.vehicle_id)
                normal = all(item.get("level") != "alarm" for item in events)
                self.repository.save_charge_reference(uid, session.vehicle_id, charge_anomaly.update_reference(
                    stored, session.anomaly_report["features"], normal=normal, at=self.clock().isoformat()))
        except Exception:
            pass  # a report only; the terminal state is what matters

    def charge_report(self, uid: str, session_id: str) -> dict:
        """QA 167: anomalies of one charge for every plan; the process, its
        features and the score for Pro/Ultra (``full``)."""
        session = self.repository.get_session(uid, session_id)
        if session is None:
            raise SmartChargeError("sessionNotFound", "Không tìm thấy phiên sạc", 404)
        events = list(session.anomaly_events or [])
        entitlements = getattr(self, "entitlements", None)
        full = entitlements is None or entitlements.allows(uid, "charge_report")
        out = {"sessionId": session_id, "level": charge_anomaly.live_level(events), "events": events,
               "full": full, "available": bool(session.anomaly_state or session.anomaly_report)}
        samples = session.telemetry_samples or self.repository.session_samples(uid, session_id)
        if not full or not samples:
            return out
        state = session.anomaly_state or {}
        ref = state.get("ref")
        efficiency = {}
        learned = self.learned_profile(uid, session.vehicle_id) if session.vehicle_id not in (None, "manual") else None
        end = _optional_float(session.actual_end_soc)
        gain = (end - float(session.start_soc)) if end is not None else None
        if learned is not None and learned.wh_per_pct and gain and gain >= 20 and session.energy_used_wh:
            points = charge_anomaly.GAUGE_SIGMA_PTS.get(session.gauge_trust_level or "low", 6.8)
            efficiency = {"wh_per_pct_obs": float(session.energy_used_wh) / gain,
                          "wh_per_pct_ref": float(learned.wh_per_pct),
                          "wh_sigma_pct": 100.0 * points / gain}
        report = charge_anomaly.session_report(samples, events, ref, **efficiency)
        habits = None
        if session.vehicle_id not in (None, "manual"):
            try:
                habits = self.charge_assessment(uid, session.vehicle_id).get("score")
            except Exception:
                habits = None
        parts = dict(report["components"], habits=habits)
        out.update({"phases": report["phases"], "features": report["features"], "components": parts,
                    "score": charge_anomaly.overall(parts, events),
                    "shadow": not bool((state.get("ctx") or {}).get("warningsLive"))})
        return out

    def charge_monitor(self, uid: str, vehicle_id: str) -> dict:
        """QA 168 Giám sát sạc: status, the vehicle's normal, recent events
        (every plan) and the scores of recent charges (Pro/Ultra)."""
        self._owned_vehicle(uid, vehicle_id)
        profile = self.repository.get_personal_profile(uid, vehicle_id)
        learn = profile is None or profile.consent_enabled
        reference = self.repository.get_charge_reference(uid, vehicle_id) or {}
        settings = charge_anomaly.clean_settings(self.repository.get_charge_monitor(uid, vehicle_id))
        evaluated = int(reference.get("evaluated") or 0)
        values = charge_anomaly.reference_values(reference)
        sessions = [s for s in self.repository.history(uid, limit=60)
                    if s.vehicle_id == vehicle_id and float(s.energy_used_wh or 0) >= 30][:30]
        events = []
        for session in sessions:
            for event in session.anomaly_events or []:
                if event.get("level") in ("warning", "alarm"):
                    events.append({**event, "sessionId": session.session_id,
                                   "at": session.created_at.isoformat() if session.created_at else None})
        active = next((s for s in self.repository.active_sessions(uid) if s.vehicle_id == vehicle_id), None)
        entitlements = getattr(self, "entitlements", None)
        full = entitlements is None or entitlements.allows(uid, "charge_report")
        out = {
            "vehicleId": vehicle_id, "settings": settings, "full": full,
            "status": {"evaluated": evaluated, "required": charge_anomaly.SHADOW_SESSIONS,
                       "learning": evaluated < charge_anomaly.SHADOW_SESSIONS,
                       "globalEnabled": anomaly_warnings_enabled(), "learningAllowed": learn,
                       "warningsLive": charge_anomaly.warnings_live(reference, anomaly_warnings_enabled())
                       and settings["warnings"],
                       "charging": active is not None,
                       "activeLevel": charge_anomaly.live_level(active.anomaly_events or []) if active else None,
                       "epoch": reference.get("epoch"), "resetReason": reference.get("resetReason"),
                       "resetAt": reference.get("resetAt")},
            "reference": {key: round(value, 2) if isinstance(value, float) else value
                          for key, value in values.items()},
            "events": events[:20],
        }
        if full:
            habits = None
            try:
                habits = self.charge_assessment(uid, vehicle_id).get("score")
            except Exception:
                habits = None
            scores = []
            for session in sessions[:10]:
                report = session.anomaly_report
                if not report:
                    samples = session.telemetry_samples or self.repository.session_samples(uid, session.session_id)
                    if not samples:
                        continue
                    report = charge_anomaly.session_report(samples, list(session.anomaly_events or []),
                                                           (session.anomaly_state or {}).get("ref"))
                parts = dict(report.get("components") or {}, habits=habits)
                score = charge_anomaly.overall(parts, list(session.anomaly_events or []))
                if score["score"] is None:
                    continue
                scores.append({"sessionId": session.session_id,
                               "at": session.created_at.isoformat() if session.created_at else None,
                               **score, "components": parts})
            averages = {}
            for key in ("normal", "habits", "efficiency", "monitoring"):
                numbers = [item["components"][key] for item in scores if item["components"].get(key) is not None]
                averages[key] = round(sum(numbers) / len(numbers), 1) if numbers else None
            numbers = [item["score"] for item in scores]
            out["scores"] = {"items": scores, "average": round(sum(numbers) / len(numbers)) if numbers else None,
                             "components": averages}
        return out

    def set_charge_monitor(self, uid: str, vehicle_id: str, body: dict) -> dict:
        self._owned_vehicle(uid, vehicle_id)
        settings = charge_anomaly.clean_settings(body)
        self.repository.save_charge_monitor(uid, vehicle_id, settings)
        return {"settings": settings}

    def reset_charge_reference(self, uid: str, vehicle_id: str, reason: str) -> dict:
        """The owner changed the charger or added a battery: learn again."""
        if reason not in {"charger", "battery"}:
            raise SmartChargeError("badRequest", "Lý do không hợp lệ", 400)
        reference = charge_anomaly.reset_reference(self.repository.get_charge_reference(uid, vehicle_id),
                                                   reason=reason, at=self.clock().isoformat())
        self.repository.save_charge_reference(uid, vehicle_id, reference)
        return {"epoch": reference["epoch"], "reason": reason}

    def _apply_safety(self, uid: str, binding: DeviceBinding, status,
                      sessions: list[ChargingSession] | None = None) -> None:
        if not self._status_matches_device(status, binding.device_id):
            return
        if status.relay is False:
            self._unsafe_samples.pop((uid, binding.device_id), None)
            return
        p = self.safety_policy
        violations: list[tuple[str, float, str]] = []
        if status.current_a >= p.cutoff_current_a:
            violations.append(("over_current", status.current_a, "Dòng điện vượt ngưỡng an toàn"))
        if status.power_w >= p.cutoff_power_w:
            violations.append(("over_power", status.power_w, "Công suất vượt ngưỡng an toàn"))
        if status.temperature_c is not None and status.temperature_c >= p.cutoff_temperature_c:
            violations.append(("over_temperature", status.temperature_c, "Nhiệt độ vượt ngưỡng an toàn"))
        if status.voltage_v and not p.cutoff_voltage_min_v <= status.voltage_v <= p.cutoff_voltage_max_v:
            violations.append(("unsafe_voltage", status.voltage_v, "Điện áp ngoài ngưỡng an toàn"))
        safety_key = (uid, binding.device_id)
        # Attach safety events to the session using this physical relay. An
        # account may have multiple vehicles charging concurrently.
        session = None
        if sessions is not None:
            session = next((s for s in sessions if s.device_id == binding.device_id), None)
            # QA 135: a night charge has stricter limits (60 °C, unusual
            # power, far past its prediction). Checked where the session is
            # already at hand (worker, /live): no extra read per poll.
            night = night_violation(session, status, self.clock()) if session is not None else None
            if night is not None:
                violations.append(night)
            # QA 167: compare with this vehicle's normal charging; the
            # dangerous alarms come back as violations and cut at once.
            if session is not None and session.state == "active":
                violations.extend(self._anomaly_step(uid, session, status))
        elif violations:
            session = self.repository.current_session(uid, device_id=binding.device_id)
        # The bad-sample streak lives on the session too (Task 126): the API
        # replicas and the worker each saw only their own in-memory count.
        stored = session.unsafe_samples if session is not None else 0
        count = max(self._unsafe_samples.get(safety_key, 0), stored) + 1 if violations else 0
        self._unsafe_samples[safety_key] = count
        if session is not None and session.unsafe_samples != count:
            session.unsafe_samples = count
            if not violations:
                self.repository.save_session(uid, session)
        if not violations:
            return
        if not session:
            return
        kind, value, message = violations[0]
        if not session.safety_events or session.safety_events[-1].kind != kind:
            session.safety_events.append(SmartChargeSafetyEvent(kind, "critical", message, value))
            self.repository.save_session(uid, session)
        night_kinds = [v for v in violations if v[0].startswith("night_")]
        anomaly_kinds = [v for v in violations if v[0].startswith("anomaly_")]
        if (count >= p.consecutive_samples or any(v[0] == "night_overtime" for v in night_kinds)
                or anomaly_kinds):
            reason = ("night_safety_cutoff" if night_kinds and len(night_kinds) == len(violations)
                      else "anomaly_cutoff" if anomaly_kinds and len(anomaly_kinds) == len(violations)
                      else "safety_cutoff")
            self._backup_stop_session(uid, session, state="interrupted", stop_reason=reason)
            if session.state in NONTERMINAL_SESSION_STATES:
                raise SmartChargeError("relayUnverified", "Không xác minh được OFF an toàn", 503)

    def manual_on(
        self,
        uid: str,
        duration_seconds: int,
        idempotency_key: str,
        vehicle_id: str = "manual",
        current_soc: float = 0,
        *,
        expected_device_id: str | None = None,
        target_soc: float | None = None,
        stop_at: datetime | None = None,
    ) -> ChargingSession:
        """Manual ON is permitted only with a device-side safety timer.

        [target_soc] is display/estimate context only (Task 122): the device
        timer alone decides when the relay switches off. With [stop_at] (QA
        140, "ngắt lúc 9:30") the timer length is taken from that clock time
        right before ON, so the outlet switches off at it, not a few seconds
        of checks later.
        """
        timer = _StageTimer()
        if stop_at is not None:
            duration_seconds = self._seconds_until(stop_at)
        duration_seconds = int(duration_seconds)
        timed_max = min(self.max_minutes, TIMED_MAX_MINUTES)
        if duration_seconds < 5 or duration_seconds > timed_max * 60:
            raise SmartChargeError("unsafeDuration", "Một phiên sạc theo giờ dài tối đa 7 giờ.")
        if not idempotency_key or len(idempotency_key) > 160:
            raise SmartChargeError("invalidIdempotencyKey", "Thiếu Idempotency-Key")
        # Independent reads (Firestore nam5 is ~0.2 s away) run together; the
        # decisions below keep their original order and meaning (Task 123).
        # Active sessions are read per account and filtered by device after
        # the binding is known, so the binding read joins the same round.
        checks = _parallel({
            "binding": lambda: self.binding(uid, vehicle_id if vehicle_id != "manual" else None),
            "vehicle": (lambda: self._owned_vehicle(uid, vehicle_id)) if vehicle_id != "manual" else (lambda: {}),
            "existing": lambda: self.repository.get_by_idempotency(uid, idempotency_key),
            "active": lambda: self.repository.active_sessions(uid),
            # Same round as the checks above: no extra wait before ON.
            "learned": (lambda: self.learned_profile(uid, vehicle_id)) if vehicle_id != "manual" else (lambda: None),
        })
        binding = checks["binding"].result()
        if not binding:
            raise SmartChargeError("notConfigured", "Shelly chưa được kết nối", 404)
        if expected_device_id is not None and (not isinstance(expected_device_id, str) or
                not expected_device_id.strip() or
                self.repository._device_owner_doc_id(expected_device_id) != self.repository._device_owner_doc_id(binding.device_id)):
            raise SmartChargeError("bindingChanged", "Liên kết đã thay đổi; hãy xác nhận yêu cầu mới", 409)
        vehicle = checks["vehicle"].result()
        existing = checks["existing"].result()
        if existing:
            return existing
        if any(active.device_id == binding.device_id for active in checks["active"].result()):
            raise SmartChargeError("activeSessionConflict", "Đang có một phiên sạc hoạt động", 409)
        if not self.provider.supports_device_timer:
            raise SmartChargeError("providerTimerUnsupported", "Provider chưa hỗ trợ timer trên thiết bị", 503)
        timer.mark("checks")
        before, on_context = self._prepare_energize(binding)
        timer.mark("prepare")
        now = self.clock()
        if stop_at is not None:
            duration_seconds = self._seconds_until(stop_at)
            if duration_seconds < 5 or duration_seconds > timed_max * 60:
                raise SmartChargeError("unsafeDuration", "Giờ ngắt phải sau bây giờ và trong vòng 7 giờ")
        session = ChargingSession(
            session_id=str(uuid.uuid4()),
            device_id=binding.device_id,
            vehicle_id=vehicle_id or "manual",
            state="arming",
            strategy="manual_timed",
            start_soc=max(0, min(100, float(current_soc))),
            target_soc=_display_target_soc(current_soc, target_soc),
            predicted_minutes=max(1, int(round(duration_seconds / 60))),
            predicted_duration_seconds=duration_seconds,
            prediction_source="manual_timer",
            prediction_confidence=None,
            model_key="none",
            model_version="manual",
            runtime_health="not_applicable",
            created_at=now,
            updated_at=now,
            ai_stop_at=now + timedelta(seconds=duration_seconds),
            effective_stop_at=now + timedelta(seconds=duration_seconds),
            absolute_safety_stop_at=now + timedelta(minutes=timed_max),
            idempotency_key=idempotency_key,
            estimated_soc=max(0, min(100, float(current_soc))),
            baseline_energy_wh=before.energy_wh,
            last_meter_energy_wh=before.energy_wh,
            charging_efficiency=.90,
            capacity_source="vehicle_catalog" if vehicle else None,
            soc_estimate_source=("shelly_energy"
                                 if _optional_float(vehicle.get("nominalCapacityWh")) else "unavailable"),
            soc_estimate_quality=("live"
                                  if _optional_float(vehicle.get("nominalCapacityWh")) else "unavailable"),
            soc_estimation_version=2,
            owner_uid=uid,
            nominal_capacity_wh=_optional_float(vehicle.get("nominalCapacityWh")),
            state_of_health=_optional_float(vehicle.get("stateOfHealth")),
            safety_policy_version=self.safety_policy.version,
            # QA 146: the live % of a timed charge uses what this vehicle
            # learned; the timer alone still decides when it stops.
            model_wh_per_pct=_timed_wh_per_pct(checks["learned"], vehicle),
            carried_offset_pct=_carried_offset(checks["learned"]),
        )
        # QA 166: where the start % came from and how old it was.
        session.start_soc_source, session.start_soc_age_min = start_reading_provenance(
            vehicle, session.start_soc, now)
        self._anomaly_setup(uid, session, vehicle, session.model_wh_per_pct)
        # Device lock + new session row in one transaction (was two).
        if not self.repository.claim_device_and_create_session(uid, session):
            raise SmartChargeError("activeSessionConflict", "Shelly đang được dùng bởi một phiên khác", 409)
        timer.mark("claim")
        try:
            self._send_on(binding, duration_seconds, on_context)
            session.relay_on_at = self.clock()
            timer.mark("on")
            # The dispatch gate already spaces the readback >=1.1s after ON.
            # Cloud status from East Asia can lag several seconds and the
            # reads are about 1-2.4 s apart (four cover only about 5 s, and
            # a real start failed that way): read again, as the target start
            # does (never resend ON) before declaring the timer unverified.
            status = self._read_until(
                binding,
                lambda current: (self._status_matches_device(current, binding.device_id)
                                 and current.relay is True and current.timer_remaining > 0),
                ON_READBACK_ATTEMPTS,
            )
            if status is None:
                raise ProviderError("timerNotArmed", "Không xác minh được safety timer")
            timer.mark("readback")
            self._anchor_stop_to_device_timer(session, status, duration_seconds=duration_seconds, manual=True)
            session.state = "active"
            session.relay_verified = True
            session.timer_verified = True
            session.updated_at = self.clock()
            session.version += 1
            self._commit_started_session(uid, session, binding)
            timer.mark("save")
            self.repository.append_audit(uid, "manual_on_verified", session_id=session.session_id,
                                         device_id=binding.device_id, duration_seconds=duration_seconds,
                                         timings_ms=timer.result())
            self._emit_state_push(uid, session)
            return session
        except ProviderError as exc:
            off_verified = False
            try:
                self.provider.turn_off(binding)
                off_status = self.provider.get_status(binding)
                off_verified = self._status_matches_device(off_status, binding.device_id) and off_status.relay is False
            except ProviderError:
                pass
            session.state = "failed" if off_verified else "unknown"
            session.relay_verified = off_verified
            session.stop_reason = "command_failed"
            session.last_error = exc.code
            session.stopped_at = self.clock() if off_verified else None
            session.updated_at = self.clock()
            session.version += 1
            self.repository.save_session(uid, session)
            if off_verified:
                self.repository.upsert_charge_log(uid, session)
            raise self._provider_error(exc) from exc

    def current(self, uid: str, vehicle_id: str | None = None) -> ChargingSession | None:
        session = self.repository.current_session(uid, vehicle_id=vehicle_id)
        if not session:
            return None
        binding = self.session_binding(uid, session)
        if not binding:
            return self.mark_session_unknown(uid, session, "bindingChanged")
        try:
            status = self.provider.get_status(binding)
        except ProviderError as error:
            return self.note_read_failure(uid, session, error.code)
        return self._reconcile_with_status(uid, status, vehicle_id, session=session)

    def recover(self, uid: str, vehicle_id: str | None = None) -> ChargingSession | None:
        """Called on server startup/restart. Reads real relay state from Shelly and synchronizes database."""
        session = self.repository.current_session(uid, vehicle_id=vehicle_id)
        if not session:
            return None
        binding = self.session_binding(uid, session)
        if not binding:
            return self.mark_session_unknown(uid, session, "bindingChanged")
        try:
            status = self.provider.get_status(binding)
        except ProviderError as error:
            return self.note_read_failure(uid, session, error.code)
        self._apply_safety(uid, binding, status)
        return self._reconcile_with_status(uid, status, vehicle_id, session=session)


    def _commit_started_session(self, uid: str, session: ChargingSession, binding) -> None:
        """Save the verified ON. If the row changed meanwhile (another reader
        finalized it), never leave the relay energized without a session."""
        try:
            self.repository.save_session(uid, session)
        except RuntimeError as exc:
            try:
                self.provider.turn_off(binding)
            except ProviderError:
                pass
            self.repository.append_audit(uid, "start_commit_conflict", session_id=session.session_id,
                                         device_id=binding.device_id, error=str(exc)[:60])
            raise SmartChargeError("sessionChangedElsewhere",
                                   "Phiên sạc vừa thay đổi ở nơi khác nên ổ đã được tắt để an toàn. Hãy thử lại.",
                                   409, True) from exc

    def _reconcile_with_status(self, uid: str, status, vehicle_id: str | None = None,
                               *, session: ChargingSession | None = None) -> ChargingSession | None:
        session = session or self.repository.current_session(uid, vehicle_id=vehicle_id)
        if not session:
            return None
        if session.state not in NONTERMINAL_SESSION_STATES:
            return session
        now = self.clock()
        if (session.state in {"arming", "starting"}
                and (now - session.created_at).total_seconds() < COMMAND_IN_FLIGHT_GRACE_SECONDS):
            # manual_on/start own this session until they save it (Task 125):
            # /live or the worker reading OFF here would cut a verified ON.
            return session
        if not self._status_matches_device(status, session.device_id):
            return self.mark_session_unknown(uid, session, "deviceUnverified")
        if status.relay is True:
            # Measured before updated_at moves: how long an accepted OFF has
            # been waiting for Cloud status to catch up.
            pending_off_age = (now - session.updated_at).total_seconds()
            self._note_link_ok(uid, session, now)
            self._ingest_energy(session, status.energy_wh)
            session.updated_at = now
            if now >= session.absolute_safety_stop_at or now >= session.effective_stop_at:
                # The backup OFF is always sent at once. A timed charge read
                # just after its planned end (the Shelly timer's own OFF had
                # not reached Cloud status yet, or the two clocks differ by a
                # second or two) ran its whole plan: that is a completed
                # charge, not an interrupted one. Later than the tolerance the
                # device timer really failed and the old label stays.
                on_time = (session.stop_mode != "target"
                           and now < session.absolute_safety_stop_at
                           and (now - session.effective_stop_at).total_seconds()
                           <= PLANNED_STOP_TOLERANCE_SECONDS)
                if on_time:
                    self.repository.append_audit(uid, "planned_stop_backup_off",
                                                 session_id=session.session_id)
                    return self._backup_stop_session(uid, session, state="completed",
                                                     stop_reason="planned_timer")
                return self._backup_stop_session(uid, session, state="interrupted", stop_reason="deadline_cutoff")
            if session.state == "stopping" and session.last_error == OFF_PENDING_READBACK:
                if pending_off_age < OFF_READBACK_GRACE_SECONDS:
                    # Shelly Cloud status can lag behind an accepted OFF.
                    return session
                session.last_error = None
                return self._backup_stop_session(uid, session, state="cancelled", stop_reason="manual")
            if session.state in {"stopping", "unknown"}:
                return self._backup_stop_session(uid, session, state="interrupted", stop_reason="recovery_off")
            if status.timer_remaining <= 0:
                session.last_error = "timerNotArmed"
                return self._backup_stop_session(uid, session, state="failed", stop_reason="command_failed")
            self._record_live_sample(session, status, now)
            if session.state == "active":
                full = self._full_outcome(uid, session, status, now)
                outcome = (self._target_outcome(uid, session, status, now)
                           if session.stop_mode == "target"
                           else self._idle_outcome(uid, session, max(0.0, float(status.power_w or 0)), now))
                if outcome in (None, "charger_idle") and full:
                    outcome = full
                elif (outcome == "charger_idle" and session.tail_since is not None
                      and self._tail_follows_taper(session, float(session.peak_power_w or 0))):
                    # The charger stopped after its near-full tail: full.
                    outcome = "battery_full"
                if outcome is not None:
                    self._last_progress_push.pop(session.session_id, None)
                    if outcome == "battery_full":
                        # The charger's own near-full tail: the battery is at
                        # 100 %, a label the model can learn from (Task 127).
                        session.estimated_soc = 100.0
                        session.end_soc_source = "taper_full"
                        session.full_detected_at = now
                    stopped = self._backup_stop_session(uid, session, state="completed", stop_reason=outcome)
                    if outcome == "battery_full" and stopped.state == "completed":
                        try:
                            self.queue_charge_label(uid, stopped, label_source="taper_full")
                        except Exception:
                            pass  # learning never affects the verified OFF
                    return stopped
            if session.state == "active":
                self._maybe_push_progress(uid, session, status, now)
            self._checkpoint_session(uid, session)
            return session
        if session.state == "stopping":
            # OFF_PENDING_READBACK is the user's OFF still awaiting its readback.
            # Otherwise stop() or the server's own cutoff was cut short; a charge
            # that had finished keeps that result (QA 146).
            if session.last_error == OFF_PENDING_READBACK:
                session.last_error = None
            else:
                finished = self._finished_outcome(session, now, status)
                if finished is not None:
                    return self._finalize_relay_off(uid, session, "completed", finished, now, status=status)
            return self._finalize_session(uid, session, state="cancelled",
                                          stop_reason="manual", status=status)
        self._note_link_ok(uid, session, now)
        state, stop_reason = self._relay_off_outcome(session, now, status)
        return self._finalize_relay_off(uid, session, state, stop_reason, now, status=status)

    def _provider_error(self, exc: ProviderError) -> SmartChargeError:
        status = 401 if exc.code == "needsReauthentication" else 503
        return SmartChargeError(exc.code, exc.message, status, exc.retryable)


def _datetime(value) -> datetime | None:
    if isinstance(value, datetime):
        return value
    if isinstance(value, str):
        try:
            return datetime.fromisoformat(value.replace("Z", "+00:00"))
        except ValueError:
            return None
    return None


def _timed_wh_per_pct(learned_future, vehicle: dict) -> float | None:
    """Learned Wh/% for a timed charge's display, or ``None`` for the capacity
    estimate. Reading it must never stand in the way of the charge."""
    try:
        learned = learned_future.result()
    except Exception:
        return None
    if not learned or not learned.wh_per_pct:
        return None
    params = charge_model.params_for(capacity_wh=_optional_float(vehicle.get("nominalCapacityWh")),
                                     learned=learned)
    return round(params.wh_per_pct, 3) if params else None


def _carried_offset(learned_future) -> float | None:
    """What the gauge owed when this charge began; ``None`` if unknown."""
    try:
        learned = learned_future.result()
    except Exception:
        return None
    return learned.gauge_offset_pct if learned else None


def _display_target_soc(current_soc, target_soc) -> float:
    start = max(0.0, min(100.0, float(current_soc)))
    target = _optional_float(target_soc)
    if target is None:
        return start
    return max(start, min(100.0, target))


def _optional_float(value) -> float | None:
    try:
        parsed = float(value)
        return parsed if math.isfinite(parsed) else None
    except (TypeError, ValueError):
        return None


def _candidate_minutes(candidates: list[EtaCandidate], source: str) -> float | None:
    match = next((item for item in candidates if item.source == source and item.available), None)
    return match.duration_seconds / 60 if match else None


def _running_average(previous: float | None, value: float, count: int) -> float:
    if count <= 1 or previous is None:
        return float(value)
    return previous + (float(value) - previous) / count

def _start_odo(value) -> float | None:
    """QA 158: the odometer typed or scanned before a charge (optional)."""
    number = _optional_float(value)
    if number is None or not 0 <= number <= 999999:
        return None
    return round(number, 1)

