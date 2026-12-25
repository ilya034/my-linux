"""Zero-polling system daemon (`loq-power watch`) for D-Bus, Fn+Q EC POLLPRI, and UDisks2 S70."""

from __future__ import annotations

import os
import re
import select
import shutil
import signal
import subprocess
import sys
import time

from .constants import (
    DBUS_DEST,
    DBUS_PATH,
    DEFAULT_FNQ_TDP,
    EC_DEBOUNCE_S,
    EC_TO_MODE,
    MODE_META,
    MODE_TO_EC,
    MODE_TO_TLP,
    S70_AUTO_SLEEP_DELAY_S,
    S70_CIRCUIT_BACKOFF_S,
    S70_CIRCUIT_MAX_ATTEMPTS,
    S70_CIRCUIT_WINDOW_S,
    S70_POLL_INTERVAL_S,
    TDP_PRESETS,
    TLP_TO_MODE,
    UDISKS_DEST,
)
from .hw import (
    find_s70_nvme_ctrls,
    get_s70_sleep_blockers,
    get_s70_udisks_tokens,
    is_udisks2_active,
    sleep_unmounted_s70_ps4,
)
from .modes import cmd_sync, cmd_tdp_apply, sync_for_mode
from .notify import push_noctalia_mode_and_osd, push_noctalia_refresh
from .platform import find_platform_profile_dir, is_tlp_running, set_tlp_profile
from .state import (
    clear_watch_suppress,
    consume_ec_echo,
    get_all_tdp_presets,
    get_last_tdp_preset,
    is_ec_echo,
    is_watch_suppressed,
    load_state,
    update_state,
)
from .sysfs import drain_lines, is_on_ac, read_tlp_profile

PROFILE_RE = re.compile(r"'ActiveProfile':\s*<'([^']+)'>")
DBUS_PATH_RE = re.compile(r"\bpath=([^;\s]+)")
DBUS_STR_RE = re.compile(r'string "([^"]*)"')


