import pathlib
import sys
import tempfile
import unittest

import swift_regression
import test_auth_regressions as authentication


@unittest.skipUnless(sys.platform == "darwin", "Notchlimits runs on macOS")
class AuthenticationLifecycleRegressions(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        fixture = tempfile.TemporaryDirectory(prefix="notchlimits-auth-lifecycle-")
        cls.addClassCleanup(fixture.cleanup)
        support = (swift_regression.FIXTURES / "Authentication.swift").read_text().split("\n@main\n", 1)[0]
        rename = "return Darwin.renameatx_np(fromFD, from, toFD, to, flags)"
        assert support.count(rename) == 1
        support = support.replace(rename, """let result = Darwin.renameatx_np(fromFD, from, toFD, to, flags)
    if result == 0, CLIRepairFault.scenario == "prepare-cut",
       String(cString: to).hasPrefix(".notchlimits-removed-") { Darwin._exit(75) }
    return result""")
        scenarios = (swift_regression.FIXTURES / "Lifecycle$Authentication.swift").read_text()
        cls.fixture_path = pathlib.Path(fixture.name) / "Lifecycle$Authentication.swift"
        cls.fixture_path.write_text(support + "\n" + scenarios)
        authentication.AuthenticationRegressions.setUpClass.__func__(cls)

    check_scenario = authentication.AuthenticationRegressions.check_scenario

    def test_native_directory_replaced_during_creation(self):
        self.check_scenario("create")

    def test_switch_file_retarget_early(self):
        self.check_scenario("switch:file:retarget:early")

    def test_switch_file_stable_early(self):
        self.check_scenario("switch:file:stable:early")

    def test_switch_file_retarget_late(self):
        self.check_scenario("switch:file:retarget:late")

    def test_switch_file_stable_late(self):
        self.check_scenario("switch:file:stable:late")

    def test_renew_file_promote(self):
        self.check_scenario("renew:file:promote")

    def test_renew_file_retarget(self):
        self.check_scenario("renew:file:retarget")

    def test_renew_file_stable(self):
        self.check_scenario("renew:file:stable")

    def test_switch_keyring_retarget_early(self):
        self.check_scenario("switch:keyring:retarget:early")

    def test_switch_keyring_stable_early(self):
        self.check_scenario("switch:keyring:stable:early")

    def test_switch_keyring_retarget_late(self):
        self.check_scenario("switch:keyring:retarget:late")

    def test_switch_keyring_stable_late(self):
        self.check_scenario("switch:keyring:stable:late")

    def test_renew_keyring_promote(self):
        self.check_scenario("renew:keyring:promote")

    def test_renew_keyring_retarget(self):
        self.check_scenario("renew:keyring:retarget")

    def test_renew_keyring_stable(self):
        self.check_scenario("renew:keyring:stable")

    def test_switch_auto_file_retarget_early(self):
        self.check_scenario("switch:auto-file:retarget:early")

    def test_switch_auto_file_stable_early(self):
        self.check_scenario("switch:auto-file:stable:early")

    def test_switch_auto_file_retarget_late(self):
        self.check_scenario("switch:auto-file:retarget:late")

    def test_switch_auto_file_stable_late(self):
        self.check_scenario("switch:auto-file:stable:late")

    def test_renew_auto_file_promote(self):
        self.check_scenario("renew:auto-file:promote")

    def test_renew_auto_file_retarget(self):
        self.check_scenario("renew:auto-file:retarget")

    def test_renew_auto_file_stable(self):
        self.check_scenario("renew:auto-file:stable")

    def test_switch_auto_retarget_early(self):
        self.check_scenario("switch:auto:retarget:early")

    def test_switch_auto_stable_early(self):
        self.check_scenario("switch:auto:stable:early")

    def test_switch_auto_retarget_late(self):
        self.check_scenario("switch:auto:retarget:late")

    def test_switch_auto_stable_late(self):
        self.check_scenario("switch:auto:stable:late")

    def test_renew_auto_promote(self):
        self.check_scenario("renew:auto:promote")

    def test_renew_auto_retarget(self):
        self.check_scenario("renew:auto:retarget")

    def test_renew_auto_stable(self):
        self.check_scenario("renew:auto:stable")

    def test_switch_file_replace_early(self):
        self.check_scenario("switch:file:replace:early")

    def test_switch_file_replace_late(self):
        self.check_scenario("switch:file:replace:late")

    def test_renew_file_replace(self):
        self.check_scenario("renew:file:replace")

    def test_switch_file_mode_early(self):
        self.check_scenario("switch:file:mode:early")

    def test_switch_file_mode_late(self):
        self.check_scenario("switch:file:mode:late")

    def test_renew_file_mode(self):
        self.check_scenario("renew:file:mode")

    def test_usage_codex_file_replace(self):
        self.check_scenario("usage:codex:file:replace")

    def test_usage_codex_file_failure(self):
        self.check_scenario("usage:codex:file:failure")

    def test_usage_codex_file_stable(self):
        self.check_scenario("usage:codex:file:stable")

    def test_usage_codex_file_metadata(self):
        self.check_scenario("usage:codex:file:metadata")

    def test_usage_codex_file_renew(self):
        self.check_scenario("usage:codex:file:renew")

    def test_usage_codex_keyring_replace(self):
        self.check_scenario("usage:codex:keyring:replace")

    def test_usage_codex_keyring_failure(self):
        self.check_scenario("usage:codex:keyring:failure")

    def test_usage_codex_keyring_stable(self):
        self.check_scenario("usage:codex:keyring:stable")

    def test_usage_codex_keyring_metadata(self):
        self.check_scenario("usage:codex:keyring:metadata")

    def test_usage_codex_keyring_renew(self):
        self.check_scenario("usage:codex:keyring:renew")

    def test_usage_codex_keyring_queued_directory_replace(self):
        self.check_scenario("usage-keychain-owner:replace")

    def test_usage_codex_keyring_queued_directory_stable(self):
        self.check_scenario("usage-keychain-owner:stable")

    def test_usage_codex_auto_file_replace(self):
        self.check_scenario("usage:codex:auto-file:replace")

    def test_usage_codex_auto_file_failure(self):
        self.check_scenario("usage:codex:auto-file:failure")

    def test_usage_codex_auto_file_stable(self):
        self.check_scenario("usage:codex:auto-file:stable")

    def test_usage_codex_auto_file_metadata(self):
        self.check_scenario("usage:codex:auto-file:metadata")

    def test_usage_codex_auto_file_renew(self):
        self.check_scenario("usage:codex:auto-file:renew")

    def test_usage_codex_auto_replace(self):
        self.check_scenario("usage:codex:auto:replace")

    def test_usage_codex_auto_failure(self):
        self.check_scenario("usage:codex:auto:failure")

    def test_usage_codex_auto_stable(self):
        self.check_scenario("usage:codex:auto:stable")

    def test_usage_codex_auto_metadata(self):
        self.check_scenario("usage:codex:auto:metadata")

    def test_usage_codex_auto_renew(self):
        self.check_scenario("usage:codex:auto:renew")

    def test_usage_claude_file_replace(self):
        self.check_scenario("usage:claude:file:replace")

    def test_usage_claude_file_failure(self):
        self.check_scenario("usage:claude:file:failure")

    def test_usage_claude_file_stable(self):
        self.check_scenario("usage:claude:file:stable")

    def test_usage_claude_file_metadata(self):
        self.check_scenario("usage:claude:file:metadata")

    def test_usage_claude_file_renew(self):
        self.check_scenario("usage:claude:file:renew")

    def test_usage_claude_keyring_replace(self):
        self.check_scenario("usage:claude:keyring:replace")

    def test_usage_claude_keyring_failure(self):
        self.check_scenario("usage:claude:keyring:failure")

    def test_usage_claude_keyring_stable(self):
        self.check_scenario("usage:claude:keyring:stable")

    def test_usage_claude_keyring_metadata(self):
        self.check_scenario("usage:claude:keyring:metadata")

    def test_usage_claude_keyring_renew(self):
        self.check_scenario("usage:claude:keyring:renew")

    def test_usage_codex_file_reauth(self):
        self.check_scenario("usage:codex:file:reauth")

    def test_usage_codex_keyring_reauth(self):
        self.check_scenario("usage:codex:keyring:reauth")

    def test_usage_codex_auto_file_reauth(self):
        self.check_scenario("usage:codex:auto-file:reauth")

    def test_usage_codex_auto_reauth(self):
        self.check_scenario("usage:codex:auto:reauth")

    def test_usage_claude_file_reauth(self):
        self.check_scenario("usage:claude:file:reauth")

    def test_usage_claude_keyring_reauth(self):
        self.check_scenario("usage:claude:keyring:reauth")

    def test_usage_codex_file_restart_replace(self):
        self.check_scenario("usage:codex:file:restart-replace")

    def test_usage_codex_file_restart_stable(self):
        self.check_scenario("usage:codex:file:restart-stable")

    def test_usage_codex_file_restart_renew(self):
        self.check_scenario("usage:codex:file:restart-renew")

    def test_usage_codex_keyring_restart_replace(self):
        self.check_scenario("usage:codex:keyring:restart-replace")

    def test_usage_codex_keyring_restart_stable(self):
        self.check_scenario("usage:codex:keyring:restart-stable")

    def test_usage_codex_keyring_restart_renew(self):
        self.check_scenario("usage:codex:keyring:restart-renew")

    def test_usage_codex_auto_file_restart_replace(self):
        self.check_scenario("usage:codex:auto-file:restart-replace")

    def test_usage_codex_auto_file_restart_stable(self):
        self.check_scenario("usage:codex:auto-file:restart-stable")

    def test_usage_codex_auto_file_restart_renew(self):
        self.check_scenario("usage:codex:auto-file:restart-renew")

    def test_usage_codex_auto_restart_replace(self):
        self.check_scenario("usage:codex:auto:restart-replace")

    def test_usage_codex_auto_restart_stable(self):
        self.check_scenario("usage:codex:auto:restart-stable")

    def test_usage_codex_auto_restart_renew(self):
        self.check_scenario("usage:codex:auto:restart-renew")

    def test_usage_claude_file_restart_replace(self):
        self.check_scenario("usage:claude:file:restart-replace")

    def test_usage_claude_file_restart_stable(self):
        self.check_scenario("usage:claude:file:restart-stable")

    def test_usage_claude_file_restart_renew(self):
        self.check_scenario("usage:claude:file:restart-renew")

    def test_usage_claude_keyring_restart_replace(self):
        self.check_scenario("usage:claude:keyring:restart-replace")

    def test_usage_claude_keyring_restart_stable(self):
        self.check_scenario("usage:claude:keyring:restart-stable")

    def test_usage_claude_keyring_restart_renew(self):
        self.check_scenario("usage:claude:keyring:restart-renew")

    def test_usage_codex_auto_restart_denied(self):
        self.check_scenario("usage:codex:auto:restart-denied")

    def test_usage_claude_keyring_restart_denied(self):
        self.check_scenario("usage:claude:keyring:restart-denied")

    def test_usage_codex_file_restart_unowned(self):
        self.check_scenario("usage:codex:file:restart-unowned")

    def test_usage_warm_relogin_before_poll(self):
        for provider, modes in (("claude", ("file", "keyring")), ("codex", ("file", "keyring", "auto-file", "auto"))):
            for mode in modes:
                with self.subTest(provider=provider, mode=mode):
                    self.check_scenario(f"usage:{provider}:{mode}:warm-replace")

    def check_warm_keychain(self, phase):
        for provider, mode in (("claude", "keyring"), ("codex", "keyring"), ("codex", "auto")):
            with self.subTest(provider=provider, mode=mode):
                self.check_scenario(f"usage:{provider}:{mode}:warm-{phase}")

    def test_usage_warm_relogin_during_keychain_denial(self):
        self.check_warm_keychain("replace-denied")

    def test_usage_warm_poll_during_keychain_denial(self):
        self.check_warm_keychain("poll-denied")

    def test_usage_warm_unchanged_login_after_keychain_denial(self):
        self.check_warm_keychain("stable-denied")

    def test_usage_warm_unchanged_login_while_keychain_busy(self):
        self.check_warm_keychain("busy")

    def test_opening_panel_does_not_poll_fresh_usage_hidden_by_busy_keychain(self):
        self.check_warm_keychain("panel-busy")

    def test_opening_panel_does_not_poll_fresh_usage_without_persisted_cache(self):
        self.check_scenario("usage:claude:keyring:warm-panel-busy-no-cache")

    def test_usage_metadata_outage_preserves_history_until_ownership_is_known(self):
        for phase in ("metadata-continue", "metadata-logout"):
            self.check_warm_keychain(phase)

    def test_usage_metadata_outage_keeps_known_keychain_epoch_when_auto_fallback_exists(self):
        self.check_scenario("usage:codex:auto:warm-metadata-fallback")

    def test_incomplete_primary_return_discovery_preserves_recovery_usage(self):
        self.check_scenario("usage-recovery-scan")

    def test_file_discovery_errors_preserve_usage_until_confirmed_logout(self):
        for provider in ("codex", "claude"):
            with self.subTest(provider=provider):
                self.check_scenario(f"usage:{provider}:file:warm-file-outage")

    def test_opening_panel_does_not_wait_for_busy_codex_snapshot(self):
        self.check_scenario("usage-panel-swap-busy")

    def test_unavailable_profile_replaces_stale_relogin_status(self):
        self.check_scenario("usage-unavailable-reauth")

    def test_returning_profile_rechecks_a_failed_poll_even_with_fresh_cache(self):
        self.check_scenario("usage-unavailable-failure")

    def test_codex_polling_privacy_and_pausing_around_refresh(self):
        for phase in ("before-send", "in-flight", "resume-after-denied-get"):
            with self.subTest(phase=phase):
                self.check_scenario(f"codex-polling-privacy:{phase}")

    def test_claude_polling_privacy_and_pausing_during_refresh(self):
        for phase in ("in-flight", "resume-after-denied-get"):
            with self.subTest(phase=phase):
                self.check_scenario(f"claude-polling-privacy:{phase}")

    def test_returning_profile_preserves_its_rate_limit_backoff(self):
        self.check_scenario("usage-unavailable-backoff")

    def test_claude_keychain_login_keeps_usage_when_managed_inventory_is_unreadable(self):
        self.check_scenario("usage-claude-inventory-outage")

    def test_cli_profiles_keep_usage_when_credentials_or_inventory_are_unreadable(self):
        self.check_scenario("usage-cli-file-outage")

    def test_cli_removal_waits_for_the_active_poll(self):
        for provider in ("kimi", "grok"):
            with self.subTest(provider=provider):
                self.check_scenario(f"remove-cli-during-poll:confirm:{provider}")

    def test_cancelling_cli_removal_allows_polling_to_resume(self):
        self.check_scenario("remove-cli-during-poll:cancel:grok")

    def test_cli_removal_refuses_a_directory_changed_during_the_active_poll(self):
        for provider in ("kimi", "grok"):
            for mode in ("replace", "retarget"):
                with self.subTest(provider=provider, mode=mode):
                    self.check_scenario(f"remove-cli-during-poll:{mode}:{provider}")

    def test_cli_removal_retries_an_interrupted_cleanup(self):
        self.check_scenario("cli-removal-replay:unlink-fails")

    def test_cli_removal_recovers_across_process_exit(self):
        for phase in ("prepare", "prepare-replacement", "commit"):
            with self.subTest(phase=phase), tempfile.TemporaryDirectory() as directory:
                cut = swift_regression.run_fixture(self.executable, f"cli-removal-replay:{phase}-cut", directory)
                self.assertEqual(cut.returncode, 75, cut.stdout + cut.stderr)
                replay = swift_regression.run_fixture(self.executable, f"cli-removal-replay:{phase}-replay", directory)
                self.assertEqual(replay.returncode, 0, replay.stdout + replay.stderr)

    def test_remove_cli_login_when_credentials_parent_is_symlinked(self):
        for provider in ("kimi", "grok"):
            with self.subTest(provider=provider):
                self.check_scenario(f"cli-removal-symlink:{provider}")

    def test_remove_kimi_login_from_menu(self):
        self.check_scenario("remove-cli-login:kimi")

    def test_remove_grok_login_from_menu(self):
        self.check_scenario("remove-cli-login:grok")
