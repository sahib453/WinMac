# Launcher translations

Choose **System → Language** and reopen WinMac. The default follows the first preferred
language in macOS. Unsupported languages use English. The selection lives in the app's
`launcherLanguage` preference, independently of saved launch profiles.

Use `L("English text")` for display strings and `LF("Exit code %@", String(code))` for
templates. Use one `%@` per string argument. Keep percentages in ordinary strings.
Never translate a picker tag, environment variable, binding value, path, or command.
Option labels are translated after the value and label have been split. Binding labels
also include the capitalized action names from `controls-defaults.txt`.
For community configs, translate the display fields of bundled examples only. Keep
player submissions, saved switches and copied command lines in their original form.

Keep one UTF-8 entry per line in each `Localizable.strings` file. English source text
is the key and the last fallback. Add new languages by copying `en.lproj`, translating
the values, registering the language and its native name in `LauncherLanguage`, and
adding the table path to `xtask/src/policy.rs`. The build copies all tables before
signing. Extend the language cases in the localization and update tests as well.

From the repository root, run `bash "Build Launcher.command"` and then
`bash tools/macos/tests/launcher-localization.sh`. The test compares saved settings,
commands and process environments without starting the game.