class WatchDaemon:
    """Zero-polling select.poll() daemon synchronizing:
      1. `tlp-pd` D-Bus ActiveProfile (Noctalia UI / tlpctl / AC<->BAT)
      2. Lenovo EC platform_profile `POLLPRI` notifications (hardware `Fn+Q`)
      3. `UDisks2` start / SMART probes on S70 BLADE (deferred idle auto-sleep to NVMe PS4)
    """

    def __init__(self) -> None:
        self.stop = False
        self.ec_fd: int | None = None
        self.last_ec_prof = ""

        # Debounced Fn+Q EC state machine
        self.ec_pending_profile: str | None = None
        self.ec_pending_since = 0.0
        self.ec_ready_at = 0.0
        self.last_synced_tlp: str | None = None
        self.last_synced_at = 0.0

        # UDisks2 stream parser state
        self.s70_tokens = get_s70_udisks_tokens()
        self.ev_type: str | None = None
        self.ev_path = ""
        self.ev_strings: list[str] = []

        # Deferred S70 auto-sleep state machine
        self.s70_pending_sleep = False
        self.s70_ready_at = 0.0
        self.s70_last_defer_msg = ""
        self.s70_recent_sleeps: list[float] = []
        self.s70_backoff_until = 0.0

    def read_live_ec(self) -> str:
        if self.ec_fd is None:
            return ""
        try:
            os.lseek(self.ec_fd, 0, os.SEEK_SET)
            return os.read(self.ec_fd, 64).decode("utf-8", errors="ignore").strip()
        except OSError:
            return ""

    def is_harmless_ec_echo(self, ec_prof: str) -> bool:
        """True only if ec_prof is an expected self-echo consistent with active/in-flight OS/TLP state."""
        if not is_ec_echo(ec_prof):
            return False
        if ec_prof == "custom":
            st = load_state()
            if bool(st.get("tdp")) or bool(st.get("fan_target")) or is_watch_suppressed():
                consume_ec_echo(ec_prof)
                return True
            return False
        mapped = EC_TO_MODE.get(ec_prof)
        if not mapped:
            return False
        target_tlp = MODE_TO_TLP[mapped]
        if is_watch_suppressed(target_tlp) or is_tlp_running():
            consume_ec_echo(ec_prof)
            return True
        cur_tlp = read_tlp_profile()
        if cur_tlp == target_tlp and not load_state().get("tdp"):
            consume_ec_echo(ec_prof)
            return True
        return False

    def arm_s70_sleep(self, reason: str) -> None:
        if not find_s70_nvme_ctrls():
            return
        now = time.monotonic()
        if now < self.s70_backoff_until:
            return
        if not self.s70_pending_sleep:
            print(f"[loq-power] {reason}; scheduling S70 auto-sleep once UDisks2/GUI is idle...", flush=True)
            self.s70_last_defer_msg = ""
        self.s70_pending_sleep = True
        self.s70_ready_at = max(self.s70_ready_at, now + S70_AUTO_SLEEP_DELAY_S)

    def handle_dbus_lines(self, lines: list[str]) -> None:
        """Coalesce ActiveProfile signals in one read burst and sync the final mode."""
        latest_tlp_prof: str | None = None
        for line in lines:
            m = PROFILE_RE.search(line)
            if m:
                latest_tlp_prof = m.group(1)
        if latest_tlp_prof is None:
            return

        tlp_prof = latest_tlp_prof
        mode = TLP_TO_MODE.get(tlp_prof, "balanced")
        if is_watch_suppressed(tlp_prof):
            print(f"[loq-power] D-Bus ActiveProfile={tlp_prof} (suppressed: TDP apply in progress)", flush=True)
            if self.ec_pending_profile == MODE_TO_EC[mode]:
                self.ec_pending_profile = None
            self.last_synced_tlp = tlp_prof
            self.last_synced_at = time.monotonic()
            return

        expected_ecs = {MODE_TO_EC[mode]}
        if mode == "performance" and not is_on_ac():
            # Lenovo EC firmware keeps balanced LED on battery even when OS requests performance
            expected_ecs.add("balanced")
        live_ec_now = self.read_live_ec()

        # Skip duplicate tlp-pd PropertiesChanged signal emitted back-to-back for the same switch
        if (
            tlp_prof == self.last_synced_tlp
            and (time.monotonic() - self.last_synced_at) < 1.5
            and not load_state().get("tdp")
            and (not live_ec_now or live_ec_now in expected_ecs)
            and self.ec_pending_profile is None
        ):
            return

        # Skip stale sync if user already tapped Fn+Q to a newer profile while previous tlpctl ran
        if self.ec_pending_profile is not None and self.ec_pending_profile not in expected_ecs:
            print(
                f"[loq-power] D-Bus ActiveProfile={tlp_prof} superseded by newer Fn+Q "
                f"({self.ec_pending_profile}), skipping stale sync.",
                flush=True,
            )
            return

        print(f"[loq-power] D-Bus ActiveProfile -> {tlp_prof} (mode={mode}), syncing hardware...", flush=True)
        if self.ec_pending_profile in expected_ecs:
            self.ec_pending_profile = None
        sync_for_mode(mode, quiet=False, clear_tdp=True, sleep_s70=False)
        self.last_synced_tlp = tlp_prof
        self.last_synced_at = time.monotonic()

        live_ec = self.read_live_ec()
        if live_ec:
            if live_ec not in expected_ecs:
                now_ec = time.monotonic()
                self.ec_pending_profile = live_ec
                self.ec_pending_since = now_ec
                self.ec_ready_at = now_ec + EC_DEBOUNCE_S
            self.last_ec_prof = live_ec
        if is_udisks2_active():
            self.arm_s70_sleep("udisks2 still active after mode sync")
        sys.stdout.flush()

    def handle_ec_pollpri(self) -> None:
        new_ec = self.read_live_ec()
        if not new_ec or new_ec == self.last_ec_prof:
            return
        self.last_ec_prof = new_ec
        if self.is_harmless_ec_echo(new_ec):
            return
        now_ec = time.monotonic()
        if self.ec_pending_profile is None:
            self.ec_pending_since = now_ec
        self.ec_pending_profile = new_ec
        self.ec_ready_at = now_ec + EC_DEBOUNCE_S

    def handle_udisks_lines(self, lines: list[str]) -> None:
        for line in lines:
            if line.startswith("signal "):
                self.ev_strings = []
                self.ev_path = ""
                if "member=NameOwnerChanged" in line:
                    self.ev_type = "name_owner"
                elif "member=PropertiesChanged" in line:
                    self.ev_type = "props"
                    pm = DBUS_PATH_RE.search(line)
                    self.ev_path = pm.group(1) if pm else ""
                else:
                    self.ev_type = None
                continue

            if self.ev_type == "name_owner":
                sm = DBUS_STR_RE.search(line)
                if sm:
                    self.ev_strings.append(sm.group(1))
                    if len(self.ev_strings) == 3:
                        name, _old_owner, new_owner = self.ev_strings
                        self.ev_type = None
                        if name == UDISKS_DEST and new_owner:
                            self.arm_s70_sleep("udisks2.service started (initial SMART probe)")
            elif self.ev_type == "props":
                if '"SmartUpdated"' in line and any(tok in self.ev_path for tok in self.s70_tokens):
                    self.ev_type = None
                    self.arm_s70_sleep("UDisks2 SMART poll on S70 BLADE detected")

    def process_ec_debounce(self) -> None:
        if self.ec_pending_profile is None or self.stop:
            return
        now = time.monotonic()
        if now < self.ec_ready_at:
            return
        # If TLP is currently applying a profile (e.g. rootless `loq-power mode` or AC<->BAT),
        # wait briefly so TLP's D-Bus ActiveProfile signal can cancel this EC echo cleanly.
        if self.ec_pending_profile != "custom" and is_tlp_running() and (now - self.ec_pending_since) < 2.5:
            self.ec_ready_at = now + EC_DEBOUNCE_S
            return

        final_ec = self.read_live_ec() or self.ec_pending_profile
        self.ec_pending_profile = None
        self.last_ec_prof = final_ec
        if self.is_harmless_ec_echo(final_ec):
            return

        if final_ec == "custom":
            tdp_preset = get_last_tdp_preset()
            print(
                f"[loq-power] Fn+Q / EC settled -> custom; applying last TDP preset '{tdp_preset}'...",
                flush=True,
            )
            cmd_tdp_apply(tdp_preset, notify=True, from_fnq=True, sleep_s70=False)
            all_p = get_all_tdp_presets()
            base_mode = str(all_p.get(tdp_preset, TDP_PRESETS[DEFAULT_FNQ_TDP])["base_mode"])
            self.last_synced_tlp = MODE_TO_TLP[base_mode]
            self.last_synced_at = time.monotonic()
        elif final_ec in EC_TO_MODE:
            mapped_mode = EC_TO_MODE[final_ec]
            target_tlp = MODE_TO_TLP[mapped_mode]
            cur_tlp = read_tlp_profile()
            st = load_state()
            had_custom_tdp = bool(st.get("tdp"))
            had_manual_fan = bool(st.get("fan_target"))
            if cur_tlp != target_tlp:
                print(
                    f"[loq-power] Fn+Q / EC settled -> {final_ec}; "
                    f"syncing OS/TLP/Noctalia -> {mapped_mode} ({target_tlp})",
                    flush=True,
                )
                clear_watch_suppress()
                title, desc, icon = MODE_META[mapped_mode]
                push_noctalia_mode_and_osd(mapped_mode, mapped_mode, title, desc, icon)
                update_state(mode=mapped_mode, tdp=None, tdp_desc=None)
                set_tlp_profile(target_tlp, wait_settle=False, quiet=False)
            elif (had_custom_tdp or had_manual_fan) and st.get("mode") == mapped_mode:
                print(
                    f"[loq-power] Fn+Q / EC settled -> {final_ec} (exiting custom -> stock {mapped_mode})",
                    flush=True,
                )
                clear_watch_suppress()
                title, desc, icon = MODE_META[mapped_mode]
                push_noctalia_mode_and_osd(mapped_mode, mapped_mode, title, desc, icon)
                sync_for_mode(mapped_mode, quiet=False, clear_tdp=True, sleep_s70=False)
                self.last_synced_tlp = target_tlp
                self.last_synced_at = time.monotonic()
            elif st.get("mode") != mapped_mode:
                update_state(mode=mapped_mode, tdp=None, tdp_desc=None)
                push_noctalia_refresh()

        # Re-check live EC in case user tapped Fn+Q again while we were applying
        after_ec = self.read_live_ec()
        if after_ec and after_ec != final_ec:
            self.last_ec_prof = after_ec
            now_after = time.monotonic()
            self.ec_pending_profile = after_ec
            self.ec_pending_since = now_after
            self.ec_ready_at = now_after + EC_DEBOUNCE_S
        sys.stdout.flush()

    def process_s70_sleep(self) -> None:
        if not self.s70_pending_sleep or self.stop:
            return
        now = time.monotonic()
        if now < self.s70_ready_at:
            return
        blockers = get_s70_sleep_blockers(include_gui=True)
        if any("busy/mounted" in b for b in blockers):
            print(f"[loq-power] S70 BLADE mounted/busy ({'; '.join(blockers)}); canceling auto-sleep.", flush=True)
            self.s70_pending_sleep = False
            self.s70_last_defer_msg = ""
            return
        if blockers:
            msg = "; ".join(blockers)
            if msg != self.s70_last_defer_msg:
                print(f"[loq-power] S70 auto-sleep waiting ({msg})...", flush=True)
                self.s70_last_defer_msg = msg
            self.s70_ready_at = now + S70_POLL_INTERVAL_S
            return

        self.s70_recent_sleeps = [t for t in self.s70_recent_sleeps if now - t < S70_CIRCUIT_WINDOW_S]
        if len(self.s70_recent_sleeps) >= S70_CIRCUIT_MAX_ATTEMPTS:
            self.s70_backoff_until = now + S70_CIRCUIT_BACKOFF_S
            self.s70_pending_sleep = False
            print(
                f"[loq-power] WARN: udisks2 kept respawning ({S70_CIRCUIT_MAX_ATTEMPTS}x in "
                f"{int(S70_CIRCUIT_WINDOW_S)}s); pausing S70 auto-sleep for {int(S70_CIRCUIT_BACKOFF_S)}s.",
                flush=True,
            )
            return

        print("[loq-power] UDisks2/GUI idle -> stopping udisks2 stack & sleeping S70 BLADE...", flush=True)
        result = sleep_unmounted_s70_ps4(quiet=False, reset=True, stop_udisks="if-idle")
        if result == "deferred":
            self.s70_ready_at = time.monotonic() + S70_POLL_INTERVAL_S
        else:
            self.s70_recent_sleeps.append(time.monotonic())
            self.s70_pending_sleep = False
            self.s70_last_defer_msg = ""
        sys.stdout.flush()

    def _compute_poll_timeout_ms(self) -> int:
        deadlines: list[float] = []
        if self.ec_pending_profile is not None:
            deadlines.append(self.ec_ready_at)
        if self.s70_pending_sleep:
            deadlines.append(self.s70_ready_at)
        if not deadlines:
            return -1
        return max(50, int((min(deadlines) - time.monotonic()) * 1000))

    def run(self) -> None:
        def handle_signal(_signum: int, _frame: object) -> None:
            self.stop = True

        sig_r, sig_w = os.pipe()
        os.set_blocking(sig_r, False)
        os.set_blocking(sig_w, False)
        old_wakeup_fd = signal.set_wakeup_fd(sig_w, warn_on_full_buffer=False)
        signal.signal(signal.SIGTERM, handle_signal)
        signal.signal(signal.SIGINT, handle_signal)

        # Initial sync on daemon startup
        cmd_sync("auto", quiet=False)
        sys.stdout.flush()

        if not shutil.which("gdbus"):
            print("[loq-power] warning: gdbus not found; watch cannot listen to D-Bus.", file=sys.stderr, flush=True)
            signal.set_wakeup_fd(old_wakeup_fd)
            os.close(sig_r)
            os.close(sig_w)
            return

        proc = subprocess.Popen(
            ["gdbus", "monitor", "--system", "--dest", DBUS_DEST, "--object-path", DBUS_PATH],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            bufsize=0,
        )
        assert proc.stdout is not None
        os.set_blocking(proc.stdout.fileno(), False)

        udisks_proc: subprocess.Popen[bytes] | None = None
        if shutil.which("dbus-monitor"):
            udisks_cmd = [
                "dbus-monitor",
                "--system",
                f"type='signal',interface='org.freedesktop.DBus',member='NameOwnerChanged',arg0='{UDISKS_DEST}'",
                "type='signal',interface='org.freedesktop.DBus.Properties',member='PropertiesChanged',arg0='org.freedesktop.UDisks2.NVMe.Controller'",
            ]
            udisks_proc = subprocess.Popen(
                udisks_cmd,
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                bufsize=0,
            )
            assert udisks_proc.stdout is not None
            os.set_blocking(udisks_proc.stdout.fileno(), False)
        else:
            print("[loq-power] warning: dbus-monitor not found; S70 UDisks2 watcher disabled.", file=sys.stderr, flush=True)

        pdir = find_platform_profile_dir()
        if pdir and (pdir / "profile").exists():
            try:
                self.ec_fd = os.open(str(pdir / "profile"), os.O_RDONLY)
                self.last_ec_prof = os.read(self.ec_fd, 64).decode("utf-8", errors="ignore").strip()
                print(
                    f"[loq-power] Watching Lenovo EC platform_profile ({pdir.name}, initial={self.last_ec_prof}) for Fn+Q sync.",
                    flush=True,
                )
            except OSError as exc:
                print(f"[loq-power] warning: cannot watch EC platform_profile: {exc}", file=sys.stderr, flush=True)
                self.ec_fd = None

        poller = select.poll()
        poller.register(sig_r, select.POLLIN)
        dbus_fd = proc.stdout.fileno()
        poller.register(dbus_fd, select.POLLIN)
        udisks_fd = udisks_proc.stdout.fileno() if (udisks_proc is not None and udisks_proc.stdout is not None) else None
        if udisks_fd is not None:
            poller.register(udisks_fd, select.POLLIN)
        if self.ec_fd is not None:
            poller.register(self.ec_fd, select.POLLPRI | select.POLLERR)

        self.s70_pending_sleep = bool(find_s70_nvme_ctrls()) and is_udisks2_active()
        self.s70_ready_at = time.monotonic() + S70_AUTO_SLEEP_DELAY_S if self.s70_pending_sleep else 0.0
        if self.s70_pending_sleep:
            print("[loq-power] udisks2.service is active at startup; will sleep S70 once GUI/jobs are idle.", flush=True)

        dbus_buf = ""
        udisks_buf = ""

        try:
            while not self.stop:
                timeout_ms = self._compute_poll_timeout_ms()
                try:
                    events = poller.poll(timeout_ms)
                except InterruptedError:
                    continue

                for fd, mask in events:
                    if fd == sig_r:
                        try:
                            os.read(sig_r, 64)
                        except BlockingIOError:
                            pass
                        continue

                    if fd == dbus_fd:
                        lines, dbus_buf, eof = drain_lines(dbus_fd, dbus_buf)
                        self.handle_dbus_lines(lines)
                        if eof:
                            self.stop = True
                            break

                    elif self.ec_fd is not None and fd == self.ec_fd and (mask & (select.POLLPRI | select.POLLERR)):
                        self.handle_ec_pollpri()

                    elif udisks_fd is not None and fd == udisks_fd:
                        lines, udisks_buf, eof = drain_lines(udisks_fd, udisks_buf)
                        self.handle_udisks_lines(lines)
                        if eof:
                            try:
                                poller.unregister(udisks_fd)
                            except KeyError:
                                pass
                            udisks_fd = None

                self.process_ec_debounce()
                self.process_s70_sleep()
        finally:
            signal.set_wakeup_fd(old_wakeup_fd)
            os.close(sig_r)
            os.close(sig_w)
            if self.ec_fd is not None:
                os.close(self.ec_fd)
                self.ec_fd = None
            for p in (proc, udisks_proc):
                if p is not None and p.poll() is None:
                    p.terminate()
                    try:
                        p.wait(timeout=2)
                    except subprocess.TimeoutExpired:
                        p.kill()


def cmd_watch() -> None:
    WatchDaemon().run()
