import logging
import math
import time
from pathlib import Path

from . import bluetooth, home_assistant
from .logging import configure_logging
from .playback import play_once, prepare_output
from . import playback_state
from .time_utils import now_local
from ..db.migrations import init_db
from ..db.session import SessionLocal
from ..services import audio_service, audit_service, bluetooth_service, timetable_service


logger = logging.getLogger(__name__)
_prepared_occurrences: set[tuple[str, str, str]] = set()
_checked_occurrences: set[tuple[str, str, str]] = set()
# How long before a prayer to confirm Home Assistant will accept it, so a failure
# reaches the phone while there is still time to fix it.
PREFLIGHT_SECONDS = 600
_last_backup_repair = 0.0


def _keep_bluetooth_backup_paired(db, mac) -> None:
    """Re-pair the Bluetooth backup when the Echo has forgotten it (it then refuses us); at most once a day."""
    global _last_backup_repair
    if not mac or time.time() - _last_backup_repair < 86400:
        return
    try:
        name = bluetooth.adapter_name()
        if not name or not home_assistant.forgotten_by_echo(name):
            return
    except Exception as exc:
        logger.warning("Could not check the Bluetooth backup: %s", exc)
        return
    _last_backup_repair = time.time()
    try:
        bluetooth.repair(mac, lambda: home_assistant.ask("pair bluetooth"))
    except Exception as exc:
        logger.warning("Bluetooth backup re-pair failed: %s", exc)
        audit_service.add_entry(db, "WARNING", "Bluetooth backup re-pair failed", {"error": str(exc)})
        home_assistant.alert(f"The Echo has forgotten the Bluetooth backup and re-pairing failed: {exc}")
        return
    audit_service.add_entry(db, "INFO", "Re-paired the Bluetooth backup with the Echo", {})
    home_assistant.alert("The Echo had forgotten the Bluetooth backup; it is paired again.")


def _occurrence_key(date_str: str, prayer: str, event_time) -> tuple[str, str, str]:
    return date_str, prayer, event_time.strftime("%H:%M")


def _next_tick_delay(events, now, takeover_lead_seconds: int) -> float:
    milestones: list[float] = []
    for _date_str, _prayer, event_time in events:
        until_event = (event_time - now).total_seconds()
        until_takeover = until_event - takeover_lead_seconds
        if until_takeover > 0:
            milestones.append(until_takeover)
        if until_event > 0:
            milestones.append(until_event)
    return max(0.1, min(10.0, min(milestones, default=10.0)))


