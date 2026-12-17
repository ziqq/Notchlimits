import pathlib
import sys
import tempfile
import unittest

from swift_regression import compile_fixture, run_fixture


CLI = """
import json
import os
import pathlib
import stat
import sys

scenario = os.environ["NOTCHLIMITS_GROK_FIXTURE"]
assert os.environ["GROK_AUTH_PATH"] == os.environ["NOTCHLIMITS_GROK_FIXTURE_AUTH"]
assert "GROK_AUTH" not in os.environ
reset = "2026-12-20T10:30:00Z"
if sys.argv[1:] == ["agent", "--no-leader", "stdio"]:
    for line in sys.stdin:
        request = json.loads(line)
        reply = {"jsonrpc": "2.0", "id": request["id"]}
        if request["method"] == "initialize":
            reply["result"] = {"protocolVersion": 1}
        elif request["method"] == "_x.ai/auth/info":
            reply["result"] = {"email": "fixture@example.invalid"}
        elif request["method"] == "_x.ai/billing":
            if scenario == "legacy":
                reply["result"] = {"subscription_tier": "SuperGrok", "config": {
                    "creditUsagePercent": 41, "billingPeriodEnd": reset,
                    "currentPeriod": {"type": "USAGE_PERIOD_TYPE_WEEKLY", "end": "invalid"},
                }}
            elif scenario == "legacy-error":
                reply["error"] = {"code": -32603, "message": "Upstream billing error"}
            else:
                reply["error"] = {"code": -32601, "message": "Method not found", "data": "_x.ai/billing"}
        else:
            raise AssertionError("Unexpected RPC")
        print(json.dumps(reply), flush=True)
else:
    assert sys.argv[1:4] == ["usage", "--json", "--leader-socket"] and len(sys.argv) == 5
    socket = pathlib.Path(sys.argv[4])
    assert socket.is_absolute() and len(str(socket) + ".daemon") < 104
    assert stat.S_IMODE(socket.parent.stat().st_mode) == 0o700
    assert os.environ["GROK_AGENT_HOST_SOCKET"] == str(socket) + ".daemon"
    assert os.environ["GROK_SHARED_DAEMON"] == "0"
    assert os.environ["GROK_SHARED_DAEMON_KEEP_ALIVE"] == "0"
    assert scenario not in ("legacy", "legacy-error")
    pathlib.Path(os.environ["NOTCHLIMITS_GROK_FIXTURE_AUTH"]).with_suffix(".socket").write_text(str(socket))
    if scenario == "signed-out":
        print("Error: not signed in. To authenticate without a browser, run:", file=sys.stderr)
        sys.exit(1)
    print("background service diagnostic", file=sys.stderr)
    if scenario == "malformed":
        print("unexpected output")
    else:
        print(json.dumps({"status": "noBillingData" if scenario == "no-billing-data" else "ok",
                          "plan": "Free", "period": None,
                          "usedPercent": None if scenario in ("without-percent", "empty") else 34.5,
                          "resetsAt": None if scenario == "empty" else reset, "payAsYouGo": {"mode": "off"}, "partialFailure": None}, indent=2))
"""


@unittest.skipUnless(sys.platform == "darwin", "Notchlimits runs on macOS")
class GrokUsageRegressions(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        build = tempfile.TemporaryDirectory(prefix="notchlimits-grok-tests-")
        cls.addClassCleanup(build.cleanup)
        cls.executable = compile_fixture(build.name, "GrokUsage", [
            "Model/Models.swift", "Model/Account.swift", "Core/Localization.swift",
            "Core/UsageProcess.swift", "UI/Theme.swift", "Providers/GrokProvider.swift", "Providers/KimiProvider.swift",
        ])
        cls.cli = pathlib.Path(build.name) / "grok"
        cls.cli.write_text(f"#!{sys.executable}\n" + CLI)
        cls.cli.chmod(0o700)

    def test_account_usage_across_cli_versions(self):
        for scenario in ("unified", "legacy", "without-percent", "empty", "signed-out", "malformed", "no-billing-data", "legacy-error"):
            with self.subTest(scenario=scenario), tempfile.TemporaryDirectory() as directory:
                result = run_fixture(self.executable, scenario, directory, self.cli)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                marker = pathlib.Path(directory) / "selected-auth.socket"
                if scenario in ("legacy", "legacy-error"):
                    self.assertFalse(marker.exists())
                else:
                    self.assertFalse(pathlib.Path(marker.read_text()).parent.exists())


    def test_kimi_accepts_an_empty_quota(self):
        with tempfile.TemporaryDirectory() as directory:
            result = run_fixture(self.executable, "kimi", directory)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
