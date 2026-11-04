# MelAutoClicker design

Date: 2026-11-02 (rev 3.1: v2 features pulled into scope, review fixes applied, self-review fixes applied)

## Goal

A simple, fast, low-resource mouse auto clicker with a small GUI. One PowerShell script. Supports clicking at the cursor, at a fixed point, or along a sequence of points with movement patterns. Global hotkeys start and stop it from any app. Settings persist as named profiles. Closing the window leaves nothing running.

## Decisions (agreed with Mel)

- Single file `MelAutoClicker.ps1` plus two launchers: `MelAutoClicker.lnk` (main, no window on screen, absolute path) and a one-line `MelAutoClicker.cmd` (fallback that survives a folder move, with a brief window flash). Single process. Windows PowerShell 5.1 compatible (also runs on 7+).
- All embedded C# is limited to C# 5, because `Add-Type` on 5.1 uses the .NET Framework compiler. No `$"..."`, `?.`, `nameof`, or expression-bodied members.
- UI: WinForms, run on the main (STA) thread via `[System.Windows.Forms.Application]::Run($form)`. The console window is hidden at launch.
- Engine: a C# class `MelEngine` compiled with `Add-Type`, running the click loop on one dedicated background thread (`IsBackground = true`). The PowerShell side only builds the UI and passes settings to the engine. No runspaces, jobs, or helper processes.
- Hotkeys: global, via `RegisterHotKey` on the form's window handle (message-driven, zero CPU while idle, key is consumed and not passed to the foreground app). Defaults: F6 start/stop toggle, F7 record point. Both rebindable. `WM_HOTKEY` is received by a small C# `NativeWindow` subclass overriding `WndProc`. It references System.Windows.Forms, so on the GUI path it is compiled together with the core in one `Add-Type -ReferencedAssemblies System.Windows.Forms`; `-DryRun` and `-SelfTest` compile the core alone.
- Single instance: a named mutex is taken at launch. A second launch shows a one-line message and exits.
- Settings saved to disk as JSON named profiles.
- The script is DPI aware so coordinates are physical pixels on scaled and multi-monitor setups.
- v1 options: mouse button, click type, delay mode, hold time, position mode, movement pattern, jitter, start timer, duration, max clicks, stop on manual mouse move, restore cursor, hotkeys, profiles.

## Components

1. **Native shim** (`Add-Type`, class `MelNative`):
   - `Click(button, isDouble, holdMs)`: with hold 0, one atomic `SendInput` call (down+up, or down+up+down+up for double). With hold > 0, down, wait holdMs, up (repeated for double), with up sent in a `finally` so no button is ever left stuck.
   - `MoveTo(x, y)`: `SetCursorPos` in physical pixels.
   - `GetPos()`: `GetCursorPos`.
   - `Wait(ms)`: waits on a timer created with `CreateWaitableTimerEx` and `CREATE_WAITABLE_TIMER_HIGH_RESOLUTION` (Windows 10 1803+). If creation fails, fall back to `Thread.Sleep` with `timeBeginPeriod(1)` / `timeEndPeriod(1)`.
   - `RegisterHotKey` / `UnregisterHotKey` with `MOD_NOREPEAT`.
   - `SetProcessDpiAwarenessContext(PER_MONITOR_AWARE_V2)`, falling back to `SetProcessDPIAware`. Called before the main window or any coordinate call. The single-instance check runs before it, so the "already running" box is not DPI aware and may look slightly blurry above 100% scaling.
   - Compile guard: each path compiles only the types not already loaded in the process.
