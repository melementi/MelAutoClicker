# MelAutoClicker Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Build a low-resource WinForms auto clicker in one PowerShell script, with a C# click engine, global hotkeys, position modes, and JSON profiles.

**Architecture:** `MelAutoClicker.ps1` embeds C# compiled by `Add-Type`. A headless core (settings, engine, fake input, native input) is compiled first; a WinForms-only hotkey class is compiled separately, GUI mode only. The click loop runs on one background thread; PowerShell only builds the UI and handles profiles.

**Tech Stack:** Windows PowerShell 5.1 (also pwsh 7+), C# 5 via `Add-Type`, WinForms, Win32 (`SendInput`, `SetCursorPos`, `RegisterHotKey`, high-resolution waitable timers).

**Spec:** `docs/superpowers/specs/2026-11-02-melautoclicker-design.md` (rev 3.1). Read it first. Executors need both documents.

## Global Constraints

- Files shipped: `MelAutoClicker.ps1`, `MelAutoClicker.lnk` (main launcher), one-line `MelAutoClicker.cmd` (fallback), plus `README.md`. Self-tests live inside the `.ps1`.
- All embedded C# is C# 5: no `$"..."`, `?.`, `nameof`, expression-bodied members, or getter-only or initialized auto-properties. Write `{ get; private set; }` or an explicit getter body.
- No jobs, runspaces, scheduled tasks, registry writes, network, or helper processes. No PowerShell runs on the engine thread.
- Hot loop: no per-click allocations, no busy loop except a final spin of at most 1 ms when the delay is under 20 ms.
- `-SelfTest` must print `N passed, 0 failed` and exit 0 under both shells. It loads no WinForms, user32, or winmm.
- Commits: the folder is not a git repo and Mel commits only on explicit request. No task commits unless Mel asks.

**Test command (run both after every task):**

```bash
powershell -NoProfile -ExecutionPolicy Bypass -File MelAutoClicker.ps1 -SelfTest
```

```bash
pwsh -NoProfile -ExecutionPolicy Bypass -File MelAutoClicker.ps1 -SelfTest
```

**Decisions this plan adds where the spec is silent:**

- Start timer range 0 to 3600 s. Duration range 0 to 86400 s. Max clicks range 0 to 2147483647.
- Hotkey choices are plain F1 to F24 without modifiers, excluding F12 (reserved for debuggers by `RegisterHotKey`). The two hotkeys must differ.
- Fixed point and Sequence share one point list. Fixed uses the first point and ignores per-point delays. F7 in Fixed mode replaces only the first point and keeps the rest, so switching modes never loses a recorded sequence. In the JSON and UI, per-point delay 0 or empty means no override.
- "Differs by more than 10 px" means more than 10 px on either axis.
- `-DryRun` runs the engine once on the fake input (real time, default settings, start timer 0, duration 2 s), prints `clicks=N reason=duration`, and exits.
- The Default profile cannot be renamed, the same as it cannot be deleted. Profile names are trimmed, 1 to 40 characters, unique ignoring case.
- A `version` other than 1 is treated as an invalid profiles file.
- Spec deviation: `NowMs()` is on `IInput` instead of a `Stopwatch` owned by the engine, so schedule tests run on a virtual clock. `MelNative` owns the real `Stopwatch`.
- Spec deviation: `RegisterHotKey` imports sit in `MelHotkeyWindow`, not `MelNative`. `Add-Type` assemblies are in memory and have no `Location` to reference from a second `Add-Type`.

## Review Focus

1. Record a sequence, switch to Fixed point, press F7: only the first point changes and the sequence survives. Test in Task 6.
2. Jitter on a point near the screen edge: the OS clamps the cursor, so the reference must be the position read back, or the run stops with a false "mouse moved". Test in Task 5.
3. Stop during a glide with Restore cursor on: no click, and the cursor returns to where the glide began. Test in Task 5.
4. Delay much longer than duration (1 hour delay, 1 s duration): the run ends at 1 s, not after the delay. Test in Task 2.
5. Hand-edited or odd profile data: a one-point list surviving a 5.1 JSON round-trip, a zero-point list, and a wrong-typed field that is defaulted without rejecting the file. Test in Task 7.

---

### Task 1: Skeleton, launcher, test harness, settings and validation

**Files:**
- Create: `MelAutoClicker.ps1`, `MelAutoClicker.cmd`

