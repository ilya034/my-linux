"""Unit tests for the modular loq_power package."""

from __future__ import annotations

import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO_ROOT / "loq-power"))

from loq_power import cli, cpu, state, status, watch  # noqa: E402


class TestStateAndPresets(unittest.TestCase):
    def setUp(self) -> None:
        self.tmpdir = tempfile.TemporaryDirectory()
        root = Path(self.tmpdir.name)
        self.patches = [
            mock.patch.object(state, "STATE_DIR", root / "run"),
            mock.patch.object(state, "STATE_FILE", root / "run/state.json"),
            mock.patch.object(state, "EC_ECHO_FILE", root / "run/ec.echo"),
            mock.patch.object(state, "SUPPRESS_FILE", root / "run/watch.suppress"),
            mock.patch.object(state, "CONFIG_FILE", root / "var/config.json"),
        ]
        for p in self.patches:
            p.start()

    def tearDown(self) -> None:
        for p in self.patches:
            p.stop()
        self.tmpdir.cleanup()

    def test_state_update_and_clear(self) -> None:
        st = state.update_state(mode="balanced", tdp="game-cool")
        self.assertEqual(st["mode"], "balanced")
        self.assertEqual(st["tdp"], "game-cool")
        self.assertIn("updated_at", st)

        st2 = state.update_state(tdp=None)
        self.assertNotIn("tdp", st2)
        self.assertEqual(state.load_state()["mode"], "balanced")

    def test_ec_echo_oneshot_consume_and_merge(self) -> None:
        state.mark_ec_echo("balanced", seconds=5.0, replace=True)
        state.mark_ec_echo("custom", seconds=5.0, replace=False)
        self.assertTrue(state.is_ec_echo("balanced"))
        self.assertTrue(state.is_ec_echo("custom"))
        self.assertTrue(state.consume_ec_echo("balanced"))
        self.assertFalse(state.is_ec_echo("balanced"))
        self.assertTrue(state.is_ec_echo("custom"))
        self.assertTrue(state.consume_ec_echo("custom"))
        self.assertFalse(state.consume_ec_echo("custom"))

    def test_watch_suppress_profile_scoped(self) -> None:
        state.mark_watch_suppress(seconds=5.0, tlp_profile="performance")
        self.assertTrue(state.is_watch_suppressed("performance"))
        self.assertFalse(state.is_watch_suppressed("power-saver"))
        self.assertTrue(state.is_watch_suppressed(None))
        state.clear_watch_suppress()
        self.assertFalse(state.is_watch_suppressed("performance"))

    def test_preset_validation_and_merging(self) -> None:
        self.assertEqual(state.validate_preset_name("Silent-Game_1"), "silent-game_1")
        with self.assertRaises(SystemExit):
            state.validate_preset_name("stock")
        with self.assertRaises(SystemExit):
            state.validate_preset_name("bad name!")

        state.save_config({
            "fnq_custom_tdp": "silent-game",
            "custom_presets": {
                "silent-game": {
                    "wmi": {"pl1": 50, "pl2": 75, "cl": 40, "cpu_temp": 88, "gpu": 80, "ppab": 10, "gpu_temp": 80},
                    "powerd": True,
                },
                "max": {
                    "wmi": {"pl1": 80, "pl2": 150, "cl": 60, "gpu": 100, "ppab": 15},
                    "powerd": True,
                },
            },
        })
        presets = state.get_all_tdp_presets()
        self.assertIn("silent-game", presets)
        self.assertFalse(presets["silent-game"]["builtin"])
        self.assertTrue(presets["max"]["builtin"])
        self.assertTrue(presets["max"]["overridden"])
        self.assertEqual(presets["max"]["wmi"]["pl1"], 80)
        self.assertEqual(state.get_last_tdp_preset(), "silent-game")

    def test_format_preset_desc(self) -> None:
        desc = state.format_preset_desc(
            {"pl1": 55, "pl2": 85, "cl": 45, "tau": 56, "cpu_temp": 90, "gpu": 95, "ppab": 15, "gpu_temp": 85},
            powerd=True,
        )
        self.assertIn("CPU 55/85W, CL 45W, τ56s, 90°C", desc)
        self.assertIn("GPU 95+15W, 85°C", desc)
        self.assertIn("powerd ON", desc)