2. **Engine** (`MelEngine`, C#):
   - Owns the click thread, one `Stopwatch`, one `Random`, preallocated `INPUT[]` arrays.
   - Takes an immutable settings snapshot at start. Settings cannot change mid-run.
   - Exposes `Start(settings)`, `Stop()` (sets a volatile flag, returns immediately), `IsRunning`, `ClickCount`, `Elapsed`, `State` (Idle, Countdown, Running, Stopped-reason), read lock-free by the UI.
   - Input goes through an `IInput` interface (real = `MelNative`, fake = dry-run) so the engine is testable headless.
3. **Settings / profiles**:
   - In-memory object, defaults: button left, type single, delay fixed 100 ms, hold 0 ms, position Cursor, movement Jump, jitter 0 px, start timer 3 s, duration 0 (unlimited), max clicks 0 (unlimited), stop on manual move on, restore cursor off, hotkeys F6/F7.
   - Stored at `%APPDATA%\MelAutoClicker\profiles.json`: `{ "version": 1, "lastProfile": "Default", "profiles": { "Default": {...} } }`.
   - Load on launch. Missing file = defaults. Unreadable or invalid file = rename to `profiles.json.bad`, use defaults, show a one-line notice.
   - Every field validated on load with the same rules as the UI. Unknown fields ignored, missing fields defaulted.
   - Save is atomic: write `profiles.json.tmp`, then replace. Saved on Save button, profile switch, and window close. Fields that are invalid at save time keep their last valid value. A failed save shows a notice and never blocks closing.
   - Profile actions: select, Save, Save As, Rename, Delete (Default cannot be deleted).
4. **GUI** (single fixed-size form, no tabs needed):
   - Click: button (left, right, middle), type (single, double), hold ms.
   - Timing: delay mode (fixed, random), delay ms or min/max ms, start timer s, duration s, max clicks.
   - Position: mode (Cursor, Fixed point, Sequence), point list (X, Y, optional per-point delay override), Record (F7) / Remove / Clear / Up / Down buttons, movement (Jump, Glide) with glide ms, jitter px, stop on manual move, restore cursor.
   - Hotkeys: start/stop and record, each a key picker. On `RegisterHotKey` failure (key taken by another app), show the error inline and keep the previous binding.
   - Profile bar: dropdown plus Save, Save As, Rename, Delete.
   - Status bar: state, clicks, elapsed, current point index. Start/Stop button mirrors the hotkey.
   - All inputs disabled while running, except Stop.
   - Validation on every change with `TryParse`; invalid fields highlighted and Start disabled until fixed.
5. **Run loop** (engine thread): start-timer countdown, then clicks on the schedule. Stops on hotkey or Stop button, duration expiry, max clicks, or manual mouse move. Returns to Idle.

## Position modes and movement

- **Cursor**: click wherever the cursor is. The script never moves the mouse.
- **Fixed point**: one recorded point. Move to it, then click.
- **Sequence**: cycle through the recorded points in order, one click per point, looping. Max clicks and duration count across the whole sequence. Optional per-point delay overrides the global delay for the wait after that point.
- **Recording**: pressing the record hotkey (F7) adds the current cursor position to the list. Works from any app. In Fixed point mode it replaces the single point. Ignored during a countdown or run.
- **Jump**: `SetCursorPos` straight to the target, then click.
- **Glide**: move from the current position to the target in a straight line over glide ms, stepping about every 5 ms with eased (smoothstep) interpolation, then click. Glide ms must be less than the delay. Hotkey stop is checked every step.
- **Jitter**: each click target is offset by a uniform random amount within plus or minus N px on each axis (0 to 50). Applies to Fixed point and Sequence only.
- **Restore cursor**: after each click, move the cursor back to where it was before the move. Off by default.
- **Stop on manual move**: before each move, compare `GetCursorPos` with the position the engine last set. If it differs by more than 10 px, stop with reason "mouse moved". Applies to Fixed point and Sequence. Default on. With Restore cursor on, the restored position is the reference. The first reference is captured when the countdown ends, so moving the mouse during the countdown does not stop the run.
- Points outside the current virtual desktop (monitor unplugged) fail validation at Start with a clear message.

## Timing

- Schedule: `target += delay` after each click (absolute schedule, no drift accumulation). Delay is measured click start to click start; hold and glide time are included.
- Catch-up clamp: if now is more than one delay past target, set target = now. Never fire a burst of catch-up clicks.
- Fixed mode: constant N ms. Random mode: uniform between min and max, fresh draw per click, `System.Random`.
- Limits: delay 1 ms to 1 hour; random requires min <= max; hold 0 to 50 ms and less than the (min) delay; glide 0 to 2000 ms and less than the (min) delay minus hold. In Sequence mode, per-point delay overrides have the same 1 ms to 1 hour range and are included when checking the (min) delay.
- Start timer counts down per second in the status bar; the hotkey or Stop cancels it.
- Duration clock starts at the first click. No extra click after expiry.
- Max clicks: a double click counts as one. Stop right after click N.
- A start triggered by the hotkey ignores the hotkey's own key-up; the next press stops.

## Performance and resource rules

1. Idle: the UI thread blocks in the WinForms message loop; the engine thread does not exist when idle. Zero CPU while waiting.
2. The engine waits with `MelNative.Wait`, never a busy loop. No spin at any delay: the 2026-11-04 audit measured the old sub-20 ms spin at 7% of a core at 10 ms and 100% at 1 ms, against 0.06% to 0.6% without it, for only about 0.5 ms of p99 jitter. The absolute schedule keeps the mean interval exact.
3. Waits over 50 ms are chunked into 20 ms waits so stop and duration respond within about 20 ms on long waits, and within the wait itself (at most 50 ms) on shorter ones. Stop via hotkey sets the flag immediately.
4. High-resolution timer handle is created when a run starts and closed in `finally`. If the `timeBeginPeriod` fallback is used, it is active only during a run and released in `finally`.
5. The hot loop is pure C#. No PowerShell code runs per click. Preallocate and reuse objects; no per-click allocations.
6. Status bar refreshed by a WinForms `Timer` at 4 Hz, enabled only while a run is active, and only repaints changed text.
7. No jobs, runspaces, scheduled tasks, registry writes, or network. Only file I/O is the profiles file, outside runs. Normal process priority.
8. Add-Type compiles once at launch. On 5.1 this briefly spawns `csc.exe`, which exits on its own before the window appears.
9. `MelAutoClicker.cmd` runs `start "" powershell -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "%~dp0MelAutoClicker.ps1"`. `-STA` is explicit so WinForms works on both 5.1 and 7+. `MelAutoClicker.lnk` targets `%WINDIR%\System32\conhost.exe` with arguments `--headless powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File "<script path>"`, so no console window ever appears (confirmed on Mel's PC, where `-WindowStyle Hidden` and a minimized shortcut both still flashed). `--headless` is an undocumented flag; the `.cmd` remains the fallback. `conhost.exe` stays alive only as long as the script runs. A hidden `-CreateShortcut` switch rewrites the `.lnk` for the script's current folder, for use after a folder move.

## Known limits (documented, not bugs)

- Clicks and cursor moves do not reach windows running as administrator unless the script is also run elevated (Windows UIPI).
- A hotkey already registered by another app cannot be used; pick another.
- `SendInput` clicks carry the injected flag. Online games with anti-cheat (BattlEye, VAC, etc.) can see it. Do not use in those games. Glide and jitter do not hide this.
- Games that poll input state may miss 0 ms hold clicks; set hold to 10 to 30 ms for those.
- Games using raw input or a locked cursor may ignore `SetCursorPos`; Fixed point and Sequence are for desktop apps and windowed games.

## Cleanup

- Startup: the whole script is wrapped in `try/catch`. Any error before or during `Application.Run` (compile failure, exception) shows a `MessageBox` and exits with code 1. The script never prompts. A hidden process must never be left running with no window to close.
- Engine thread: `try/finally` releases the timer handle or timer resolution and sends button-up if a hold was in progress.
- Form `FormClosing`: stop the engine and wait up to 200 ms for the thread, unregister hotkeys, save the current profile.
- Closing the window ends the process. The engine thread is a background thread, so it can never keep the process alive. A crash or kill also frees everything via the OS.
- Unhandled exceptions on the engine thread are caught, stop the run, and show in the status bar; they never take down the process silently.

## Testing

- Hidden `-DryRun` switch: real engine and scheduler with `IInput` faked: click counter, recorded moves, scriptable cursor position (for manual-move tests), scriptable stop. `Wait` uses `Thread.Sleep`. No user32, winmm, or WinForms calls.
- Hidden `-SelfTest` switch: runs the automated checks headless and exits with code 0 or 1. Loads no WinForms, user32, or winmm. Must pass under both `powershell.exe` 5.1 (the real launch path, which also proves the C# 5 limit) and `pwsh` 7 on Windows. Linux is not verified.
- Automated checks: fixed delay mean within tolerance; no cumulative drift over 1000 clicks; catch-up clamp after an injected stall; random delays within min/max; all validation limits; duration stop; max-click stop; start-timer cancel; stop flag response under 50 ms (the fake `Wait` uses plain `Thread.Sleep`, which is coarse on Windows); Sequence order and looping; per-point delay override; jitter within bounds; glide ends exactly on target; manual-move stop; restore cursor; profile load/save round-trip; corrupt profile file falls back to defaults and is renamed; unknown and missing JSON fields; no leftover thread after stop; CPU time during a 100 ms-delay run stays near idle.
- Not covered by automation: WinForms UI, real `SendInput`, `RegisterHotKey`, DPI behaviour. Verified manually.
- Manual with Mel (Windows 11): launch via `.lnk` (no window on screen, checked early); `-CreateShortcut` rewrites a working `.lnk`; a second launch exits with its message; each position mode with real clicks; record points with F7 from another app; F6 start and stop from another app and confirm F6 does not reach that app; 1 ms and 10 ms delay with the window covered; hold time in a game that polls input; glide and jitter look right; moving the mouse stops a Fixed point run; profiles survive a restart; 125% / 150% display scaling and a second monitor; window close leaves nothing running in Task Manager.

## Installers (added 2026-11-04, Mel's decision: both)

- **Script installer** (`install.ps1`, `uninstall.ps1` in the repo). Per-user, no admin. Installs to `%LOCALAPPDATA%\Programs\MelAutoClicker` (overridable with `-InstallDir`), creates a Start Menu shortcut (optional desktop shortcut with `-Desktop`), using the same `conhost.exe --headless` target as `MelAutoClicker.lnk`. Run from a clone, it copies local files; run as a one-liner from GitHub, it downloads the files from the repo's `main` branch. Refuses to run while the app is running (mutex `Local\MelAutoClicker`). Uninstall removes the shortcuts and install folder, and asks before deleting `%APPDATA%\MelAutoClicker` profiles. No registry writes.
- **Setup `.exe`** built with Inno Setup 6 from `installer\MelAutoClicker.iss`. Per-user (`PrivilegesRequired=lowest`), same install folder and shortcut target, optional desktop icon, an entry in Windows Installed apps, and an uninstall prompt about profiles. Built to `dist\` (not committed) and attached to a GitHub Release. Unsigned, so SmartScreen warns on download.

## Out of scope

Recording and replaying full mouse paths or keyboard input, image or pixel detection, per-window targeting (`PostMessage` to background windows), scheduling runs at clock times, tray icon, code signing.
