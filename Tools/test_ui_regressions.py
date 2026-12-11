import pathlib
import sys
import tempfile
import unittest

from swift_regression import ROOT, compile_fixture, run_fixture


class AccountMenuRegressions(unittest.TestCase):
    def test_remove_menu_includes_all_provider_columns(self):
        source = (ROOT / "Sources/Notchlimits/App/AppDelegate.swift").read_text()
        menu = source.split("let removeSubmenu = NSMenu()", 1)[1].split("removeItem.submenu", 1)[0]
        self.assertRegex(menu, r"(?m)^\s*let allColumns = store\.columns$")

    def test_unavailable_accounts_disable_switch_and_remove_entries(self):
        source = (ROOT / "Sources/Notchlimits/App/AppDelegate.swift").read_text()
        for menu, action in (("removeSubmenu", "removeColumn"), ("submenu", "switchAppAccount")):
            with self.subTest(action=action):
                self.assertIn(f"{menu}.autoenablesItems = false", source)
                entry = source.split(f"#selector({action}(_:))", 1)[1].split(f"{menu}.addItem(entry)", 1)[0]
                self.assertIn("entry.isEnabled = store.account(for: column.id) != nil", entry)


@unittest.skipUnless(sys.platform == "darwin", "Notchlimits runs on macOS")
class TimeLabelRegressions(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.build = tempfile.TemporaryDirectory(prefix="notchlimits-ui-tests-")
        cls.addClassCleanup(cls.build.cleanup)
        cls.executable = compile_fixture(cls.build.name, "TimeLabels", [
            "Model/Models.swift", "UI/Theme.swift", "UI/ColumnView.swift",
        ])

    def check_scenario(self, scenario):
        with tempfile.TemporaryDirectory(prefix="notchlimits-ui-fixture-") as directory:
            result = run_fixture(
                self.executable, scenario, pathlib.Path(directory),
                ROOT / "Resources/en.lproj/Localizable.strings",
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_reset_countdown_updates_without_new_usage_data(self):
        self.check_scenario("reset")

    def test_stale_age_updates_without_new_usage_data(self):
        self.check_scenario("age")