class TestCpuAndRapl(unittest.TestCase):
    def test_cpu_list_expand_and_compact(self) -> None:
        cpus = cpu.expand_cpu_list("0,2,12-15,14-19")
        self.assertEqual(cpus, [0, 2, 12, 13, 14, 15, 16, 17, 18, 19])
        self.assertEqual(cpu.compact_cpu_list(cpus), "0,2,12-19")
        self.assertEqual(cpu.compact_cpu_list([]), "")

    def test_restore_rapl_keeps_ec_pl1_and_restores_latched_pl2(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            pkg = root / "pkg"
            mmio = root / "mmio"
            pkg.mkdir()
            mmio.mkdir()
            # Simulate EC having lifted PL1 to 95W while PL2 stayed latched at 20W from `low`
            (pkg / "constraint_0_power_limit_uw").write_text("95000000\n")
            (pkg / "constraint_1_power_limit_uw").write_text("20000000\n")
            (mmio / "constraint_0_power_limit_uw").write_text("12000000\n")
            (mmio / "constraint_1_power_limit_uw").write_text("20000000\n")

            with (
                mock.patch.object(cpu, "RAPL_PKG", pkg),
                mock.patch.object(cpu, "RAPL_MMIO", mmio),
                mock.patch.object(cpu, "load_state", return_value={"saved_rapl": {"pkg": [65, 125], "mmio": [55, 85]}}),
            ):
                cpu.restore_rapl_if_clamped("performance", quiet=True)

            self.assertEqual((pkg / "constraint_0_power_limit_uw").read_text().strip(), "95000000")
            self.assertEqual((pkg / "constraint_1_power_limit_uw").read_text().strip(), "125000000")
            self.assertEqual((mmio / "constraint_0_power_limit_uw").read_text().strip(), "55000000")
            self.assertEqual((mmio / "constraint_1_power_limit_uw").read_text().strip(), "85000000")


class TestStatusAndCli(unittest.TestCase):
    def test_format_ms(self) -> None:
        self.assertEqual(status.format_ms("abc"), "N/A")
        self.assertEqual(status.format_ms("45000"), "45s")
        self.assertEqual(status.format_ms("125000"), "2m 05s")
        self.assertEqual(status.format_ms("3661000"), "1h 01m 01s")

    def test_cli_parser_all_subcommands(self) -> None:
        parser = cli.build_parser()
        cases = [
            (["status"], "status"),
            (["mode", "low", "--no-notify"], "mode"),
            (["mode", "cycle"], "mode"),
            (["tdp", "list"], "tdp"),
            (["tdp", "apply", "game-cool"], "tdp"),
            (["tdp", "set", "--pl1", "60", "--cpu-temp", "88", "--powerd", "on", "--no-notify"], "tdp"),
            (["tdp", "save", "my-preset", "--from-current", "--pl1", "55", "--apply"], "tdp"),
            (["tdp", "delete", "my-preset"], "tdp"),
            (["tdp", "rapl", "20", "35"], "tdp"),
            (["fan", "3500", "3800"], "fan"),
            (["cpu", "cores", "ecores"], "cpu"),
            (["gpu", "status", "--all"], "gpu"),
            (["gpu", "powerd", "off"], "gpu"),
            (["ui", "full"], "ui"),
            (["hw", "sync", "auto", "-q", "--no-s70-reset"], "hw"),
            (["hw", "s70", "sleep", "-f"], "hw"),
            (["hw", "bench", "3"], "hw"),
            (["battery", "conservation"], "battery"),
            (["watch"], "watch"),
        ]
        for argv, expected_cmd in cases:
            args = parser.parse_args(argv)
            self.assertEqual(args.cmd, expected_cmd)


class TestWatchDaemon(unittest.TestCase):
    def test_dbus_burst_coalesces_to_last_profile(self) -> None:
        daemon = watch.WatchDaemon()
        with (
            mock.patch.object(watch, "is_watch_suppressed", return_value=False),
            mock.patch.object(watch, "is_on_ac", return_value=True),
            mock.patch.object(watch, "load_state", return_value={}),
            mock.patch.object(watch, "sync_for_mode") as mock_sync,
            mock.patch.object(watch, "is_udisks2_active", return_value=False),
            mock.patch.object(daemon, "read_live_ec", return_value="performance"),
        ):
            daemon.handle_dbus_lines([
                "  'ActiveProfile': <'power-saver'>",
                "  'ActiveProfile': <'balanced'>",
                "  'ActiveProfile': <'performance'>",
            ])
            mock_sync.assert_called_once_with("performance", quiet=False, clear_tdp=True, sleep_s70=False)
            self.assertEqual(daemon.last_synced_tlp, "performance")

    def test_udisks_smart_event_arms_s70_sleep_and_circuit_breaker(self) -> None:
        daemon = watch.WatchDaemon()
        daemon.s70_tokens = ["XPG_GAMMIX_S70_BLADE", "S70_BLADE"]
        with mock.patch.object(watch, "find_s70_nvme_ctrls", return_value=[("nvme1", Path("/sys/class/nvme/nvme1"))]):
            daemon.handle_udisks_lines([
                "signal time=1 path=/org/freedesktop/UDisks2/drives/XPG_GAMMIX_S70_BLADE; member=PropertiesChanged",
                '   string "SmartUpdated"',
            ])
            self.assertTrue(daemon.s70_pending_sleep)

            # Force immediate evaluation with 3 prior attempts -> circuit breaker pauses auto-sleep
            now = time.monotonic()
            daemon.s70_ready_at = now - 1.0
            daemon.s70_recent_sleeps = [now - 5.0, now - 3.0, now - 1.0]
            with mock.patch.object(watch, "get_s70_sleep_blockers", return_value=[]):
                daemon.process_s70_sleep()
            self.assertFalse(daemon.s70_pending_sleep)
            self.assertGreater(daemon.s70_backoff_until, now)

    def test_fnq_debounce_applies_custom_tdp(self) -> None:
        daemon = watch.WatchDaemon()
        daemon.ec_pending_profile = "custom"
        daemon.ec_pending_since = time.monotonic() - 1.0
        daemon.ec_ready_at = time.monotonic() - 0.1
        with (
            mock.patch.object(daemon, "read_live_ec", return_value="custom"),
            mock.patch.object(daemon, "is_harmless_ec_echo", return_value=False),
            mock.patch.object(watch, "get_last_tdp_preset", return_value="game-cool"),
            mock.patch.object(watch, "cmd_tdp_apply") as mock_apply,
        ):
            daemon.process_ec_debounce()
            mock_apply.assert_called_once_with("game-cool", notify=True, from_fnq=True, sleep_s70=False)


if __name__ == "__main__":
    unittest.main()
