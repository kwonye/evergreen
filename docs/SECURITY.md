# Security boundaries

See [architecture](architecture.md) for detailed updater and process identity constraints.

- Updater commands affect only the intended recognized item. Preserve protected-app/whitelist rules, bundle verification, signature and publisher checks, scoped commands, normal termination and confirmation. Never substitute a blanket vendor update, force-quit or bypass authorization.
- App Store updates retain explicit opt-in and macOS authorization. Timeouts are uncertain outcomes, not permission to retry concurrently. Preserve atomic local state, overlap locks and scheduled-run identity.
- Inventory, configuration, reports, paths and app names remain local. Preserve telemetry preferences, property filtering and absence of session capture. Tests use synthetic or disposable fixtures; never send real metrics or identifying inventory from QA.
- Development and release bundles have distinct identities; do not replace the installed app or modify production preferences, schedules, keychains or signing material for testing.
- Credentials remain in approved keychains or CI secrets; never print, commit or copy them. Signing, notarization, distribution and live installs stay within explicit authorization. Fail closed when artifact provenance, updater identity or release authorization is unclear.
