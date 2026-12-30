# Contributing

## Report a bug

Open an issue with the bug report form. The most useful things to include are your Mac model, your macOS version, which system you were running, and the text from **Logs** (Command-L). Logs can contain file paths with your user name, so check them before you post.

Please don't attach ROMs, or link to leaked ones.

## Change the code

1. Build it as described in the [README](README.md#install).
2. Make your change. Add a test when it affects image formats, booting, input or drawing.
3. Run `./scripts/test.sh`.
4. Open a pull request that says what changed and how you checked it.

## What to keep in mind

- **Simple first.** The home window shows phones. A running system is only the phone. Anything technical goes under Advanced, in the Device menu or behind a shortcut.
- **No fake progress.** Show a percentage only when something is being measured. Show the real error when something fails.
- **Never change the user's files.** Imported images are copied first.
- **Changes to QEMU** go in `engine/patch.py`, which is GPL-2.0-or-later. Everything else is MIT.