**Interfaces:**
- Produces: `param([switch]$DryRun, [switch]$SelfTest)`; `$script:MelCoreSource` (C# here-string that later tasks extend); harness `Test 'name' { ... }`, `Assert-True $cond 'message'`.
- Produces in C#:

```csharp
public sealed class MelPoint { public int X; public int Y; public int DelayMs; }
public sealed class MelSettings {
  public int Button;            // 0 left, 1 right, 2 middle
  public bool IsDouble;
  public int HoldMs;
  public bool RandomDelay;
  public int DelayMs, MinDelayMs, MaxDelayMs;
  public int StartTimerSec, DurationSec, MaxClicks;
  public int PositionMode;      // 0 Cursor, 1 Fixed, 2 Sequence
  public MelPoint[] Points;
  public int Movement;          // 0 Jump, 1 Glide
  public int GlideMs, JitterPx;
  public bool StopOnManualMove, RestoreCursor;
  public int StartStopKey, RecordKey;   // virtual-key codes
  public MelSettings();                 // spec defaults; Random min/max default 50/150, glide default 0
  public MelSettings Clone();           // deep copy, including Points
  public string[] Validate();           // "Field: message", empty when valid
  public string[] ValidateForStart(int vx, int vy, int vw, int vh); // Validate + points rules
}
```

- [ ] **Step 1: Write the script skeleton with the startup guard and harness**

Order in the file: `param`, `$ErrorActionPreference = 'Stop'`, source here-strings, functions, then the main `try/catch`. Main compiles core with the guard `if (-not ('MelSettings' -as [type])) { Add-Type -TypeDefinition $script:MelCoreSource }`, then dispatches on `-SelfTest`, `-DryRun`, or GUI. In the `catch`: headless modes write the error and `exit 1`; GUI mode loads WinForms, shows a `MessageBox` with the error, and `exit 1`. The script never prompts. GUI mode is a stub that shows a `MessageBox` until Task 4.

`Test` catches exceptions and counts them as failures. The summary line is `N passed, M failed`, exit code 0 or 1.

- [ ] **Step 2: Create `MelAutoClicker.cmd`** with exactly:

```bat
@start "" powershell -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "%~dp0MelAutoClicker.ps1"
```

Then have Mel double-click it. Expected: only the stub message box appears, with no console window left or flashing. This is the go/no-go for hidden launch, so settle it before any GUI work. A console left by the script's own PowerShell is fixed with `GetConsoleWindow` + `ShowWindow(h, 0)` at the start of GUI mode. A window from `cmd.exe` itself cannot be hidden from inside the script, so the fix is a different launcher, such as a `.lnk` set to run minimized. If that is needed, tell Mel, because it changes the spec's launcher.

- [ ] **Step 3: Write the failing tests** with a helper `New-Valid` returning `New-Object MelSettings`:

```powershell
Test 'defaults match spec' {
  $s = New-Object MelSettings
  Assert-True ($s.Button -eq 0 -and -not $s.IsDouble -and $s.DelayMs -eq 100 -and $s.HoldMs -eq 0) 'click'
  Assert-True ($s.PositionMode -eq 0 -and $s.Movement -eq 0 -and $s.JitterPx -eq 0) 'position'
  Assert-True ($s.StartTimerSec -eq 3 -and $s.DurationSec -eq 0 -and $s.MaxClicks -eq 0) 'timers'
  Assert-True ($s.StopOnManualMove -and -not $s.RestoreCursor) 'flags'
  Assert-True ($s.StartStopKey -eq 0x75 -and $s.RecordKey -eq 0x76 -and $s.Points.Length -eq 0) 'keys, points'
  Assert-True ($s.Validate().Length -eq 0) 'defaults valid'
}
Test 'validation limits' {
  # Each row: field, bad value. Each must yield an error naming that field.
  $bad = @(@('DelayMs',0),@('DelayMs',3600001),@('HoldMs',-1),@('HoldMs',51),@('JitterPx',51),
           @('JitterPx',-1),@('StartTimerSec',3601),@('DurationSec',86401),@('MaxClicks',-1),
           @('Button',3),@('PositionMode',3),@('Movement',2),@('StartStopKey',0x7B),@('RecordKey',0x41))
  foreach ($b in $bad) { $s = New-Valid; $s.($b[0]) = $b[1]
    Assert-True (($s.Validate() -join ';') -match $b[0]) "$($b[0])=$($b[1])" }
}
Test 'cross-field rules' {
  $s = New-Valid; $s.DelayMs = 5; $s.HoldMs = 5;  Assert-True ($s.Validate().Length -gt 0) 'hold < delay'
  $s = New-Valid; $s.RandomDelay = $true; $s.MinDelayMs = 20; $s.MaxDelayMs = 10
  Assert-True (($s.Validate() -join ';') -match 'MinDelayMs') 'min <= max'
  $s = New-Valid; $s.RandomDelay = $true; $s.MinDelayMs = 10; $s.MaxDelayMs = 900; $s.HoldMs = 10
  Assert-True ($s.Validate().Length -gt 0) 'hold < min delay in random mode'
  $s = New-Valid; $s.PositionMode = 1; $s.Movement = 1; $s.DelayMs = 100; $s.HoldMs = 10; $s.GlideMs = 90
  Assert-True (($s.Validate() -join ';') -match 'GlideMs') 'glide < delay - hold'
  $s = New-Valid; $s.PositionMode = 1; $s.Movement = 1; $s.GlideMs = 2001; $s.DelayMs = 5000
  Assert-True ($s.Validate().Length -gt 0) 'glide max 2000'
  $s = New-Valid; $s.PositionMode = 0; $s.Movement = 1; $s.GlideMs = 500; $s.DelayMs = 100
  Assert-True ($s.Validate().Length -eq 0) 'glide ignored in Cursor mode'
  $s = New-Valid; $s.RecordKey = $s.StartStopKey; Assert-True ($s.Validate().Length -gt 0) 'keys differ'
}
Test 'per-point delay rules' {
  $p = New-Object MelPoint; $p.DelayMs = 5
  $s = New-Valid; $s.PositionMode = 2; $s.Points = @($p); $s.HoldMs = 5
  Assert-True ($s.Validate().Length -gt 0) 'override counts as min delay'
  $s.PositionMode = 1; Assert-True ($s.Validate().Length -eq 0) 'Fixed ignores override'
  $p.DelayMs = 3600001; $s.HoldMs = 0; $s.PositionMode = 2
  Assert-True ($s.Validate().Length -gt 0) 'override range'
}
Test 'ValidateForStart point rules' {
  $s = New-Valid; $s.PositionMode = 1
  Assert-True ($s.Validate().Length -eq 0) 'empty list is not a save error'
  Assert-True ($s.ValidateForStart(0,0,1920,1080).Length -gt 0) 'empty list blocks Start'
  $p = New-Object MelPoint; $p.X = 1920; $p.Y = 5; $s.Points = @($p)
  Assert-True (($s.ValidateForStart(0,0,1920,1080) -join ';') -match 'Points') 'off desktop'
  Assert-True ($s.ValidateForStart(0,0,3840,1080).Length -eq 0) 'on desktop'
  $s = New-Valid; Assert-True ($s.ValidateForStart(0,0,1,1).Length -eq 0) 'Cursor needs no points'
}
Test 'Clone is deep' {
  $s = New-Valid; $p = New-Object MelPoint; $p.X = 1; $s.Points = @($p)
  $c = $s.Clone(); $p.X = 2; Assert-True ($c.Points[0].X -eq 1) 'point copied'
}
Test 'self-test loads no WinForms' {
  $n = [AppDomain]::CurrentDomain.GetAssemblies() | ForEach-Object { $_.GetName().Name }
  Assert-True ($n -notcontains 'System.Windows.Forms') 'not loaded'
}
```

- [ ] **Step 4: Run both test commands.** Expected: FAIL, with `MelSettings` not found.
- [ ] **Step 5: Implement `MelPoint` and `MelSettings`** in `$script:MelCoreSource`, with defaults and limits from the spec and the Decisions list. Glide rules apply only when `Movement == 1` and `PositionMode != 0`. The min delay is `RandomDelay ? MinDelayMs : DelayMs`, lowered by any non-zero `Points[i].DelayMs` in Sequence mode.
- [ ] **Step 6: Run both test commands.** Expected: `N passed, 0 failed` on 5.1 and 7.

---

### Task 2: Engine scheduler in Cursor mode, fake input, `-DryRun`

**Files:**
- Modify: `MelAutoClicker.ps1`

**Interfaces:**
- Consumes: `MelSettings`, `MelPoint`.
- Produces:

```csharp
public interface IInput {
  void BeginRun(); void EndRun();
  double NowMs();
  void Wait(double ms);
  void Click(int button, bool isDouble, int holdMs);
  void MoveTo(int x, int y);
  void GetPos(out int x, out int y);
}
public enum MelState { Idle, Countdown, Running }
public sealed class MelEngine {
  public MelEngine(IInput input);
  public void Start(MelSettings s);  // clones s; InvalidOperationException if running
  public void Stop();                // sets volatile flag, returns immediately
  public bool Join(int timeoutMs);   // true if no thread is alive afterwards
  // Read-only properties with explicit getters over volatile fields (C# 5).
  public bool IsRunning { get { ... } }
  public bool ThreadAlive { get { ... } }
  public long ClickCount { get { ... } }    // Interlocked or Volatile read
  public long ElapsedMs { get { ... } }     // since first click
  public MelState State { get { ... } }
  public string StopReason { get { ... } }  // "", "stopped", "duration", "max clicks", "mouse moved", "error: <msg>"
  public int CountdownRemainingSec { get { ... } }
  public int CurrentPointIndex { get { ... } }
}
public sealed class MelFakeInput : IInput {
  public MelFakeInput(bool virtualTime);  // virtual: Wait adds ms, NowMs adds 0.01 per call. Real: Thread.Sleep + Stopwatch
  public double ClickCostMs; public int StallAfterClick; public double StallMs; public int ThrowAtClick;
  public int CursorX, CursorY;
  public int BeginCount, EndCount;
  public List<double> ClickTimes; public List<bool> ClickDouble; public List<int> ClickButton;
  public List<int> ClickX, ClickY;           // cursor position at each click
  public List<int> MoveX, MoveY;             // every MoveTo, in order
  public int HoldSeen;                       // last holdMs received
}
```

The thread is created with `IsBackground = true` in `Start` and does not exist while idle. `Click` advances the virtual clock by `holdMs + ClickCostMs`.

- [ ] **Step 1: Write the failing tests.** The helper `Invoke-FakeRun($settings, $fake)` starts a `MelEngine`, calls `Join(60000)`, and returns the engine. `New-Fast` returns settings with `StartTimerSec = 0`.

```powershell
Test 'max clicks stops right after click N, no trailing wait' {
  $s = New-Fast; $s.DelayMs = 1000; $s.MaxClicks = 5; $f = New-Object MelFakeInput $true
  $e = Invoke-FakeRun $s $f
  Assert-True ($e.ClickCount -eq 5 -and $e.StopReason -eq 'max clicks') 'count, reason'
  Assert-True (($f.NowMs() - $f.ClickTimes[4]) -lt 5) 'no wait after last click'
}
Test 'no drift over 1000 clicks' {
  $s = New-Fast; $s.DelayMs = 10; $s.MaxClicks = 1000; $f = New-Object MelFakeInput $true; $f.ClickCostMs = 1
  [void](Invoke-FakeRun $s $f)
  Assert-True ([Math]::Abs($f.ClickTimes[999] - $f.ClickTimes[0] - 9990) -lt 2) 'absolute schedule'
}
Test 'delay includes hold time' {
  $s = New-Fast; $s.DelayMs = 20; $s.HoldMs = 5; $s.MaxClicks = 3; $f = New-Object MelFakeInput $true
  [void](Invoke-FakeRun $s $f)
  Assert-True ([Math]::Abs($f.ClickTimes[2] - $f.ClickTimes[0] - 40) -lt 1 -and $f.HoldSeen -eq 5) 'click start to click start'
}
Test 'catch-up clamp after a stall' {
  $s = New-Fast; $s.DelayMs = 10; $s.MaxClicks = 8; $f = New-Object MelFakeInput $true
  $f.StallAfterClick = 5; $f.StallMs = 100
  [void](Invoke-FakeRun $s $f)
  Assert-True (($f.ClickTimes[5] - $f.ClickTimes[4]) -ge 100) 'stall seen'
  Assert-True (($f.ClickTimes[6] - $f.ClickTimes[5]) -ge 9.5) 'no burst'
}
Test 'random delays within min and max' {
  $s = New-Fast; $s.RandomDelay = $true; $s.MinDelayMs = 5; $s.MaxDelayMs = 15; $s.MaxClicks = 2000
  $f = New-Object MelFakeInput $true; [void](Invoke-FakeRun $s $f)
  $g = 1..1999 | ForEach-Object { $f.ClickTimes[$_] - $f.ClickTimes[$_ - 1] }
  $m = $g | Measure-Object -Minimum -Maximum
  Assert-True ($m.Minimum -ge 4.9 -and $m.Maximum -le 15.5) 'bounds'
  Assert-True ($m.Minimum -lt 6 -and $m.Maximum -gt 14) 'range used'
}
Test 'duration stop, no extra click' {
  $s = New-Fast; $s.DelayMs = 100; $s.DurationSec = 1; $f = New-Object MelFakeInput $true
  $e = Invoke-FakeRun $s $f
  Assert-True ($e.ClickCount -eq 10 -and $e.StopReason -eq 'duration') 'count, reason'
}
Test 'long delay does not outlive duration' {
  $s = New-Fast; $s.DelayMs = 3600000; $s.DurationSec = 1; $f = New-Object MelFakeInput $true
  $e = Invoke-FakeRun $s $f
  Assert-True ($e.ClickCount -eq 1 -and $f.NowMs() -lt 1100) 'ends near 1 s'
}
Test 'duration clock starts at first click' {
  $s = New-Fast; $s.StartTimerSec = 2; $s.DelayMs = 100; $s.DurationSec = 1; $f = New-Object MelFakeInput $true
  [void](Invoke-FakeRun $s $f)
  Assert-True ($f.ClickTimes[0] -ge 2000 -and $f.NowMs() -ge 2990 -and $f.NowMs() -lt 3100) 'countdown excluded'
}
Test 'double click counts as one, button passed through' {
  $s = New-Fast; $s.IsDouble = $true; $s.Button = 2; $s.MaxClicks = 3; $f = New-Object MelFakeInput $true
  $e = Invoke-FakeRun $s $f
  Assert-True ($e.ClickCount -eq 3 -and $f.ClickDouble[0] -and $f.ClickButton[0] -eq 2) 'recorded'
}
Test 'engine exception stops the run and is reported' {
  $s = New-Fast; $s.MaxClicks = 5; $f = New-Object MelFakeInput $true; $f.ThrowAtClick = 2
  $e = Invoke-FakeRun $s $f
  Assert-True ($e.StopReason -like 'error:*' -and -not $e.IsRunning) 'reason'
  Assert-True ($f.BeginCount -eq 1 -and $f.EndCount -eq 1) 'EndRun in finally'
}
Test 'real time: fixed delay mean within tolerance' {
  $s = New-Fast; $s.DelayMs = 50; $s.MaxClicks = 41; $f = New-Object MelFakeInput $false
  [void](Invoke-FakeRun $s $f)
  $mean = ($f.ClickTimes[40] - $f.ClickTimes[0]) / 40
  Assert-True ([Math]::Abs($mean - 50) -lt 5) "mean $mean"
}
Test 'real time: start-timer cancel' {
  $s = New-Fast; $s.StartTimerSec = 30; $f = New-Object MelFakeInput $false
  $e = New-Object MelEngine $f; $e.Start($s); Start-Sleep -Milliseconds 100
  Assert-True ($e.State -eq 'Countdown' -and $e.CountdownRemainingSec -ge 29) 'counting down'
  $e.Stop(); Assert-True ($e.Join(200) -and $e.ClickCount -eq 0 -and $e.StopReason -eq 'stopped') 'cancelled'
}
Test 'real time: stop response under 50 ms, no leftover thread' {
  $s = New-Fast; $s.DelayMs = 3600000; $f = New-Object MelFakeInput $false
  $e = New-Object MelEngine $f; $e.Start($s); Start-Sleep -Milliseconds 200
  $w = [Diagnostics.Stopwatch]::StartNew(); $e.Stop(); [void]$e.Join(1000); $w.Stop()
  Assert-True ($w.ElapsedMilliseconds -lt 50) "took $($w.ElapsedMilliseconds) ms"
  Assert-True (-not $e.ThreadAlive -and $e.State -eq 'Idle') 'thread gone'
}
Test 'real time: CPU near idle at 100 ms delay' {
  $s = New-Fast; $s.DelayMs = 100; $s.DurationSec = 3; $f = New-Object MelFakeInput $false
  $p = [Diagnostics.Process]::GetCurrentProcess(); $before = $p.TotalProcessorTime
  $e = New-Object MelEngine $f; $e.Start($s); [void]$e.Join(5000); $p.Refresh()
  $used = ($p.TotalProcessorTime - $before).TotalMilliseconds
  Assert-True ($used -lt 300) "$used ms CPU in 3 s"
}
```

- [ ] **Step 2: Run both test commands.** Expected: the new tests FAIL with type-not-found errors.
- [ ] **Step 3: Implement `IInput`, `MelFakeInput`, `MelEngine`.** Use this schedule. Task 5 fills in `Prepare` and the move step.

```text
try: BeginRun
  countdown: for N = StartTimerSec..1, set remaining, WaitUntil(now + 1000) or exit "stopped"
  State = Running; target = now + lead (lead = glide time, 0 here)
  loop:
    delay for this click = override, or random draw, or fixed
    WaitUntil(target - lead), which returns false on stop or duration expiry
    move step (Task 5)
    click; on the first click, duration origin = that click's target (not now),
      so a click scheduled exactly at expiry does not fire
    count; if MaxClicks reached, exit "max clicks"
    target += delay; if now - target > delay, target = now
catch: StopReason = "error: " + message
finally: EndRun; State = Idle; IsRunning = false
```

`WaitUntil(t)`: loop until now >= t, checking the stop flag and the duration end. Remaining over 50 ms waits 20 ms; otherwise wait the remaining time. When the delay is under 20 ms, wait only `remaining - 1` and spin on `NowMs` for the last 1 ms. An unset or empty `StopReason` at exit is `"stopped"` when the stop flag is set.

- [ ] **Step 4: Add `-DryRun`** per the Decisions list.
- [ ] **Step 5: Run both test commands.** Expected: `N passed, 0 failed`. Then `-DryRun` prints `clicks=20 reason=duration` (default 100 ms delay, plus or minus 1 click).

---

### Task 3: Real input (`MelNative`)

**Files:**
- Modify: `MelAutoClicker.ps1`

**Interfaces:**
- Consumes: `IInput`.
- Produces: `public sealed class MelNative : IInput`, with `public static int InputSize { get { return Marshal.SizeOf(typeof(INPUT)); } }` and `public static void SetDpiAware()`.

- [ ] **Step 1: Write the failing test**

```powershell
Test 'INPUT struct size matches the platform' {
  $want = if ([IntPtr]::Size -eq 8) { 40 } else { 28 }
  Assert-True ([MelNative]::InputSize -eq $want) "got $([MelNative]::InputSize)"
}
```

- [ ] **Step 2: Run both test commands.** Expected: this test FAILS.
- [ ] **Step 3: Implement `MelNative`** in the core source. `InputSize` calls only `Marshal.SizeOf`, so no native call runs under `-SelfTest`. Update the compile guard to test `MelNative`.
  - `Click`: preallocated `INPUT[2]`, `INPUT[4]`, and `INPUT[1]` arrays. Flags: left 0x0002/0x0004, right 0x0008/0x0010, middle 0x0020/0x0040. Hold 0 is one `SendInput` call. Hold > 0 is down, `Wait(holdMs)`, up in `finally`, repeated for double.
  - `BeginRun`: `CreateWaitableTimerExW(IntPtr.Zero, null, 0x2, 0x1F0003)`. On a null handle, set the fallback flag and call `timeBeginPeriod(1)`. `EndRun`: `CloseHandle`, or `timeEndPeriod(1)`.
  - `Wait(ms)`: `SetWaitableTimer` with a negative due time in 100 ns units, then `WaitForSingleObject`. Fallback: `Thread.Sleep`.
  - `NowMs`: one `Stopwatch`. `MoveTo`: `SetCursorPos`. `GetPos`: `GetCursorPos`.
  - `SetDpiAware`: `SetProcessDpiAwarenessContext((IntPtr)(-4))`, falling back to `SetProcessDPIAware` on failure or `EntryPointNotFoundException`.
- [ ] **Step 4: Run both test commands.** Expected: `N passed, 0 failed`.

---

### Task 4: GUI for Cursor mode, hotkeys, single instance (first usable build)

**Files:**
- Modify: `MelAutoClicker.ps1`

**Interfaces:**
- Consumes: `MelEngine`, `MelNative`, `MelSettings`.
- Produces: `$script:MelUiSource`, compiled in GUI mode only with `Add-Type -TypeDefinition $script:MelUiSource -ReferencedAssemblies System.Windows.Forms`:

```csharp
public sealed class MelHotkeyWindow : NativeWindow {
  public const int StartStopId = 1, RecordId = 2;
  public event Action<int> Pressed;      // raised on the UI thread on WM_HOTKEY (0x0312)
  public MelHotkeyWindow(IntPtr handle); // AssignHandle
  public bool Bind(int id, int vk);      // MOD_NOREPEAT 0x4000; on failure re-registers the old key, returns false
  public void ReleaseAll();              // UnregisterHotKey for both, ReleaseHandle
}
```

- Produces in PowerShell: `New-MelForm`, `Read-FormSettings` (returns `MelSettings`, or highlights bad fields), `Write-FormSettings($s)`, `Update-Validation`, `Update-Status`, `Toggle-Run`. Later tasks extend these. `$script:Current` holds the last settings that passed `Validate()`.

- [ ] **Step 0: Add the hidden `-CreateShortcut` switch.** It writes `MelAutoClicker.lnk` next to the script via the `WScript.Shell` COM object: target `%WINDIR%\System32\conhost.exe`, arguments `--headless powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File "<script path>"`, `WorkingDirectory` the script folder, `WindowStyle = 7`. It prints the path and exits 0. Test by running it and reading the `.lnk` back through COM; do not launch the shortcut.

- [ ] **Step 1: Build GUI mode.** Startup order: `[MelNative]::SetDpiAware()` first, then the named mutex `Local\MelAutoClicker` (keep the reference; on an existing instance show `MelAutoClicker is already running.` and exit 0), then WinForms and `MelUiSource`, then `Application.Run`. Skip the mutex under `-SelfTest` and `-DryRun`.

Form: `FormBorderStyle = FixedSingle`, `MaximizeBox = $false`, `AutoScaleMode = Dpi`. Controls: the Click and Timing groups from the spec, status bar, Start/Stop button. Register F6 only, on the form's `Shown` event.

Behaviour:
- Every field change runs `Update-Validation`: bad fields turn red, Start disables, and `$script:Current` updates only when valid.
- `Toggle-Run`: if `IsRunning`, call `Stop()`. Otherwise run `ValidateForStart` against `SystemInformation.VirtualScreen`. On errors, show the first one in the status bar and stay idle. If clean, disable inputs, enable the 4 Hz timer, and call `Start($script:Current)`.
- The timer repaints changed status text only. When the engine reaches `Idle`, it re-enables inputs, shows `StopReason`, and disables itself.
- `FormClosing`: `Stop()`, `Join(200)`, `ReleaseAll()`.
- [ ] **Step 2: Run both test commands.** Expected: `N passed, 0 failed` (GUI code must not load under `-SelfTest`).
- [ ] **Step 3: Manual check of the launcher, with Mel.** Double-click the launcher settled in Task 1. Expected: the form appears with no console window.
- [ ] **Step 4: Manual check of the failure paths.** Temporarily insert `throw 'x'` before `Application.Run`, launch via `.cmd`. Expected: a message box shows `x`; after dismissing it, no `powershell.exe` from this script remains in Task Manager. Remove the line. Launch twice. Expected: the second launch shows the message and exits.
- [ ] **Step 5: Manual check of real clicks, with Mel.** Open Notepad. Set delay 100 ms, start timer 3 s. Press F6 with Notepad focused and the cursor over its text area. Expected: countdown, clicks, F6 stops, no F6 reaches Notepad, status shows reason and count. Then run Start and close the form. Expected: no process left in Task Manager.
- [ ] **Step 6: Manual smoke test on pwsh 7:** `pwsh -NoProfile -STA -File MelAutoClicker.ps1`. If `Add-Type` of `MelUiSource` fails on missing references, add them for 7+ only.

---

### Task 5: Position modes in the engine

**Files:**
- Modify: `MelAutoClicker.ps1`

**Interfaces:**
- Consumes: `MelEngine`, `MelFakeInput`.
- Produces: adds to `MelFakeInput`: `public int ManualMoveAtClick, ManualMoveToX, ManualMoveToY; public int ManualMoveAtWait; public int StopEngineAtMove; public MelEngine Engine; public bool ClampEnabled; public int ClampMinX, ClampMinY;`

- [ ] **Step 1: Write the failing tests.** The helper `New-Pts @(@(x,y,delay), ...)` returns a `MelPoint[]`.

```powershell
Test 'Cursor mode never moves and ignores manual moves' {
  $s = New-Fast; $s.MaxClicks = 5; $s.JitterPx = 20; $f = New-Object MelFakeInput $true
  $f.ManualMoveAtClick = 2; $f.ManualMoveToX = 500; $f.ManualMoveToY = 500
  $e = Invoke-FakeRun $s $f
  Assert-True ($f.MoveX.Count -eq 0 -and $e.StopReason -eq 'max clicks') 'no moves'
}
Test 'Fixed point clicks at the point, ignoring per-point delay' {
  $s = New-Fast; $s.PositionMode = 1; $s.Points = New-Pts @(,@(100,200,30)); $s.DelayMs = 10; $s.MaxClicks = 3
  $f = New-Object MelFakeInput $true; [void](Invoke-FakeRun $s $f)
  Assert-True ($f.ClickX[2] -eq 100 -and $f.ClickY[2] -eq 200) 'position'
  Assert-True ([Math]::Abs($f.ClickTimes[1] - $f.ClickTimes[0] - 10) -lt 1) 'global delay'
}
Test 'Sequence order, looping, shared max clicks' {
  $s = New-Fast; $s.PositionMode = 2; $s.Points = New-Pts @(@(1,1,0),@(2,2,0),@(3,3,0)); $s.MaxClicks = 7
  $f = New-Object MelFakeInput $true; [void](Invoke-FakeRun $s $f)
  Assert-True (($f.ClickX -join ',') -eq '1,2,3,1,2,3,1') 'order'
}
Test 'per-point delay overrides the wait after that point' {
  $s = New-Fast; $s.PositionMode = 2; $s.Points = New-Pts @(@(1,1,0),@(2,2,30)); $s.DelayMs = 10; $s.MaxClicks = 3
  $f = New-Object MelFakeInput $true; [void](Invoke-FakeRun $s $f)
  Assert-True ([Math]::Abs($f.ClickTimes[1] - $f.ClickTimes[0] - 10) -lt 1) 'global'
  Assert-True ([Math]::Abs($f.ClickTimes[2] - $f.ClickTimes[1] - 30) -lt 1) 'override'
}
Test 'jitter stays within bounds and uses the range' {
  $s = New-Fast; $s.PositionMode = 1; $s.Points = New-Pts @(,@(500,500,0)); $s.JitterPx = 5; $s.MaxClicks = 1000
  $f = New-Object MelFakeInput $true; [void](Invoke-FakeRun $s $f)
  $m = $f.ClickX | Measure-Object -Minimum -Maximum
  Assert-True ($m.Minimum -eq 495 -and $m.Maximum -eq 505) 'x'
}
Test 'glide ends exactly on target, in steps, on schedule' {
  $s = New-Fast; $s.PositionMode = 1; $s.Points = New-Pts @(,@(300,400,0)); $s.Movement = 1; $s.GlideMs = 50
  $s.DelayMs = 100; $s.MaxClicks = 2; $f = New-Object MelFakeInput $true; $f.CursorX = 0; $f.CursorY = 0
  [void](Invoke-FakeRun $s $f)
  Assert-True ($f.MoveX.Count -ge 9 -and $f.ClickX[0] -eq 300 -and $f.ClickY[0] -eq 400) 'steps, target'
  Assert-True ([Math]::Abs($f.ClickTimes[1] - $f.ClickTimes[0] - 100) -lt 1) 'glide inside delay'
}
Test 'manual move: 11 px stops, 10 px does not' {
  foreach ($c in @(@(10,'max clicks',5),@(11,'mouse moved',2))) {
    $s = New-Fast; $s.PositionMode = 1; $s.Points = New-Pts @(,@(100,100,0)); $s.MaxClicks = 5
    $f = New-Object MelFakeInput $true; $f.ManualMoveAtClick = 2; $f.ManualMoveToX = 100 + $c[0]; $f.ManualMoveToY = 100
    $e = Invoke-FakeRun $s $f
    Assert-True ($e.StopReason -eq $c[1] -and $e.ClickCount -eq $c[2]) "offset $($c[0])"
  }
}
Test 'moving the mouse during the countdown does not stop the run' {
  $s = New-Fast; $s.StartTimerSec = 1; $s.PositionMode = 1; $s.Points = New-Pts @(,@(100,100,0)); $s.MaxClicks = 2
  $f = New-Object MelFakeInput $true; $f.ManualMoveAtWait = 1; $f.ManualMoveToX = 900; $f.ManualMoveToY = 900
  $e = Invoke-FakeRun $s $f
  Assert-True ($e.StopReason -eq 'max clicks') 'reference taken after countdown'
}
Test 'restore cursor returns after each click, no false stop' {
  $s = New-Fast; $s.PositionMode = 1; $s.Points = New-Pts @(,@(100,100,0)); $s.RestoreCursor = $true; $s.MaxClicks = 3
  $f = New-Object MelFakeInput $true; $f.CursorX = 700; $f.CursorY = 700
  $e = Invoke-FakeRun $s $f
  Assert-True ($f.CursorX -eq 700 -and $f.CursorY -eq 700 -and $f.ClickX[2] -eq 100) 'restored'
  Assert-True ($e.StopReason -eq 'max clicks') 'no false stop'
}
Test 'jitter at the screen edge causes no false mouse-moved stop' {
  $s = New-Fast; $s.PositionMode = 1; $s.Points = New-Pts @(,@(0,0,0)); $s.JitterPx = 50; $s.MaxClicks = 200
  $f = New-Object MelFakeInput $true; $f.ClampEnabled = $true; $f.ClampMinX = 0; $f.ClampMinY = 0
  $e = Invoke-FakeRun $s $f
  Assert-True ($e.StopReason -eq 'max clicks') "got $($e.StopReason)"
}
Test 'stop during glide: no click, cursor restored' {
  $s = New-Fast; $s.PositionMode = 1; $s.Points = New-Pts @(,@(300,300,0)); $s.Movement = 1; $s.GlideMs = 50
  $s.RestoreCursor = $true; $s.DelayMs = 100; $f = New-Object MelFakeInput $true; $f.CursorX = 10; $f.CursorY = 10
  $f.StopEngineAtMove = 3; $e = New-Object MelEngine $f; $f.Engine = $e; $e.Start($s); [void]$e.Join(5000)
  Assert-True ($e.ClickCount -eq 0 -and $e.StopReason -eq 'stopped') 'no click'
  Assert-True ($f.CursorX -eq 10 -and $f.CursorY -eq 10) 'restored'
}
```

- [ ] **Step 2: Run both test commands.** Expected: the new tests FAIL.
- [ ] **Step 3: Implement position handling** in the run loop's move step, for `PositionMode != 0` only:
  - At countdown end, set `reference = GetPos()`.
  - Before each move: with `StopOnManualMove`, if `GetPos()` differs from `reference` by more than 10 px on either axis, exit `"mouse moved"`.
  - Record `pre = GetPos()`. Compute the target with jitter: `Next(-N, N + 1)` per axis.
  - Jump: `MoveTo` target. Glide: `steps = max(1, GlideMs / 5)`, at step `i` with `t = i / steps` and `s = t*t*(3-2*t)`, move to rounded `pre + (target - pre) * s`, final step exactly on target, each step scheduled with `WaitUntil` and stop checked. `lead = GlideMs` for the schedule.
  - After any move, `reference = GetPos()` (read back, not the requested value, so OS clamping cannot trigger a false stop).
  - After the click, with `RestoreCursor`: `MoveTo(pre)`, `reference = GetPos()`. A stop during a glide also restores `pre` when `RestoreCursor` is on.
  - Sequence: `CurrentPointIndex` advances and wraps; the next delay uses `Points[i].DelayMs` when non-zero. Fixed uses `Points[0]` and ignores the override.
- [ ] **Step 4: Run both test commands.** Expected: `N passed, 0 failed`, including every Task 2 test unchanged.

---

### Task 6: Position panel and point recording in the GUI

**Files:**
- Modify: `MelAutoClicker.ps1`

**Interfaces:**
- Consumes: `MelEngine` position modes, `MelHotkeyWindow`, `Read-FormSettings`, `Write-FormSettings`, `Update-Validation`.
- Produces: `Add-MelPoint -Points <MelPoint[]> -Mode <int> -X <int> -Y <int>` returns a new `MelPoint[]` (headless, returned with a leading comma so one-element arrays stay arrays); `Add-RecordedPoint` (F7 handler that calls it).

- [ ] **Step 1: Write the failing test, then run both test commands.** Expected: FAIL, `Add-MelPoint` not found.

```powershell
Test 'recording: Sequence appends, Fixed replaces only the first point, Cursor ignores' {
  $pts = New-Pts @(@(1,1,0),@(2,2,0),@(3,3,0))
  $a = Add-MelPoint -Points $pts -Mode 2 -X 9 -Y 9
  Assert-True ($a.Length -eq 4 -and $a[3].X -eq 9) 'append'
  $b = Add-MelPoint -Points $pts -Mode 1 -X 9 -Y 9
  Assert-True ($b.Length -eq 3 -and $b[0].X -eq 9 -and $b[1].X -eq 2) 'sequence kept'
  $c = Add-MelPoint -Points @() -Mode 1 -X 9 -Y 9
  Assert-True ($c.Length -eq 1 -and $c[0].X -eq 9) 'empty list gets the point'
  $d = Add-MelPoint -Points $pts -Mode 0 -X 9 -Y 9
  Assert-True ($d.Length -eq 3 -and $d[0].X -eq 1) 'Cursor mode unchanged'
}
```

Implement `Add-MelPoint`, then run both test commands. Expected: `N passed, 0 failed`.

- [ ] **Step 2: Add the Position group** per the spec: mode dropdown, a `DataGridView` with editable X, Y, Delay columns, Record / Remove / Clear / Up / Down buttons, movement dropdown, glide ms, jitter px, stop on manual move, restore cursor. Status bar adds the current point index.
- [ ] **Step 3: Register F7 and implement `Add-RecordedPoint`.** It reads `[System.Windows.Forms.Cursor]::Position` and calls `Add-MelPoint`. It does nothing during a countdown or run. A bad grid cell turns red and disables Start.
- [ ] **Step 4: Run both test commands.** Expected: `N passed, 0 failed`.
- [ ] **Step 5: Manual check with Mel.** Record three points with F7 from another app. Run Sequence with Jump, then Glide with jitter. Run Fixed point and move the mouse by hand: expect stop reason `mouse moved`. Turn on Restore cursor: expect the cursor back at its start. Press F7 during a run: expect no new point. Set a per-point delay below hold: expect red field and Start disabled.

---

### Task 7: Profile store (headless)

**Files:**
- Modify: `MelAutoClicker.ps1`

**Interfaces:**
- Consumes: `MelSettings`, `MelPoint`.
- Produces in PowerShell (all take explicit `-Path` or a store, none touch WinForms):
  - `Get-MelProfilePath` returns `%APPDATA%\MelAutoClicker\profiles.json`.
  - `Read-MelProfileStore -Path` returns `@{ Profiles = [ordered] name -> MelSettings; LastProfile = string; Notice = string }`.
  - `Write-MelProfileStore -Path -Store` writes atomically.
  - `ConvertTo-MelProfileJson($settings)` and `ConvertFrom-MelProfileJson($obj)` map camelCase fields.
  - `Add-MelProfile -Store -Name -Settings`, `Rename-MelProfile -Store -Old -New`, `Remove-MelProfile -Store -Name`: each returns `$null` or an error string.

- [ ] **Step 1: Write the failing tests.** Each uses a fresh temp folder from `New-TempDir`, removed afterwards.

```powershell
Test 'missing file gives defaults, no notice' {
  $r = Read-MelProfileStore -Path (Join-Path (New-TempDir) 'profiles.json')
  Assert-True ($r.Profiles.Contains('Default') -and $r.LastProfile -eq 'Default' -and -not $r.Notice) 'defaults'
}
Test 'round-trip keeps every field' {
  $p = Join-Path (New-TempDir) 'profiles.json'; $s = New-Object MelSettings
  $s.Button = 1; $s.IsDouble = $true; $s.DelayMs = 250; $s.HoldMs = 20; $s.PositionMode = 2
  $s.Points = New-Pts @(@(1,2,0),@(3,4,500)); $s.StopOnManualMove = $false; $s.StartStopKey = 0x77
  $st = Read-MelProfileStore -Path $p; $st.Profiles['Work'] = $s; $st.LastProfile = 'Work'
  Write-MelProfileStore -Path $p -Store $st
  $r = Read-MelProfileStore -Path $p; $w = $r.Profiles['Work']
  Assert-True ($r.LastProfile -eq 'Work' -and $w.Button -eq 1 -and $w.IsDouble -and $w.DelayMs -eq 250) 'scalars'
  Assert-True ($w.Points.Length -eq 2 -and $w.Points[1].DelayMs -eq 500 -and -not $w.StopOnManualMove) 'points, flags'
  Assert-True (-not (Test-Path "$p.tmp")) 'no temp file left'
}
Test 'one-point and zero-point lists survive a round-trip' {
  foreach ($n in 0,1) {
    $p = Join-Path (New-TempDir) 'profiles.json'; $s = New-Object MelSettings
    if ($n) { $s.Points = New-Pts @(,@(7,8,0)) }
    $st = Read-MelProfileStore -Path $p; $st.Profiles['Default'] = $s; Write-MelProfileStore -Path $p -Store $st
    $r = (Read-MelProfileStore -Path $p).Profiles['Default']
    Assert-True ($r.Points.Length -eq $n) "count $n"
  }
}
Test 'corrupt file is renamed and defaults are used' {
  $p = Join-Path (New-TempDir) 'profiles.json'; Set-Content $p '{ not json'
  $r = Read-MelProfileStore -Path $p
  Assert-True ((Test-Path "$p.bad") -and -not (Test-Path $p) -and $r.Notice) 'renamed, notice'
  Assert-True ($r.Profiles['Default'].DelayMs -eq 100) 'defaults'
}
Test 'unsupported version is treated as invalid' {
  $p = Join-Path (New-TempDir) 'profiles.json'; Set-Content $p '{"version":99,"profiles":{}}'
  Assert-True ((Read-MelProfileStore -Path $p).Notice -and (Test-Path "$p.bad")) 'renamed'
}
Test 'unknown, missing, and invalid fields' {
  $p = Join-Path (New-TempDir) 'profiles.json'
  Set-Content $p '{"version":1,"lastProfile":"Gone","profiles":{"A":{"delayMs":"abc","holdMs":999,"button":1,"mystery":true}}}'
  $r = Read-MelProfileStore -Path $p; $a = $r.Profiles['A']
  Assert-True ($a.DelayMs -eq 100 -and $a.HoldMs -eq 0 -and $a.Button -eq 1 -and $a.JitterPx -eq 0) 'field-level defaults'
  Assert-True ($r.LastProfile -eq 'Default' -and $r.Profiles.Contains('Default')) 'Default restored'
  Assert-True (-not (Test-Path "$p.bad")) 'file kept'
}
Test 'cross-field conflict on load resets hold and glide' {
  $p = Join-Path (New-TempDir) 'profiles.json'
  Set-Content $p '{"version":1,"profiles":{"A":{"delayMs":5,"holdMs":20}}}'
  $a = (Read-MelProfileStore -Path $p).Profiles['A']
  Assert-True ($a.HoldMs -eq 0 -and $a.Validate().Length -eq 0) 'valid after load'
}
Test 'profile actions and their limits' {
  $st = Read-MelProfileStore -Path (Join-Path (New-TempDir) 'profiles.json'); $s = New-Object MelSettings
  Assert-True ($null -eq (Add-MelProfile -Store $st -Name ' Work ' -Settings $s) -and $st.Profiles.Contains('Work')) 'add trims'
  Assert-True ((Add-MelProfile -Store $st -Name 'work' -Settings $s)) 'duplicate refused'
  Assert-True ((Add-MelProfile -Store $st -Name '' -Settings $s)) 'empty refused'
  Assert-True ((Add-MelProfile -Store $st -Name ('x' * 41) -Settings $s)) 'too long refused'
  Assert-True ($null -eq (Rename-MelProfile -Store $st -Old 'Work' -New 'Job') -and $st.Profiles.Contains('Job')) 'rename'
  Assert-True ((Rename-MelProfile -Store $st -Old 'Default' -New 'X')) 'Default rename refused'
  Assert-True ((Remove-MelProfile -Store $st -Name 'Default')) 'Default delete refused'
  Assert-True ($null -eq (Remove-MelProfile -Store $st -Name 'Job') -and -not $st.Profiles.Contains('Job')) 'delete'
}
```

- [ ] **Step 2: Run both test commands.** Expected: the new tests FAIL.
- [ ] **Step 3: Implement the store.** Choices the tests leave open:
  - Serialize with `ConvertTo-Json -InputObject $obj -Depth 6` so 5.1 does not unroll arrays. Build `points` with `@(...)`, and on read wrap with `@(...)`.
  - Write UTF-8 without BOM via `[IO.File]::WriteAllText`, then `[IO.File]::Replace` when the target exists, otherwise `[IO.File]::Move`.
  - Load per field: a value is applied only if it parses to the right type and passes a one-field `Validate()` check. After all fields, if `Validate()` still reports errors, set `HoldMs` and `GlideMs` to 0.
- [ ] **Step 4: Run both test commands.** Expected: `N passed, 0 failed`.

---

### Task 8: Profile bar and hotkey pickers in the GUI

**Files:**
- Modify: `MelAutoClicker.ps1`

**Interfaces:**
- Consumes: Task 7 store functions, `MelHotkeyWindow.Bind`, `$script:Current`.

- [ ] **Step 1: Add the profile bar:** dropdown, Save, Save As, Rename, Delete. Load the store on launch, apply `LastProfile`, and show any `Notice` in the status bar. Switching profile saves the current one first. All bar actions are disabled during a run. Errors from store functions show inline. Save As and Rename ask for the name in a small modal dialog.
- [ ] **Step 2: Add the hotkey pickers:** two dropdowns of F1 to F24 without F12. On change, call `Bind`. On `$false`, show `Key is in use by another app` inline and revert the dropdown. Applying a profile rebinds its keys the same way.
- [ ] **Step 3: Save on close.** In `FormClosing`, after stop and before `ReleaseAll`, write `$script:Current` under the active profile inside `try/catch`. A failure never blocks closing.
- [ ] **Step 4: Run both test commands.** Expected: `N passed, 0 failed`.
- [ ] **Step 5: Manual check with Mel.** Create, rename, and delete a profile. Change settings and restart: values persist. Leave a field invalid and close: the last valid value returns on restart. Bind a hotkey already held by another app: inline error, old key still works. Corrupt the JSON by hand and launch: one-line notice, `profiles.json.bad` exists.

---

### Task 9: README and full manual pass

**Files:**
- Create: `README.md`

**Interfaces:**
- Consumes: the finished script.

- [ ] **Step 1: Write `README.md`:** how to launch, the options, hotkeys, profile location, and the spec's Known limits section word for word.
- [ ] **Step 2: Run both test commands.** Expected: `N passed, 0 failed`.
- [ ] **Step 3: Run the spec's full manual list with Mel on Windows 11.** Include what earlier tasks did not cover: 1 ms and 10 ms delay with the window covered, hold time in a game that polls input, 125% and 150% scaling, and a second monitor. Expected: each item behaves as the spec says. At 1 ms delay, one core near full use is expected by the spec's spin rule.
- [ ] **Step 4: Confirm the cleanup rule.** Close during a run. Expected: Task Manager shows no `powershell.exe` from this script and no `csc.exe`.
