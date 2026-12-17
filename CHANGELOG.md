# Changelog


## 1.6.0 - 17/12/2026
- **ADDED** — Separate Claude and Codex polling controls pause automatic and manual usage requests and related
  OAuth refreshes.
- **ADDED** — Optional telemetry is off by default for the Kimi and Grok CLI processes that fetch usage. The setting
  allows those processes to follow their own telemetry preferences.
- **CHANGED** — Claude and Codex requests omit system language preferences. OAuth requests use a Notchlimits
  user agent without the system networking and OS versions.
- **FIXED** — Account renewal, switching and removal preserve the original credential owner and do not publish
  usage or restore a backup under a replacement account.
- **FIXED** — KIMI and GROK show “Usage unavailable” when a successful response contains no limits, and clear old
  usage values. GROK reads account limits through `grok usage --json` on current CLI versions.


## 1.5.3 - 12/11/2026
- **CHANGED**: The update dialog follows the system layout, with a leading icon and text and two equally wide buttons.
- **FIXED**: GROK aligns its unavailable usage and reset rows with adjacent columns and shows an empty gray track.


## 1.5.2 - 12/11/2026
- **FIXED**: KIMI and GROK show the plan and account email when the CLI provides them.
- **CHANGED**: GROK shows “Usage unavailable” when the response contains a reset date without a usage percentage.


## 1.5.1 - 12/11/2026
- **FIXED**: The update dialog is narrower, with a centered description and spacing that fits the text.
- **CHANGED**: The panel and column menus use the shorter labels KIMI and GROK.


## 1.5.0 - 11/11/2026
- **ADDED**: Kimi Code and Grok Build columns. Notchlimits discovers existing CLI logins and polls usage through
  temporary CLI processes. The CLIs handle token renewal. Extra CLI profiles can be monitored alongside the primary account.


## 1.4.0 - 13/10/2026
- **CHANGED**: In-app updates use Sparkle 2.10.0 with signed appcasts and Ed25519-verified archives. Checks remain
  manual, with a compact prompt for ordinary updates; Sparkle handles download, installation and relaunch.
- **CHANGED**: Release builds use the pinned Apple Development certificate for `a.a.ustinoff@gmail.com`, including
  Sparkle's embedded helpers. ZIP downloads remain available to migrate from the previous updater.
- **REMOVED**: The custom shell-based app replacement and update progress window.


## 1.3.1 - 13/10/2026
- **ADDED**: A **Show telemetry** context-menu toggle. Turning it off hides the battery, charger and
  USB-C indicators and stops polling them. The choice survives restarts; telemetry is on by default.
- **FIXED**: Removed the expanding spacer below column contents so the footer follows their actual height.
- **CHANGED**: The context menu is grouped into About; Refresh, Settings and updates; accounts and removal;
  hiding, renaming and showing columns; and Quit Notchlimits. Settings contains telemetry, Keep Awake, launch at login
  and the hotkey.
- **FIXED**: On narrow panels, the indicators move to a separate row while the update caption stays intact.
- **ADDED**: Indicator details are available through Tab after opening with the hotkey, or by clicking. VoiceOver
  receives labels, states and detailed battery, charger and port values.
- **FIXED**: Clicking Settings toggles keeps the menu and panel open, with checkmarks updating immediately.


## 1.3.0 - 12/10/2026
- **CHANGED**: The app is now called Notchlimits everywhere, matching the GitHub repository: `Notchlimits.app`, the
  executable, the About panel, the DMG and release assets. The `~/Library/Application Support/NotchLimits` folder is
  renamed on first launch, and the in-app updater installs the new bundle as `Notchlimits.app`.
- **ADDED**: Keep Awake — two independent modes in the context menu, **Keep Mac awake** and **Keep display on**. Uses
  standard IOKit power assertions: no administrator password, and a crash or quit always lets the Mac sleep again.
  Each mode has a chip in the panel footer that lights up while it's on.
- **CHANGED**: The bundle identifier is now `dev.ustinoff.notchlimits`. Settings (column names, hidden columns, hotkey,
  cached percentages, usage history) move over from `com.ziqq.notchlimits` on first launch. macOS treats it as a new
  app, so it asks once more for Keychain access and notifications, and **Launch at login** has to be turned on again.
- **CHANGED**: Without any accounts, the panel shows the indicators with a short hint instead of an empty state.
- **ADDED**: Power indicators in the panel footer: charge level with battery temperature, the charging port (MagSafe or
  USB-C N) with live input power over the charger rating, and which USB-C ports are in use. Hovering a chip shows details
  inside the panel: the negotiated charger contract and modes, port protocols, charger voltage, battery voltage and current, health and cycle count. Read from
  IORegistry `AppleSmartBattery` without admin rights, every 5 seconds and only while the panel is open; hidden on Macs
  without a battery.
