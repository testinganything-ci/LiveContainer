# Refresh while guest occupies host process

Fork patch on branch `refresh-guest-fix`, based on upstream `8db91242de6e8aba139bbb97dcd897dc7ea6294b`.

Changes:
- Harden `RefreshHandler` for a guest-occupied host process: guarded home path, created SideStore container before bookmarking, thrown errors instead of silent false-success, launch/refresh timeouts, exactly-once continuation resume, background assertion, `[LCRefresh]` diagnostics without credential values.
- Discriminate refresh LiveProcess from guest LivePlugIn extensions; bounded child wait.
- Presence-only SideStore Keychain diagnostics (present/absent + OSStatus, no values).
- Optional multitask launch for built-in SideStore UI via long-press menu.

Not included: forced shared Keychain access group (pending device diagnostics), SideStore headless-auth patch (separate fork work).

Device pass criterion: Refresh All shortcut succeeds with a classic guest suspended in the app switcher, guest not reloaded, all apps back to 7 days, three consecutive runs including after reboot.
