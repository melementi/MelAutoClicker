# MelAutoClicker

A small auto clicker for Windows 11. simple scripts with a simple UI. very optimized and low on resources. 

![MelAutoClicker window](docs/images/screenshot.png)

## Install

Close MelAutoClicker before you install or update. Both installers refuse while it runs. Run an installer again to update.

### Option 1: Setup program

1. Download `MelAutoClicker-Setup-1.1.0.exe` from the [Releases page](https://github.com/melementi/MelAutoClicker/releases).
2. Run it.

The file is not code signed. Windows SmartScreen shows an "unknown publisher" warning. Click More info, then Run anyway.

It installs per user (no admin). It can add a desktop icon. It appears in Settings > Apps > Installed apps.

### Option 2: Script installer

One line in PowerShell (no admin):

```powershell
irm https://raw.githubusercontent.com/melementi/MelAutoClicker/main/install.ps1 | iex
```

It downloads the latest release, installs to `%LOCALAPPDATA%\Programs\MelAutoClicker` and adds a Start Menu shortcut.

From a clone, run `powershell -NoProfile -ExecutionPolicy Bypass -File ".\install.ps1"`. Options: `-Desktop` (desktop shortcut), `-InstallDir`, `-ShortcutDir`. From a clone it installs the files of the clone. A copy of `install.ps1` alone downloads the latest release, or the tag given with `-Version` (example: `-Version v1.0.0`). A relative path is resolved against your current PowerShell folder. The installer refuses a folder that already holds other files.

### Option 3: Run from the folder

No install. See "Start it" below.

## Uninstall

- Setup program: Settings > Apps > Installed apps > MelAutoClicker > Uninstall. It asks whether to delete your saved profiles.
- Script installer: run `powershell -NoProfile -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\Programs\MelAutoClicker\uninstall.ps1"`. If you installed to a custom folder and run `uninstall.ps1` from there, it detects that folder automatically (pass `-ShortcutDir` if you used a custom shortcut folder, or `-InstallDir` when running from elsewhere). It removes only the app files and keeps the folder if it holds anything else. It refuses a folder made by the Setup program. It asks Y/N before it deletes profiles in `%APPDATA%\MelAutoClicker`. Use `-RemoveProfiles` or `-KeepProfiles` to skip the question.

## Start it (run from the folder)

- Installed with either installer: use the Start Menu shortcut.
- From a clone, first step: run this once, from the script's folder, to create `MelAutoClicker.lnk` there, then double-click it. It starts with no console flash.
  `powershell -NoProfile -ExecutionPolicy Bypass -File MelAutoClicker.ps1 -CreateShortcut`
  The shortcut holds the absolute path of the folder. Run the command again if you move the folder.
- From a clone, no setup: double-click `MelAutoClicker.cmd`. It flashes a console window briefly.
- A second launch shows "MelAutoClicker is already running." and exits.
- Closing the window ends the program. Nothing keeps running.

## Hotkeys

Defaults. Both work from any app, and the key press does not reach that app.

- F6: start or stop.
- F7: record the current cursor position as a point.

You can change both under **More options** in the Start / Stop and Record key pickers. Allowed keys are F1 to F24 without modifiers, except F12. The two keys must differ. F7 is ignored while a run or countdown is active, and in Cursor mode.

## Options

Click
- Button: Left, Right or Middle.
- Type: Single or Double. A double click counts as one click.
- Hold (ms): 0 to 50. Applied to each click in a double click. Total hold must be less than the shortest delay.

Timing
- Delay mode: Fixed or Random.
- Delay (ms): 1 to 3600000. Fixed mode.
- Min delay and Max delay (ms): 1 to 3600000. Random mode. Min must not exceed Max. A new random delay is drawn for each click.
- Start timer (s): 0 to 3600. Counts down before the first click. F6 or Stop cancels it.
- Duration (s): 0 to 86400. 0 means no limit. The clock starts at the first click.
- Max clicks: 0 or more. 0 means no limit. The run stops right after the last click.

Position
- Cursor: click where the cursor is. The program never moves the mouse.
- Fixed point: move to one recorded point, then click. F7 replaces the first point and keeps the rest of the list.
- Sequence: click each recorded point in order, then loop. Max clicks and duration count across the whole sequence. A point's Delay (ms) column overrides the global delay for the wait after that point. Leave it empty for no override.
- Point list buttons: Add, Remove, Clear, Up, Down. You can also edit X, Y and Delay in the grid. Add appends a 0,0 row for you to edit.
- Movement: Jump (move straight to the point) or Glide (smooth move over Glide ms). Glide is 0 to 2000 ms and must be less than the shortest delay minus total hold time. Glide delays the first click by the glide time.
- Jitter (px): 0 to 50. Each click lands within this many pixels of the point on each axis.
- Stop on manual mouse move: on by default. The run stops with "mouse moved" if you move the mouse more than 10 px on either axis. Moving the mouse during the start timer does not stop it.
- Restore cursor after each click: move the cursor back to where it was before the move. Off by default.

The window keeps the main controls up front (button, click type, timing, and target) and tucks secondary settings (start timer, limits, hold time, jitter, cursor safety, and hotkeys) into a collapsible **More options** section with an inline summary. Cursor mode hides the point list and point options; Fixed point hides the per-point delay column; Fixed delay hides the Min/Max range and Random hides Delay; Glide time shows only with Glide movement. The click rate updates beside or under the delay. Hover over a field to see its limits. A field with a bad value turns red with a `!` badge (and auto-expands **More options** if hidden); hover over the field for the reason. The Start button is green when ready, muted grey when a value is bad, and red (Stop) during a run. In Fixed point and Sequence mode, the status bar shows the live cursor position while idle. Points must lie on the current desktop. All inputs are locked while a run is active. The status bar shows a coloured status indicator, state, click count, and elapsed time (plus "point N/M" in Sequence mode). After a run it shows "Stopped: reason". Valid edits are kept while any invalid field retains its last valid value when you save.

Defaults: left, single, fixed 100 ms, hold 0, start timer 3 s, no duration or click limit, Cursor mode.

## Profiles

- Settings are saved as named profiles in `%APPDATA%\MelAutoClicker\profiles.json`.
- Use the profile bar: pick a profile, click Save, or open the `…` menu for Save As, Rename, or Delete. The Default profile cannot be renamed or deleted. Delete asks for confirmation.
- Names are 1 to 40 characters and unique, ignoring case.
- The current profile is saved when you close the window or switch profiles.
- The **On top** button keeps the window above other windows. It is saved for all profiles.
- If the file is damaged, it is renamed to `profiles.json.bad`, defaults load, and a notice shows.

## Known limits

- Clicks and cursor moves do not reach windows running as administrator unless the script is also run elevated (Windows UIPI). An elevated target, the lock screen, or a UAC prompt stops the run with "error: SendInput was blocked or failed".
- A hotkey already registered by another app cannot be used; pick another.
- `SendInput` clicks carry the injected flag. Online games with anti-cheat (BattlEye, VAC, etc.) can see it. Do not use in those games. Glide and jitter do not hide this.
- Games that poll input state may miss 0 ms hold clicks; set hold to 10 to 30 ms for those.
- Games using raw input or a locked cursor may ignore `SetCursorPos`; Fixed point and Sequence are for desktop apps and windowed games.

## For developers

- `-SelfTest` runs the automated checks and prints `N passed, 0 failed`.
- `-DryRun` runs the engine once on fake input and prints the click count.
- `build.ps1` runs the self-test, then builds the Setup program and its `.sha256` file into `dist\`. It needs Inno Setup 6.
- Release: set the version in `installer\MelAutoClicker.iss` and in this README, then push a `vX.Y.Z` tag. GitHub Actions builds the Setup program and attaches it to the release.

## License

MIT. See [LICENSE](LICENSE).