- **REMOVED**: Unused translations — the old CLI account switcher (`switch.*`), `menu.liquidGlass` and
  `update.checking` — from the generator and all 14 languages.


## 1.2.2 - 05/10/2026
- **FIXED**: Semantic label events queue per issue, pull request, or discussion instead of in one shared queue, so a
  burst of events (for example a pull request closing together with a comment) no longer cancels pending runs. Push,
  branch, and manual runs still share the queue with release issue completion.
- **CHANGED**: Every workflow pins the labeler to the same version.


## 1.2.1 - 05/10/2026
- **FIXED**: Renewing a Claude token no longer risks losing the login. NotchLimits checks it can write to the Keychain
  entry before renewing, keeps a renewed token it failed to save and retries, so a revoked refresh token is never left
  behind for Claude Code to wipe.
- **FIXED**: A network failure while renewing a Claude token shows as a network error instead of "re-auth".
- **FIXED**: "re-auth" on a Claude column signs in with `claude auth login` and prints `claude auth status` right
  after, so you can see whether it worked. Interactive `claude` + `/login` could leave the account signed out silently.
- **FIXED**: The translation generator now preserves all existing keys and current account-switching text in
  all 14 languages; CI verifies complete, repeatable generation without dropping translations.
- **CHANGED**: Release notes are written in English.
- **ADDED**: Self-tests for Codex and Claude token renewal, cleared Claude Keychain entries, and the re-auth scripts;
  the debug probe shows each Claude Keychain entry's fields and whether it is writable, never the values.


## 1.2.0 - 30/09/2026
- **ADDED**: Codex accounts that aren't open in the desktop app renew their sign-in in the background, two days before
  the 10-day token runs out, so they no longer go stale until you switch the app to them. The sign-in in `~/.codex` is
  left to the app and the CLI.
- **CHANGED**: "re-auth" in a column is now a small button: it opens Terminal and signs in to exactly that account
  (`codex login` / `claude` in its own folder), without switching or restarting the desktop app.


## 1.1.2 - 24/09/2026
- **ADDED**: Releases ship a drag-to-Applications DMG (`scripts/build_dmg.sh`) next to the `.zip`, which the in-app
  updater keeps using; `SHA256SUMS.txt` covers both.
- **CHANGED**: README screenshots are re-rendered in English and show the current panel: plan in the subtitle, the
  active-account highlight, and Codex "Early resets".


## 1.1.1 - 23/09/2026
- **CHANGED**: The refresh button now sits right after "Updated … ago" as a light inline icon instead of a boxed button
  in the far corner.
- **FIXED**: "Early resets" lines up with the next limit window in neighbouring columns.


## 1.1.0 - 23/09/2026
- **ADDED**: Desktop app account submenus for Claude and Codex. The list mirrors the panel columns; picking an account
  quits the app and reopens it under that account.
- **ADDED**: Claude desktop app keeps a separate data folder per account; the first switch to an account asks you to
  sign in once.
- **ADDED**: Codex desktop app switching swaps only `~/.codex/auth.json`, so projects, threads, and the sidebar stay in
  place; the plain `codex` CLI uses the same account as the app.
- **ADDED**: The column of the account open in the desktop app is highlighted; the highlight moves only after the app
  has actually relaunched.
- **ADDED**: Adding an account with an empty name (or `main`) signs in to the CLI's standard location (`~/.claude` /
  `~/.codex`) instead of creating a profile, with a warning when it replaces an existing sign-in.
- **ADDED**: Clear errors when switching fails: the app did not quit, or the account has no sign-in.
- **FIXED**: A phantom Claude "main" column no longer appears: a Keychain entry without a login (bare `claude` writes
  one) is not treated as an account until someone signs in to it.
- **FIXED**: Limit windows without a reset date keep their row height, so columns no longer shift against each other.
- **FIXED**: Codex "Early resets" shows the real number of available resets.
- **FIXED**: Dialogs open above the notch panel instead of under it.
- **FIXED**: Incomplete profiles (folder without a sign-in) can be removed from the menu.
- **REMOVED**: The CLI "active account" switcher that swapped the base credentials; it clashed with the app account and
  corrupted the shared Claude sign-in.
- **CHANGED**: Release notes now include the version's section from `CHANGELOG.md`.


## 1.0.2 - 11/09/2026
- **ADDED**: "About Notch Limits" menu item showing the running version.
