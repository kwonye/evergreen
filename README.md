# Evergreen

<img src="docs/assets/evergreen.png" width="104" height="104" alt="">

**Mac app updates, on your terms.** See which apps have updates in one place, install the ones Evergreen supports, and choose when your running apps can restart.

[Website](https://kwonye.github.io/evergreen/) · [Releases](https://github.com/kwonye/evergreen/releases) · [Report an issue](https://github.com/kwonye/evergreen/issues/new)

## Get Evergreen

[**Download Evergreen for Mac**](https://github.com/kwonye/evergreen/releases/latest) · macOS 14 or later · Apple silicon and Intel

Under **Assets**, choose `Evergreen-<version>.zip`, not the source code ZIP. Open the ZIP, drag **Evergreen.app** into **Applications**, and launch it from there.

Guided setup walks you through App Store updates, when to restart apps, scheduling, opening Evergreen at login, and macOS permission to replace apps. Choose **Not Now** to skip setup, or return to it in **Settings → General → Set Up Evergreen…**.

## Check and install updates

Press **⌘1** to open **All Updates** (apps and packages together when a package manager is installed), **⌘2** for **Apps**, or **⌘3** for **Packages**. In any pane, use the toolbar search field to find an app or package by name, status, or action.

1. Choose **Check for Updates** to refresh results without closing apps or installing anything. Evergreen also checks on launch, hourly while open, and after an update run. It refreshes installed versions when you return.
2. If some checks didn’t finish, choose **Review Checks** to see the affected items or **Check Again** to retry. Evergreen also names any package managers it couldn’t read. **Installed** separates incomplete checks, manual steps, and excluded items.
3. Choose **Update All…** to check again and review eligible updates. With a search or category filter, **Update Matches…** limits the review to matching items. **Update All…** in the menu bar always requests a review across apps and packages.
4. Select the items you want or choose **Skip running** to leave running apps alone. If a selected app opens or closes during review, Evergreen deselects it and asks you to review again. Evergreen installs only the items you confirm, one at a time.

You can also install a single update with **Update**. **Check and Update** can install an update if one is found. For Mac App Store apps, choose **Update…** beside an eligible app and confirm **Enable and Update** the first time. Other releases link to the app or its release page.

In **History**, select **Latest run** under **All Runs** to read the report stored on your Mac. **No Runs Yet** means reports will appear after your first update or scheduled run.

**Managed separately** lists recognized helpers, installers, and local development builds. When a helper matches one installed app or package, its row shows the result of that check. Only the app or package is included in **Update All…**.

Evergreen can install compatible Sparkle and Electron releases, including ZIP-only Electron releases, and supports Google Updater and Microsoft AutoUpdate. System updates open **System Settings**. For eligible Mac App Store apps, you can opt in to installation in **Settings → Updates**. macOS may ask for administrator approval. Leave Docker Desktop updates off if you can’t interrupt its workloads.

**Packages** finds package managers on your login shell’s `PATH`. It checks Homebrew formulae and casks, npm, pnpm, Yarn Classic, Bun, Volta packages, uv, pipx, pip user installs, RubyGems user installs, LuaRocks, Cargo, Go, Composer, mise global tools, .NET global tools, GitHub CLI extensions and active MacPorts ports. MacPorts upgrades stay in Terminal. See [package scope](docs/configuration.md#package-scope) for details.

Evergreen leaves project dependencies and temporary runner caches alone. If you use `npx`, `bunx` or `uvx`, a tool appears here when you install it globally with a supported manager.

In the menu bar, the Evergreen icon shows what’s running, when the last run started, or whether an update window was missed. From there, you can **Check for Other App Updates**, open **History** or **Settings…**, or select **Run Updates Now** when a missed run is available. **Quit Evergreen** is disabled while updates are being applied. Show or hide the icon in **Settings → General**.

## Choose when apps can restart

- **Protect apps you don’t want interrupted.** Add them to **Whitelist** and Evergreen will skip them, including during **Update All**. If missed runs are set to catch up automatically, adding protection won’t cancel a pending run for your other apps.
- **Run on your schedule.** In **Settings → Schedule**, enable automatic runs for Apps, Packages, or both. Enable **Run in background when Evergreen is closed** to keep the schedule active while you’re signed in. Evergreen runs within 30 minutes of the scheduled time. Each run checks the selected apps and packages again, even if Evergreen just checked. If your Mac was asleep, off or locked then, Evergreen runs the missed updates as soon as the Mac is awake and unlocked, unless the next scheduled run is less than two hours away. If the network is still reconnecting, Evergreen waits and retries. To be reminded instead, turn off **Run missed updates when you’re back**; Evergreen then offers **Run Updates Now** when there are updates it can install. Click **Missed Run Notifications…** to allow those reminders. If you previously denied permission, the button opens macOS notification settings, where you can allow notifications for Evergreen.
- **Review what will restart.** Scheduled runs can restart already-up-to-date apps unless you turn that off. Apps without a supported updater are left alone by default; you can opt in to restarting them to activate updates they’ve already downloaded.

Evergreen asks apps to quit normally. It never force-quits, dismisses save dialogs, or reboots your Mac. **Save your work first:** even a normal quit can lose an unsaved form, a private browsing session, or a meeting connection.

## More help

- **Update Evergreen itself:** Release builds check for a new version of Evergreen every day and install it automatically. Evergreen waits until no update is running and you haven’t used it for a minute, then installs the new version and reopens. If its window was closed, it stays closed. Before each scheduled run, Evergreen also checks for a new version of itself and installs it first, even if you’re using Evergreen, so the run uses the latest version. When Evergreen is closed, the background agent installs the new version and leaves Evergreen closed. To install a downloaded version right away, choose **Install Evergreen … and Reopen** from the menu bar icon, or **Install and Reopen** in **Settings → General → Evergreen Updates**. You can also turn off automatic checks or installation there, and choose **Check for Evergreen Updates…** at any time. These controls update Evergreen itself; schedules for your other apps are separate. If your copy has no **Check for Evergreen Updates…** command, download the latest release once to get automatic updates.
- **Use a script or an external scheduler, or migrate from Daybreak:** See the [command-line guide](docs/cli.md).
- **Privacy** — Official releases share anonymous usage with PostHog by default. Turn it off in **Settings → General → Privacy → Share anonymous usage**. Events include a random identifier, Evergreen version, launches, panes viewed, setup completion, and update outcomes with approximate counts. Update problems, including scheduled ones, use a separate random ID per event and include the updater family, problem type and a [hashed code](docs/architecture.md#update-problems) that can identify known software. Names, paths, settings, error text and reports stay on your Mac.
- **Diagnose an update:** See [troubleshooting](docs/troubleshooting.md). When reporting an issue, include your macOS and Evergreen versions and what you saw. Keep private paths and reports out of public issues.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for local builds, code, tests, and release procedures.
