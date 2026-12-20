"""Run with python -m unittest discover -s tests -p test_tower_msix.py."""
import importlib.util
from pathlib import Path
import subprocess
import unittest
from unittest.mock import Mock, patch

spec = importlib.util.spec_from_file_location(
    "tower_msix", Path(__file__).resolve().parents[1] / "src" / "tower_msix.py")
msix = importlib.util.module_from_spec(spec)
spec.loader.exec_module(msix)


class DesktopTests(unittest.TestCase):
    def setUp(self):
        self.state = Mock(routed=True, enforce=True, proxy_port=9123)
        self.state.claude_allowed.return_value = True
        self.listener = Mock(return_value=True)
        for name, target, attr in [("probe", msix, "inspect"),
                                   ("child", subprocess, "Popen")]:
            p = patch.object(target, attr)
            setattr(self, name, p.start())
            self.addCleanup(p.stop)
        self.probe.return_value = ("v1/app/Claude.exe", 0)
        self.child.return_value.wait.side_effect = subprocess.TimeoutExpired("app", 1)

    def launch(self):
        return msix.launch(self.state, self.listener,
                           lambda port: "--proxy-server=http://127.0.0.1:%d" % port)

    def test_guard(self):
        for field in ("routed", "enforce"):
            setattr(self.state, field, False)
            self.assertIn("error", self.launch())
            setattr(self.state, field, True)
        self.listener.return_value = False
        self.assertIn("error", self.launch())
        self.listener.return_value = True
        self.state.claude_allowed.side_effect = [False, True, False]
        self.assertIn("error", self.launch())
        self.assertIn("error", self.launch())
        self.child.assert_not_called()

    def test_busy_or_missing(self):
        self.probe.return_value = ("v1/app/Claude.exe", 1)
        self.assertIn("error", self.launch())
        self.probe.side_effect = OSError("missing")
        self.assertIn("error", self.launch())
        self.child.assert_not_called()

    def test_updates_and_proxy(self):
        for path in ("v1/app/Claude.exe", "v2/app/Claude.exe"):
            self.probe.return_value = (path, 0)
            self.assertTrue(self.launch()["ok"])
            args, kwargs = self.child.call_args
            proxy = "http://127.0.0.1:9123"
            self.assertEqual(args[0], [path, "--proxy-server=" + proxy])
            self.assertEqual(kwargs["env"]["HTTPS_PROXY"], proxy)
            self.assertIsNone(msix.snapshot()["guarded"])

    def test_exit_and_denied(self):
        self.child.return_value.wait.side_effect = None
        self.assertIn("error", self.launch())
        self.child.side_effect = PermissionError()
        self.assertIn("error", self.launch())