def tick() -> float:
    with SessionLocal() as db:
        events = timetable_service.upcoming_events(db)
        now = now_local()
        upcoming = [event for event in events if event[2] >= now]
        if upcoming:
            logger.info("Next prayer", extra={"next": upcoming[0][1], "at": upcoming[0][2].isoformat()})
        takeover_lead = bluetooth_service._get_int(
            db,
            "pre_connect_seconds",
            bluetooth_service.DEFAULTS["pre_connect_seconds"],
        )
        connect_retry = bluetooth_service._get_int(
            db,
            "connect_retry_seconds",
            bluetooth_service.DEFAULTS["connect_retry_seconds"],
        )
        sink_volume = bluetooth_service._get_int(
            db,
            "sink_volume_percent",
            bluetooth_service.DEFAULTS["sink_volume_percent"],
        )
        active_keys = {_occurrence_key(*event) for event in events}
        _prepared_occurrences.intersection_update(active_keys)
        _checked_occurrences.intersection_update(active_keys)
        use_ha = home_assistant.enabled()

        if use_ha:
            for date_str, prayer, event_time in events:
                key = _occurrence_key(date_str, prayer, event_time)
                if not 0 < (event_time - now).total_seconds() <= PREFLIGHT_SECONDS or key in _checked_occurrences:
                    continue
                _checked_occurrences.add(key)
                try:
                    home_assistant.check()
                except Exception as exc:
                    logger.error("Pre-prayer check failed for %s: %s", prayer, exc)
                    audit_service.add_entry(db, "ERROR", f"Pre-prayer check failed for {prayer}", {"error": str(exc)})
                    home_assistant.alert(f"The {prayer} athan at {key[2]} may not play: {exc}")
                else:
                    _keep_bluetooth_backup_paired(db, bluetooth_service.get_echo_mac(db))

        if takeover_lead > 0 and not use_ha:
            for date_str, prayer, event_time in events:
                seconds_until = (event_time - now).total_seconds()
                key = _occurrence_key(date_str, prayer, event_time)
                if not 0 < seconds_until <= takeover_lead or key in _prepared_occurrences:
                    continue
                if timetable_service.has_played(db, *key):
                    continue
                profile = audio_service.profile_for_prayer(db, prayer)
                mac = bluetooth_service.get_echo_mac(db)
                if not profile or not profile.duration_seconds or not mac:
                    continue
                try:
                    result = prepare_output(
                        mac,
                        timeout_seconds=max(1, math.ceil(seconds_until)),
                        sink_volume_percent=sink_volume,
                        connect_retry_seconds=connect_retry,
                    )
                    _prepared_occurrences.add(key)
                    audit_service.add_entry(db, "INFO", f"Prepared speaker for {prayer}", result)
                except Exception as exc:
                    logger.warning("Early speaker takeover failed for %s: %s", prayer, exc)
                    audit_service.add_entry(
                        db,
                        "WARNING",
                        f"Speaker takeover failed for {prayer}",
                        {"error": str(exc)},
                    )

        now = now_local()
        grace = bluetooth_service._get_int(db, "grace_seconds", bluetooth_service.DEFAULTS["grace_seconds"])
        for date_str, prayer, event_time in events:
            delta = (now - event_time).total_seconds()
            hhmm = event_time.strftime("%H:%M")
            if delta < 0 or delta > grace or timetable_service.has_played(db, date_str, prayer, hhmm):
                continue
            profile = audio_service.profile_for_prayer(db, prayer)
            mac = bluetooth_service.get_echo_mac(db)
            if not profile or not (mac or use_ha):
                logger.warning("Prayer due but audio profile or Echo MAC is missing")
                continue
            if not profile.duration_seconds:
                logger.error("Prayer due but audio profile has no measured duration")
                audit_service.add_entry(db, "ERROR", f"Playback disabled for {prayer}", {"error": "Audio duration unavailable"})
                continue
            try:
                playback_state.write_active(prayer, profile.id, profile.duration_seconds, now_local())
                try:
                    if use_ha:
                        try:
                            result = home_assistant.play(profile.duration_seconds, prayer=prayer)
                        except Exception as exc:
                            if not mac:
                                raise
                            # Home Assistant or the Echo is down; Bluetooth is the only other path.
                            logger.warning("Home Assistant playback failed, falling back to Bluetooth: %s", exc)
                            audit_service.add_entry(db, "WARNING", f"Home Assistant playback failed for {prayer}", {"error": str(exc)})
                            home_assistant.alert(f"The Echo did not take the {prayer} athan ({exc}); trying the Bluetooth speaker.")
                            result = play_once(
                                mac,
                                Path(profile.file_path),
                                pre_connect_seconds=takeover_lead,
                                connect_retry_seconds=connect_retry,
                                disconnect_after_play=bluetooth_service._get_bool(db, "disconnect_after_play", False),
                                sink_volume_percent=sink_volume,
                            )
                    else:
                        result = play_once(
                            mac,
                            Path(profile.file_path),
                            pre_connect_seconds=takeover_lead,
                            connect_retry_seconds=connect_retry,
                            disconnect_after_play=bluetooth_service._get_bool(db, "disconnect_after_play", False),
                            sink_volume_percent=sink_volume,
                        )
                finally:
                    playback_state.clear_active()
                timetable_service.record_playback(db, date_str, prayer, hhmm)
                audit_service.add_entry(db, "INFO", f"Played {prayer}", result)
            except Exception as exc:
                logger.exception("Playback failed")
                audit_service.add_entry(db, "ERROR", f"Playback failed for {prayer}", {"error": str(exc)})
                if use_ha:
                    home_assistant.alert(f"The {prayer} athan at {hhmm} did not play: {exc}")
        return _next_tick_delay(events, now, takeover_lead)


def main() -> None:
    configure_logging()
    init_db()
    logger.info("Athan scheduler started")
    while True:
        try:
            delay = tick()
        except Exception:
            logger.exception("Scheduler tick failed")
            delay = 10
        time.sleep(delay)


if __name__ == "__main__":
    main()
