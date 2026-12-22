"""Unit tests for user/local/bin/hypr-power-mode."""

from __future__ import annotations

import importlib.machinery
import importlib.util
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPT_PATH = REPO_ROOT / "user/local/bin/hypr-power-mode"


def load_hypr_power_mode():
    loader = importlib.machinery.SourceFileLoader("hypr_power_mode_mod", str(SCRIPT_PATH))
    spec = importlib.util.spec_from_loader(loader.name, loader)
    assert spec is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[loader.name] = mod
    loader.exec_module(mod)
    return mod


hpm = load_hypr_power_mode()


class TestHyprPowerMode(unittest.TestCase):
    def test_ui_mode_from_tlp(self) -> None:
        self.assertEqual(hpm.ui_mode_from_tlp("power-saver"), "low")
        self.assertEqual(hpm.ui_mode_from_tlp("balanced"), "full")
        self.assertEqual(hpm.ui_mode_from_tlp("performance"), "full")
        with mock.patch.object(hpm, "read_ac_online", return_value=False):
            self.assertEqual(hpm.ui_mode_from_tlp(None), "low")

    def test_override_precedence_and_clear(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            env = {"XDG_RUNTIME_DIR": tmp}
            hpm.write_override("low", env)
            self.assertEqual(hpm.read_override(env), "low")
            mode, reason = hpm.resolve_target_mode(env)
            self.assertEqual(mode, "low")
            self.assertIn("manual override", reason)

            with mock.patch.object(hpm, "read_tlp_profile", return_value="balanced"):
                mode2, reason2 = hpm.resolve_target_mode(env, ignore_override=True)
                self.assertEqual(mode2, "full")
                self.assertIn("balanced", reason2)

            hpm.write_override(None, env)
            self.assertIsNone(hpm.read_override(env))

    def test_apply_mode_skips_modeset_when_already_matching(self) -> None:
        env = {"XDG_RUNTIME_DIR": "/tmp"}
        mon_json = json.dumps([{"name": "eDP-1", "width": 1920, "height": 1080, "refreshRate": 144.0, "scale": 1.25}])

        def fake_hyprctl(args, _env, timeout=5.0):
            if args == ["-j", "monitors"]:
                return subprocess.CompletedProcess(["hyprctl", *args], 0, mon_json, "")
            return subprocess.CompletedProcess(["hyprctl", *args], 0, "ok\n", "")

        with (
            mock.patch.object(hpm, "run_hyprctl", side_effect=fake_hyprctl) as mock_hc,
            mock.patch.object(hpm, "apply_pipewire_quantum", return_value=True) as mock_pw,
        ):
            ok = hpm.apply_mode("full", env, reason="test")
            self.assertTrue(ok)
            eval_call = mock_hc.call_args_list[1].args[0]
            self.assertEqual(eval_call[0], "eval")
            self.assertNotIn("hl.monitor", eval_call[1])
            self.assertIn("vrr = 3", eval_call[1])
            mock_pw.assert_called_once_with("0", env)

    def test_apply_mode_runs_modeset_when_refresh_differs(self) -> None:
        env = {"XDG_RUNTIME_DIR": "/tmp"}
        mon_json = json.dumps([{"name": "eDP-1", "width": 1920, "height": 1080, "refreshRate": 144.0, "scale": 1.5}])

        def fake_hyprctl(args, _env, timeout=5.0):
            if args == ["-j", "monitors"]:
                return subprocess.CompletedProcess(["hyprctl", *args], 0, mon_json, "")
            return subprocess.CompletedProcess(["hyprctl", *args], 0, "ok\n", "")

        with (
            mock.patch.object(hpm, "run_hyprctl", side_effect=fake_hyprctl) as mock_hc,
            mock.patch.object(hpm, "apply_pipewire_quantum", return_value=True),
        ):
            ok = hpm.apply_mode("low", env, reason="test")
            self.assertTrue(ok)
            eval_code = mock_hc.call_args_list[1].args[0][1]
            self.assertIn('mode = "1920x1080@60"', eval_code)
            self.assertIn('scale = "1.5"', eval_code)

    def test_watcher_dbus_clears_override_and_applies(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            env = {"XDG_RUNTIME_DIR": tmp}
            hpm.write_override("low", env)
            watcher = hpm.HyprPowerWatcher(env)
            watcher.current_ui = "full"
            with mock.patch.object(hpm, "apply_mode", return_value=True) as mock_apply:
                watcher._handle_dbus_lines(["  'ActiveProfile': <'balanced'>"])
                self.assertIsNone(hpm.read_override(env))
                self.assertEqual(watcher.current_ui, "full")
                mock_apply.assert_called_once_with("full", env, reason="mode balanced")


if __name__ == "__main__":
    unittest.main()
