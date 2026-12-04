# Cursor Usage Bar

A macOS menu bar app that shows your Cursor spend for the current billing cycle, e.g. `$96/$1500 · 19d`.

Click it for the details: exact spend, % of limit, today's spend, daily average, projected spend for the billing period, billing period, days left, and plan type. The gear icon opens Settings.

**See usage history** opens a 30-day bar chart of daily spend. It shows the total, the 30-day and billing-period daily averages, and the peak day. Hover a bar to see that day's amount.

## Install

1. Download `cursor-usage-bar.dmg` from the [latest release](../../releases/latest).
2. Open it and drag **Cursor Usage Bar** into **Applications**.
3. Launch it from Applications. It only appears in the menu bar (no Dock icon).

The app is ad-hoc signed, not notarized, so macOS blocks it the first time you open a downloaded copy. To allow it, open **System Settings → Privacy & Security** and click **Open Anyway**. Or run:

```bash
xattr -dr com.apple.quarantine "/Applications/Cursor Usage Bar.app"
```

You must have Cursor installed and be signed in to it. The app reads Cursor's login from your Mac. On Cursor 3.27+, macOS asks once for access to the "Cursor Safe Storage" Keychain item: click **Always Allow**.

### Updates

The app checks this repo's [releases](../../releases) once a day. If there's a newer version, it downloads the DMG, replaces the installed app, and relaunches. To check right away, click **Check for updates** in Settings (gear icon). The installed version appears next to the title. To update only when you choose, turn off **Automatically check for updates daily** in Settings.

Updates need write access to the app's location (e.g. `/Applications`). After an update, macOS asks again for "Cursor Safe Storage" Keychain access (see below).

## Build from source

Requires macOS 13+ and Xcode or the Command Line Tools (`xcode-select --install`).

```bash
git clone https://github.com/nigeltroy-gpt0/cursor-usage-bar.git
cd cursor-usage-bar
./build.sh                       # test build: "build/(Test) Cursor Usage Bar.app"
./build.sh --run                 # test build, launched from build/
./build.sh --install             # test build, copied to /Applications and launched
./build.sh --release --dmg       # real app + build/cursor-usage-bar.dmg (what CI ships)
```

Local builds are test builds by default: **(Test) Cursor Usage Bar**, with bundle ID `com.local.cursorusagebar.test` and a separate process and settings. They never quit or replace an installed main-line copy, and they don't auto-update. Their UI is identical to the real app, but they show stub data by default, so UI work needs no Keychain prompt. To use real data, right-click the menu bar item and choose **Connect to and use live Cursor data**. Pass `--release` to build the real app.

To check UI changes without launching anything, run `./snapshot.sh`. It renders the dropdown and history window with stub data to `build/snapshots/*.png`, in light and dark mode.

The version defaults to the latest git tag. Set `VERSION=1.2.3` to override it.

## Releases

GitHub Actions ([`.github/workflows/release.yml`](.github/workflows/release.yml)) builds the DMG on every push and PR and uploads it as a workflow artifact. Pushing a `v*` tag also publishes a GitHub Release with the DMG attached:

```bash
git tag v1.0.1 && git push origin v1.0.1
```

## Settings

Open Settings with the gear icon in the dropdown, and use **‹ Back** to return.

- **Refresh every:** 1 minute, 5 minutes, 15 minutes, 1 hour, or 1 day. It also refreshes on wake from sleep and when you click ↻.
- **Launch at login:** uses `SMAppService`. If macOS asks, approve it under System Settings → General → Login Items.
- **Hide when screen sharing:** on by default. Automatically hides the menu bar item and usage history window while another app is sharing or recording your screen, and restores them when sharing ends.
- **Projection → Exclude weekends and holidays:** off by default. When it's on, Projected counts only business days: weekdays that aren't Ontario statutory holidays. It divides spend by the business hours elapsed and multiplies by the period's business hours.
- **Spending limit → Limit per billing period:** only shown if your Cursor plan has no spending limit. Set your own limit to get the % used, the progress bar, and `$D/$limit` in the menu bar. Leave it empty for none. If your plan has a limit, the plan's limit is always used.
- **Menu bar → Show percentage instead of dollars:** shows e.g. `7%` instead of `$96/$1,500`. It's disabled when your plan has no limit and you haven't set one.
- **Menu bar → Show days left:** has a sub-option to add a “left” suffix (`19d left`).
- **Updates → Automatically check for updates daily:** on by default. When it's off, the app only updates when you click **Check for updates**.

The menu bar rounds numbers up to keep the text short. The dropdown shows exact values.

## How it works

- **Token:** read-only from Cursor's local state DB
  (`~/Library/Application Support/Cursor/User/globalStorage/state.vscdb`, key `cursorAuth/accessToken`).
  It's re-read on every refresh, so it picks up the new token whenever Cursor rotates it. The token is never stored and is only sent to cursor.com.
  Since Cursor 3.27, the token is encrypted at rest (`cursor-safe-storage:v1:` prefix, Electron `safeStorage`). The app decrypts it with the key in your Keychain under **Cursor Safe Storage**. The first time, macOS asks to allow this: enter your password and click **Always Allow**. Because the app isn't Developer ID–signed, macOS asks again after each update. If you click Deny, background refreshes stop asking until you click ↻.
- **Auth layer** (`Sources/CursorUsageBar/Auth/`), modelled on [CodexBar](https://github.com/steipete/CodexBar)'s Cursor provider:
  - The decrypted token must be a JWT with a `sub` and an `exp`. The user ID (after the last `|` in `sub`) may only contain `A–Z a–z 0–9 . _ -`, so it can't inject into the Cookie header. Tokens expiring within 60 seconds are treated as expired. Identity comes only from the token.
  - Ciphertext must be `v10` plus whole AES blocks. An unknown `cursor-safe-storage` version is never treated as plaintext.
  - Keychain reads try a no-UI query first, and only prompt when needed.
  - Requests go through a dedicated ephemeral `URLSession`: no cookie jar, cache, or credential storage, and redirects only to the same HTTPS origin, so the session cookie can't leak to another host.
  - `swift test` covers all of the above.
- **API:** `GET https://cursor.com/api/usage-summary` with the `WorkosCursorSessionToken` cookie. It returns the billing cycle start and end plus used and limit amounts in cents.
- **Daily average and projection:** calculated per hour, so they don't jump at midnight. With `h` = whole hours elapsed in the billing period (the current hour counts), the app divides by effective hours `H`. For the first 12 hours, `H = 6 + h²/24`, a parabola that keeps a few dollars of early spend from turning into a huge per-day figure. From hour 12 on, `H = h`. The daily average is `spent × 24 / H`, and projected spend is `spent × total period hours / H`.
- **Daily spend:** `POST https://cursor.com/api/dashboard/get-filtered-usage-events` returns individual usage events. The app sums `chargedCents` by local calendar day, which matches the `usage-summary` total.

Note: these are undocumented endpoints used by Cursor's dashboard, so they may change without notice.
