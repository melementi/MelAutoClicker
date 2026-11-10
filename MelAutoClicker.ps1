param([switch]$DryRun, [switch]$SelfTest, [switch]$CreateShortcut)
$script:HostPreloadedWinForms = [bool]([AppDomain]::CurrentDomain.GetAssemblies() | Where-Object { $_.GetName().Name -eq 'System.Windows.Forms' })

$ErrorActionPreference = 'Stop'

$script:MelCoreSource = @'
using System;
using System.Diagnostics;
using System.Threading;
using System.Runtime.InteropServices;

using System.Collections.Generic;

public sealed class MelPoint
{
    public int X;
    public int Y;
    public int DelayMs;
}

public sealed class MelSettings
{
    public const int MaxDelay = 3600000;

    public int Button;
    public bool IsDouble;
    public int HoldMs;
    public bool RandomDelay;
    public int DelayMs, MinDelayMs, MaxDelayMs;
    public int StartTimerSec, DurationSec, MaxClicks;
    public int PositionMode;
    public MelPoint[] Points;
    public int Movement;
    public int GlideMs, JitterPx;
    public bool StopOnManualMove, RestoreCursor;
    public int StartStopKey, RecordKey;

    public MelSettings()
    {
        Button = 0;
        IsDouble = false;
        HoldMs = 0;
        RandomDelay = false;
        DelayMs = 100;
        MinDelayMs = 50;
        MaxDelayMs = 150;
        StartTimerSec = 3;
        DurationSec = 0;
        MaxClicks = 0;
        PositionMode = 0;
        Points = new MelPoint[0];
        Movement = 0;
        GlideMs = 0;
        JitterPx = 0;
        StopOnManualMove = true;
        RestoreCursor = false;
        StartStopKey = 0x75;
        RecordKey = 0x76;
    }

    public MelSettings Clone()
    {
        MelSettings c = (MelSettings)MemberwiseClone();
        MelPoint[] src = Points ?? new MelPoint[0];
        c.Points = new MelPoint[src.Length];
        for (int i = 0; i < src.Length; i++)
        {
            c.Points[i] = new MelPoint { X = src[i].X, Y = src[i].Y, DelayMs = src[i].DelayMs };
        }
        return c;
    }

    static bool IsHotkey(int vk)
    {
        return vk >= 0x70 && vk <= 0x87 && vk != 0x7B;
    }

    public string[] Validate()
    {
        List<string> e = new List<string>();
        if (Button < 0 || Button > 2) e.Add("Button: must be 0 (left), 1 (right) or 2 (middle)");
        if (HoldMs < 0 || HoldMs > 50) e.Add("HoldMs: must be 0 to 50");
        if (PositionMode < 0 || PositionMode > 2) e.Add("PositionMode: must be 0, 1 or 2");
        if (Movement < 0 || Movement > 1) e.Add("Movement: must be 0 or 1");
        if (JitterPx < 0 || JitterPx > 50) e.Add("JitterPx: must be 0 to 50");
        if (StartTimerSec < 0 || StartTimerSec > 3600) e.Add("StartTimerSec: must be 0 to 3600");
        if (DurationSec < 0 || DurationSec > 86400) e.Add("DurationSec: must be 0 to 86400");
        if (MaxClicks < 0) e.Add("MaxClicks: must be 0 or more");
        if (!IsHotkey(StartStopKey)) e.Add("StartStopKey: must be F1 to F24 except F12");
        if (!IsHotkey(RecordKey)) e.Add("RecordKey: must be F1 to F24 except F12");
        if (StartStopKey == RecordKey) e.Add("RecordKey: must differ from StartStopKey");

        int minDelay;
        if (RandomDelay)
        {
            bool rangeOk = true;
            if (MinDelayMs < 1 || MinDelayMs > MaxDelay) { e.Add("MinDelayMs: must be 1 to 3600000"); rangeOk = false; }
            if (MaxDelayMs < 1 || MaxDelayMs > MaxDelay) { e.Add("MaxDelayMs: must be 1 to 3600000"); rangeOk = false; }
            if (rangeOk && MinDelayMs > MaxDelayMs) e.Add("MinDelayMs: must not exceed MaxDelayMs");
            minDelay = MinDelayMs;
        }
        else
        {
            if (DelayMs < 1 || DelayMs > MaxDelay) e.Add("DelayMs: must be 1 to 3600000");
            minDelay = DelayMs;
        }

        if (PositionMode == 2 && Points != null)
        {
            for (int i = 0; i < Points.Length; i++)
            {
                int d = Points[i].DelayMs;
                if (d == 0) continue;
                if (d < 1 || d > MaxDelay) e.Add("Points: point " + (i + 1) + " delay must be 1 to 3600000");
                else if (d < minDelay) minDelay = d;
            }
        }

        if (HoldMs >= minDelay) e.Add("HoldMs: must be less than the shortest delay");

        if (Movement == 1 && PositionMode != 0)
        {
            if (GlideMs < 0 || GlideMs > 2000) e.Add("GlideMs: must be 0 to 2000");
            else if (GlideMs > 0 && GlideMs >= minDelay - HoldMs) e.Add("GlideMs: must be less than the shortest delay minus HoldMs");
        }
        return e.ToArray();
    }

    public string[] ValidateForStart(int vx, int vy, int vw, int vh)
    {
        List<string> e = new List<string>(Validate());
        if (PositionMode != 0)
        {
            int n = Points == null ? 0 : Points.Length;
            if (n == 0)
            {
                e.Add("Points: record at least one point");
            }
            else
            {
                int last = PositionMode == 1 ? 1 : n;
                for (int i = 0; i < last; i++)
                {
                    MelPoint p = Points[i];
                    if (p.X < vx || p.X >= vx + vw || p.Y < vy || p.Y >= vy + vh)
                        e.Add("Points: point " + (i + 1) + " is outside the desktop");
                }
            }
        }
        return e.ToArray();
    }
}

public interface IInput
{
    void BeginRun();
    void EndRun();
    double NowMs();
    void Wait(double ms);
    void Click(int button, bool isDouble, int holdMs);
    void MoveTo(int x, int y);
    void GetPos(out int x, out int y);
}

public enum MelState { Idle, Countdown, Running }

public sealed class MelEngine
{
    readonly IInput input;
    readonly object gate = new object();
    MelSettings cfg;
    volatile Thread thread;
    volatile bool running;
    volatile bool stopFlag;
    volatile string stopReason = "";
    volatile int state;
    volatile int countdown;
    volatile int pointIndex;
    long clickCount;
    long elapsedMs;
    bool originSet;
    double origin;
    double durationEnd;

    public MelEngine(IInput input)
    {
        this.input = input;
    }

    public bool IsRunning { get { return running; } }
    public bool ThreadAlive { get { Thread t = thread; return t != null && t.IsAlive; } }
    public long ClickCount { get { return Interlocked.Read(ref clickCount); } }
    public long ElapsedMs { get { return Interlocked.Read(ref elapsedMs); } }
    public MelState State { get { return (MelState)state; } }
    public string StopReason { get { return stopReason; } }
    public int CountdownRemainingSec { get { return countdown; } }
    public int CurrentPointIndex { get { return pointIndex; } }

    public void Start(MelSettings s)
    {
        lock (gate)
        {
            if (running) throw new InvalidOperationException("The engine is already running.");
            cfg = s.Clone();
            stopFlag = false;
            stopReason = "";
            Interlocked.Exchange(ref clickCount, 0);
            Interlocked.Exchange(ref elapsedMs, 0);
            countdown = 0;
            pointIndex = 0;
            originSet = false;
            durationEnd = double.MaxValue;
            state = (int)(cfg.StartTimerSec > 0 ? MelState.Countdown : MelState.Running);
            running = true;
            Thread t = new Thread(Run);
            t.IsBackground = true;
            t.Name = "MelEngine";
            thread = t;
            t.Start();
        }
    }

    public void Stop()
    {
        stopFlag = true;
    }

    public bool Join(int timeoutMs)
    {
        Thread t = thread;
        return t == null || t.Join(timeoutMs);
    }

    void Run()
    {
        try
        {
            input.BeginRun();
            stopReason = Loop();
        }
        catch (Exception ex)
        {
            stopReason = "error: " + ex.Message;
        }
        finally
        {
            try
            {
                input.EndRun();
            }
            catch (Exception ex)
            {
                stopReason = "error: " + ex.Message;
            }
            state = (int)MelState.Idle;
            running = false;
        }
    }

    string Loop()
    {
        MelSettings s = cfg;
        for (int n = s.StartTimerSec; n > 0; n--)
        {
            countdown = n;
            if (!WaitUntil(input.NowMs() + 1000)) return EndReason();
        }
        countdown = 0;
        state = (int)MelState.Running;

        Random rng = new Random();
        int mode = s.PositionMode;
        int npts = s.Points == null ? 0 : s.Points.Length;
        int lead = (mode != 0 && s.Movement == 1) ? s.GlideMs : 0;
        int refX = 0, refY = 0, preX = 0, preY = 0;
        if (mode != 0) input.GetPos(out refX, out refY);
        double target = input.NowMs() + lead;
        while (true)
        {
            int delay = s.RandomDelay ? rng.Next(s.MinDelayMs, s.MaxDelayMs + 1) : s.DelayMs;
            MelPoint pt = null;
            if (mode != 0)
            {
                pt = s.Points[mode == 1 ? 0 : pointIndex];
                if (mode == 2 && pt.DelayMs > 0) delay = pt.DelayMs;
            }
            if (!WaitUntil(target - lead)) return EndReason();

            if (mode != 0)
            {
                int cx, cy;
                input.GetPos(out cx, out cy);
                if (s.StopOnManualMove && (Math.Abs(cx - refX) > 10 || Math.Abs(cy - refY) > 10)) return "mouse moved";
                preX = cx;
                preY = cy;
                int tx = pt.X, ty = pt.Y;
                if (s.JitterPx > 0)
                {
                    tx += rng.Next(-s.JitterPx, s.JitterPx + 1);
                    ty += rng.Next(-s.JitterPx, s.JitterPx + 1);
                }
                if (lead == 0)
                {
                    input.MoveTo(tx, ty);
                }
                else if (!Glide(preX, preY, tx, ty, target, lead))
                {
                    if (s.RestoreCursor) input.MoveTo(preX, preY);
                    return EndReason();
                }
                input.GetPos(out refX, out refY);
            }

            if (!originSet)
            {
                origin = target;
                if (s.DurationSec > 0) durationEnd = origin + s.DurationSec * 1000.0;
                originSet = true;
            }
            input.Click(s.Button, s.IsDouble, s.HoldMs);
            long count = Interlocked.Increment(ref clickCount);
            Interlocked.Exchange(ref elapsedMs, (long)(input.NowMs() - origin));
            if (mode != 0)
            {
                if (s.RestoreCursor)
                {
                    input.MoveTo(preX, preY);
                    input.GetPos(out refX, out refY);
                }
                if (mode == 2) pointIndex = (pointIndex + 1) % npts;
            }
            if (s.MaxClicks > 0 && count >= s.MaxClicks) return "max clicks";

            target += delay;
            double now = input.NowMs();
            if (now - target > delay) target = now + lead;
        }
    }

    bool Glide(int px, int py, int tx, int ty, double target, int lead)
    {
        int steps = Math.Max(1, lead / 5);
        double start = target - lead;
        for (int i = 1; i <= steps; i++)
        {
            if (!WaitUntil(start + (double)lead * i / steps)) return false;
            if (i == steps)
            {
                input.MoveTo(tx, ty);
            }
            else
            {
                double t = (double)i / steps;
                double e = t * t * (3 - 2 * t);
                input.MoveTo(px + (int)Math.Round((tx - px) * e), py + (int)Math.Round((ty - py) * e));
            }
        }
        return true;
    }

    string EndReason()
    {
        return stopFlag ? "stopped" : "duration";
    }

    bool WaitUntil(double t)
    {
        while (true)
        {
            if (stopFlag) return false;
            double now = input.NowMs();
            if (now >= durationEnd)
            {
                if (originSet) Interlocked.Exchange(ref elapsedMs, (long)(durationEnd - origin));
                return false;
            }
            if (now >= t) return true;
            if (originSet) Interlocked.Exchange(ref elapsedMs, (long)(now - origin));
            double remaining = Math.Min(t, durationEnd) - now;
            if (remaining > 50) input.Wait(20);
            else input.Wait(remaining);
        }
    }
}

public sealed class MelNative : IInput
{
    [StructLayout(LayoutKind.Sequential)]
    struct MOUSEINPUT
    {
        public int dx;
        public int dy;
        public uint mouseData;
        public uint dwFlags;
        public uint time;
        public IntPtr dwExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct INPUT
    {
        public uint type;
        public MOUSEINPUT mi;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct POINT
    {
        public int X;
        public int Y;
    }

    [DllImport("user32.dll")]
    static extern uint SendInput(uint nInputs, INPUT[] pInputs, int cbSize);
    [DllImport("user32.dll")]
    static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")]
    static extern bool GetCursorPos(out POINT p);
    [DllImport("user32.dll")]
    static extern bool SetProcessDpiAwarenessContext(IntPtr value);
    [DllImport("user32.dll")]
    static extern bool SetProcessDPIAware();
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
    static extern IntPtr CreateWaitableTimerExW(IntPtr attrs, string name, uint flags, uint access);
    [DllImport("kernel32.dll")]
    static extern bool SetWaitableTimer(IntPtr timer, ref long dueTime, int period, IntPtr routine, IntPtr arg, bool resume);
    [DllImport("kernel32.dll")]
    static extern uint WaitForSingleObject(IntPtr handle, uint ms);
    [DllImport("kernel32.dll")]
    static extern bool CloseHandle(IntPtr handle);
    [DllImport("winmm.dll")]
    static extern uint timeBeginPeriod(uint ms);
    [DllImport("winmm.dll")]
    static extern uint timeEndPeriod(uint ms);

    readonly Stopwatch watch = Stopwatch.StartNew();
    readonly INPUT[] one = new INPUT[1];
    readonly INPUT[] two = new INPUT[2];
    readonly INPUT[] four = new INPUT[4];
    static readonly int inputSize = Marshal.SizeOf(typeof(INPUT));
    IntPtr timer = IntPtr.Zero;
    bool periodActive;

    public static int InputSize { get { return inputSize; } }

    public static void SetDpiAware()
    {
        try
        {
            if (!SetProcessDpiAwarenessContext((IntPtr)(-4))) SetProcessDPIAware();
        }
        catch (EntryPointNotFoundException)
        {
            SetProcessDPIAware();
        }
    }

    public void BeginRun()
    {
        EndRun();
        timer = CreateWaitableTimerExW(IntPtr.Zero, null, 0x2, 0x1F0003);
        if (timer == IntPtr.Zero) periodActive = timeBeginPeriod(1) == 0;
    }

    public void EndRun()
    {
        if (timer != IntPtr.Zero)
        {
            CloseHandle(timer);
            timer = IntPtr.Zero;
        }
        if (periodActive)
        {
            timeEndPeriod(1);
            periodActive = false;
        }
    }

    public double NowMs()
    {
        return watch.ElapsedTicks * 1000.0 / Stopwatch.Frequency;
    }

    public void Wait(double ms)
    {
        if (ms <= 0) return;
        if (timer != IntPtr.Zero)
        {
            long due = -(long)(ms * 10000.0);
            if (due == 0) due = -1;
            if (SetWaitableTimer(timer, ref due, 0, IntPtr.Zero, IntPtr.Zero, false))
            {
                WaitForSingleObject(timer, (uint)Math.Min(ms + 1000.0, 4000000000.0));
                return;
            }
        }
        Thread.Sleep((int)Math.Ceiling(ms));
    }

    static uint DownFlag(int button)
    {
        return button == 1 ? 0x0008u : button == 2 ? 0x0020u : 0x0002u;
    }

    static uint UpFlag(int button)
    {
        return button == 1 ? 0x0010u : button == 2 ? 0x0040u : 0x0004u;
    }

    void Fill(INPUT[] a, int i, uint flag)
    {
        a[i].mi.dwFlags = flag;
    }

    void Send(INPUT[] a, uint up)
    {
        uint sent = SendInput((uint)a.Length, a, inputSize);
        if (sent == (uint)a.Length) return;
        if (sent % 2 == 1) TryRelease(up);
        throw new InvalidOperationException("SendInput was blocked or failed.");
    }

    bool TryRelease(uint up)
    {
        Fill(one, 0, up);
        for (int i = 0; i < 3; i++)
        {
            if (SendInput(1, one, inputSize) == 1) return true;
        }
        return false;
    }

    public void Click(int button, bool isDouble, int holdMs)
    {
        uint down = DownFlag(button);
        uint up = UpFlag(button);
        if (holdMs <= 0)
        {
            INPUT[] a = isDouble ? four : two;
            for (int i = 0; i < a.Length; i += 2)
            {
                Fill(a, i, down);
                Fill(a, i + 1, up);
            }
            Send(a, up);
            return;
        }
        int times = isDouble ? 2 : 1;
        for (int n = 0; n < times; n++)
        {
            Fill(one, 0, down);
            if (SendInput(1, one, inputSize) != 1)
                throw new InvalidOperationException("SendInput was blocked or failed.");
            bool released = false;
            try
            {
                Wait(holdMs);
            }
            finally
            {
                released = TryRelease(up);
            }
            if (!released)
                throw new InvalidOperationException("Mouse button may be stuck down: SendInput failed to release it.");
        }
    }

    public void MoveTo(int x, int y)
    {
        SetCursorPos(x, y);
    }

    public void GetPos(out int x, out int y)
    {
        POINT p;
        GetCursorPos(out p);
        x = p.X;
        y = p.Y;
    }
}

public sealed class MelFakeInput : IInput
{
    readonly bool virtualTime;
    readonly Stopwatch watch = Stopwatch.StartNew();
    double clock;

    public double ClickCostMs;
    public int StallAfterClick;
    public double StallMs;
    public int ThrowAtClick;
    public int CursorX, CursorY;
    public int BeginCount, EndCount;
    public List<double> ClickTimes = new List<double>();
    public List<bool> ClickDouble = new List<bool>();
    public List<int> ClickButton = new List<int>();
    public List<int> ClickX = new List<int>();
    public List<int> ClickY = new List<int>();
    public List<int> MoveX = new List<int>();
    public List<int> MoveY = new List<int>();
    public int HoldSeen;
    public int ManualMoveAtClick, ManualMoveToX, ManualMoveToY;
    public int ManualMoveAtWait;
    public int StopEngineAtMove;
    public MelEngine Engine;
    public bool ClampEnabled;
    public int ClampMinX, ClampMinY;
    int waitCount;

    public MelFakeInput(bool virtualTime)
    {
        this.virtualTime = virtualTime;
    }

    public void BeginRun() { BeginCount++; }
    public void EndRun() { EndCount++; }

    public double NowMs()
    {
        if (virtualTime)
        {
            clock += 0.01;
            return clock;
        }
        return watch.ElapsedTicks * 1000.0 / Stopwatch.Frequency;
    }

    public void Wait(double ms)
    {
        if (ms <= 0) return;
        waitCount++;
        if (ManualMoveAtWait > 0 && waitCount == ManualMoveAtWait)
        {
            CursorX = ManualMoveToX;
            CursorY = ManualMoveToY;
        }
        if (virtualTime) clock += ms;
        else Thread.Sleep((int)Math.Ceiling(ms));
    }

    public void Click(int button, bool isDouble, int holdMs)
    {
        int n = ClickTimes.Count + 1;
        if (ThrowAtClick > 0 && n == ThrowAtClick) throw new InvalidOperationException("fake click failure");
        ClickTimes.Add(NowMs());
        ClickDouble.Add(isDouble);
        ClickButton.Add(button);
        ClickX.Add(CursorX);
        ClickY.Add(CursorY);
        HoldSeen = holdMs;
        Wait(holdMs + ClickCostMs);
        if (StallAfterClick > 0 && n == StallAfterClick) Wait(StallMs);
        if (ManualMoveAtClick > 0 && n == ManualMoveAtClick)
        {
            CursorX = ManualMoveToX;
            CursorY = ManualMoveToY;
        }
    }

    public void MoveTo(int x, int y)
    {
        MoveX.Add(x);
        MoveY.Add(y);
        if (ClampEnabled)
        {
            if (x < ClampMinX) x = ClampMinX;
            if (y < ClampMinY) y = ClampMinY;
        }
        CursorX = x;
        CursorY = y;
        if (StopEngineAtMove > 0 && MoveX.Count == StopEngineAtMove && Engine != null) Engine.Stop();
    }

    public void GetPos(out int x, out int y)
    {
        x = CursorX;
        y = CursorY;
    }
}
'@

$script:MelUiSource = @'
public sealed class MelHotkeyWindow : System.Windows.Forms.NativeWindow
{
    public const int StartStopId = 1, RecordId = 2;
    const int WM_HOTKEY = 0x0312;
    const uint MOD_NOREPEAT = 0x4000;

    [DllImport("user32.dll", SetLastError = true)]
    static extern bool RegisterHotKey(IntPtr hWnd, int id, uint modifiers, uint vk);
    [DllImport("user32.dll")]
    static extern bool UnregisterHotKey(IntPtr hWnd, int id);

    public event Action<int> Pressed;
    readonly int[] keys = new int[3];

    public MelHotkeyWindow(IntPtr handle)
    {
        AssignHandle(handle);
    }

    public bool Bind(int id, int vk)
    {
        int old = keys[id];
        if (old != 0) UnregisterHotKey(Handle, id);
        if (RegisterHotKey(Handle, id, MOD_NOREPEAT, (uint)vk))
        {
            keys[id] = vk;
            return true;
        }
        if (old != 0 && !RegisterHotKey(Handle, id, MOD_NOREPEAT, (uint)old)) keys[id] = 0;
        return false;
    }

    public void Unbind(int id)
    {
        if (keys[id] != 0) UnregisterHotKey(Handle, id);
        keys[id] = 0;
    }

    public void ReleaseAll()
    {
        for (int id = 1; id <= 2; id++)
        {
            if (keys[id] != 0) UnregisterHotKey(Handle, id);
            keys[id] = 0;
        }
        ReleaseHandle();
    }

    protected override void WndProc(ref System.Windows.Forms.Message m)
    {
        if (m.Msg == WM_HOTKEY)
        {
            Action<int> h = Pressed;
            if (h != null) h(m.WParam.ToInt32());
            return;
        }
        base.WndProc(ref m);
    }
}

public static class MelDark
{
    [DllImport("dwmapi.dll")]
    static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int value, int size);

    public static void SetTitleBar(IntPtr hwnd, bool dark)
    {
        int v = dark ? 1 : 0;
        try { DwmSetWindowAttribute(hwnd, 20, ref v, 4); } catch (Exception) { }
    }
}
'@

$script:MelProfileNameMax = 40
$script:MelFieldOrder = 'Button','IsDouble','HoldMs','RandomDelay','DelayMs','MinDelayMs','MaxDelayMs',
    'StartTimerSec','DurationSec','MaxClicks','PositionMode','Movement','GlideMs','JitterPx',
    'StopOnManualMove','RestoreCursor','StartStopKey','RecordKey'
$script:MelBoolFields = 'IsDouble','RandomDelay','StopOnManualMove','RestoreCursor'

function Get-MelProfilePath {
    Join-Path $env:APPDATA 'MelAutoClicker\profiles.json'
}

function ConvertTo-MelCamel($name) {
    $name.Substring(0, 1).ToLowerInvariant() + $name.Substring(1)
}

function ConvertTo-MelInt($v) {
    if ($v -is [int]) { return $v }
    if ($v -is [long] -or $v -is [double] -or $v -is [decimal]) {
        $d = [double]$v
        if ($d -ge -2147483648 -and $d -le 2147483647 -and $d -eq [Math]::Truncate($d)) { return [int]$d }
    }
}

function Get-MelProp($obj, $name) {
    if ($obj -is [pscustomobject]) { $obj.PSObject.Properties[$name] }
}

function Test-MelField($name, $value) {
    $c = New-Object MelSettings
    $c.PositionMode = 1; $c.Movement = 1
    $c.DelayMs = [MelSettings]::MaxDelay; $c.MinDelayMs = 1; $c.MaxDelayMs = [MelSettings]::MaxDelay
    $c.RandomDelay = ($name -eq 'MinDelayMs' -or $name -eq 'MaxDelayMs')
    if ($name -eq 'StartStopKey') { $c.RecordKey = if ($value -eq 0x70) { 0x71 } else { 0x70 } }
    if ($name -eq 'RecordKey') { $c.StartStopKey = if ($value -eq 0x70) { 0x71 } else { 0x70 } }
    $c.$name = $value
    @($c.Validate() | Where-Object { $_ -like "${name}:*" }).Count -eq 0
}

function ConvertTo-MelProfileJson($settings) {
    $o = [ordered]@{}
    foreach ($n in $script:MelFieldOrder) { $o[(ConvertTo-MelCamel $n)] = $settings.$n }
    $pts = @()
    foreach ($p in $settings.Points) { $pts += [ordered]@{ x = $p.X; y = $p.Y; delayMs = $p.DelayMs } }
    $o['points'] = $pts
    $o
}

function ConvertFrom-MelProfileJson($obj) {
    $s = New-Object MelSettings
    if ($obj -isnot [pscustomobject]) { return $s }

    foreach ($n in $script:MelFieldOrder) {
        $p = Get-MelProp $obj (ConvertTo-MelCamel $n)
        if (-not $p) { continue }
        if ($script:MelBoolFields -contains $n) {
            if ($p.Value -is [bool]) { $s.$n = $p.Value }
        } else {
            $v = ConvertTo-MelInt $p.Value
            if ($null -ne $v -and (Test-MelField $n $v)) { $s.$n = $v }
        }
    }

    $list = New-Object System.Collections.ArrayList
    $pp = Get-MelProp $obj 'points'
    if ($pp -and $pp.Value -is [array]) {
        foreach ($e in $pp.Value) {
            $x = ConvertTo-MelInt (Get-MelProp $e 'x').Value
            $y = ConvertTo-MelInt (Get-MelProp $e 'y').Value
            if ($null -eq $x -or $null -eq $y) { continue }
            $d = ConvertTo-MelInt (Get-MelProp $e 'delayMs').Value
            $pt = New-Object MelPoint
            $pt.X = $x; $pt.Y = $y
            if ($null -ne $d -and $d -ge 0 -and $d -le [MelSettings]::MaxDelay) { $pt.DelayMs = $d }
            [void]$list.Add($pt)
        }
    }
    $s.Points = $list.ToArray()

    if ($s.StartStopKey -eq $s.RecordKey) { $s.StartStopKey = 0x75; $s.RecordKey = 0x76 }
    if ($s.MinDelayMs -gt $s.MaxDelayMs) { $s.MinDelayMs = 50; $s.MaxDelayMs = 150 }
    if ($s.Validate().Length -gt 0) { $s.HoldMs = 0; $s.GlideMs = 0 }
    $s
}

function Test-MelProfileName($name) {
    if ($name.Length -lt 1) { return 'Profile name must not be empty.' }
    if ($name.Length -gt $script:MelProfileNameMax) { return "Profile name must be at most $script:MelProfileNameMax characters." }
}

function Find-MelProfileKey($store, $name) {
    foreach ($k in $store.Profiles.Keys) { if ($k -ieq $name) { return $k } }
}

function Read-MelProfileStore {
    param([string]$Path)
    $Path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    $store = @{ Profiles = [ordered]@{}; LastProfile = 'Default'; Notice = ''; DarkMode = $false; DarkModeSet = $false; AlwaysOnTop = $false }
    $store.Profiles['Default'] = New-Object MelSettings
    if (-not [IO.File]::Exists($Path)) { return $store }

    try {
        $root = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($Path))
        if ($root -isnot [pscustomobject]) { throw 'root is not an object' }
        $ver = ConvertTo-MelInt (Get-MelProp $root 'version').Value
        if ($ver -ne 1) { throw 'unsupported version' }
        $pp = Get-MelProp $root 'profiles'
        if ($pp -and $pp.Value -isnot [pscustomobject]) { throw 'profiles is not an object' }

        $profiles = [ordered]@{}
        if ($pp) {
            foreach ($prop in $pp.Value.PSObject.Properties) {
                $name = $prop.Name.Trim()
                if (Test-MelProfileName $name) { continue }
                if ($name -ieq 'Default') { $name = 'Default' }
                $dup = $false
                foreach ($k in $profiles.Keys) { if ($k -ieq $name) { $dup = $true } }
                if ($dup) { continue }
                $profiles[$name] = ConvertFrom-MelProfileJson $prop.Value
            }
        }
        if (-not $profiles.Contains('Default')) {
            $withDefault = [ordered]@{ Default = (New-Object MelSettings) }
            foreach ($k in $profiles.Keys) { $withDefault[$k] = $profiles[$k] }
            $profiles = $withDefault
        }
        $store.Profiles = $profiles
        $lp = Get-MelProp $root 'lastProfile'
        if ($lp -and $lp.Value -is [string]) {
            $key = Find-MelProfileKey $store $lp.Value.Trim()
            if ($key) { $store.LastProfile = $key }
        }
        $dm = Get-MelProp $root 'darkMode'
        if ($dm -and $dm.Value -is [bool]) { $store.DarkMode = $dm.Value; $store.DarkModeSet = $true }
        $top = Get-MelProp $root 'alwaysOnTop'
        if ($top -and $top.Value -is [bool]) { $store.AlwaysOnTop = $top.Value }
    } catch {
        $store.Profiles = [ordered]@{ Default = (New-Object MelSettings) }
        $store.LastProfile = 'Default'
        $bad = "$Path.bad"
        try {
            if ([IO.File]::Exists($bad)) { [IO.File]::Delete($bad) }
            [IO.File]::Move($Path, $bad)
            $store.Notice = 'The profiles file was invalid. It was renamed to profiles.json.bad and defaults were loaded.'
        } catch {
            $store.Notice = 'The profiles file was invalid and could not be renamed. Defaults were loaded.'
        }
    }
    $store
}

function Write-MelProfileStore {
    param([string]$Path, $Store)
    $Path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    $profiles = [ordered]@{}
    foreach ($k in $Store.Profiles.Keys) { $profiles[$k] = ConvertTo-MelProfileJson $Store.Profiles[$k] }
    $root = [ordered]@{ version = 1; lastProfile = $Store.LastProfile; darkMode = [bool]$Store.DarkMode; alwaysOnTop = [bool]$Store.AlwaysOnTop; profiles = $profiles }
    $json = ConvertTo-Json -InputObject $root -Depth 6

    $dir = [IO.Path]::GetDirectoryName($Path)
    if (-not [IO.Directory]::Exists($dir)) { [void][IO.Directory]::CreateDirectory($dir) }
    $tmp = "$Path.tmp"
    try {
        [IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding $false))
        if ([IO.File]::Exists($Path)) { [IO.File]::Replace($tmp, $Path, [NullString]::Value) } else { [IO.File]::Move($tmp, $Path) }
    } catch {
        if ([IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) }
        throw
    }
}

function Add-MelProfile {
    param($Store, [string]$Name, $Settings)
    $n = $Name.Trim()
    $err = Test-MelProfileName $n
    if ($err) { return $err }
    if (Find-MelProfileKey $Store $n) { return "A profile named '$n' already exists." }
    $Store.Profiles[$n] = $Settings.Clone()
    return $null
}

function Rename-MelProfile {
    param($Store, [string]$Old, [string]$New)
    $oldKey = Find-MelProfileKey $Store $Old.Trim()
    if (-not $oldKey) { return "No profile named '$Old'." }
    if ($oldKey -ieq 'Default') { return 'The Default profile cannot be renamed.' }
    $n = $New.Trim()
    $err = Test-MelProfileName $n
    if ($err) { return $err }
    $other = Find-MelProfileKey $Store $n
    if ($other -and $other -ine $oldKey) { return "A profile named '$n' already exists." }
    $renamed = [ordered]@{}
    foreach ($k in $Store.Profiles.Keys) {
        if ($k -ceq $oldKey) { $renamed[$n] = $Store.Profiles[$k] } else { $renamed[$k] = $Store.Profiles[$k] }
    }
    $Store.Profiles = $renamed
    if ($Store.LastProfile -ieq $oldKey) { $Store.LastProfile = $n }
    return $null
}

function Remove-MelProfile {
    param($Store, [string]$Name)
    $key = Find-MelProfileKey $Store $Name.Trim()
    if (-not $key) { return "No profile named '$Name'." }
    if ($key -ieq 'Default') { return 'The Default profile cannot be deleted.' }
    $Store.Profiles.Remove($key)
    if ($Store.LastProfile -ieq $key) { $Store.LastProfile = 'Default' }
    return $null
}

$script:TestPassed = 0
$script:TestFailed = 0

function Assert-True($cond, $message) {
    if (-not $cond) { throw "Assertion failed: $message" }
}

function Test($name, [scriptblock]$body) {
    try {
        & $body
        $script:TestPassed++
    } catch {
        $script:TestFailed++
        Write-Host "FAIL: $name -- $($_.Exception.Message)"
    }
}

function New-Valid { New-Object MelSettings }

function New-Fast {
    $s = New-Object MelSettings
    $s.StartTimerSec = 0
    $s
}

function Invoke-FakeRun($settings, $fake) {
    $e = New-Object MelEngine $fake
    $e.Start($settings)
    [void]$e.Join(60000)
    $e
}

function New-Pts($list) {
    $out = New-Object 'MelPoint[]' $list.Count
    for ($i = 0; $i -lt $list.Count; $i++) {
        $p = New-Object MelPoint
        $p.X = $list[$i][0]; $p.Y = $list[$i][1]; $p.DelayMs = $list[$i][2]
        $out[$i] = $p
    }
    ,$out
}

$script:TempDirs = New-Object System.Collections.ArrayList

function New-TempDir {
    $d = Join-Path ([IO.Path]::GetTempPath()) ('MelAutoClicker-test-' + [Guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($d)
    [void]$script:TempDirs.Add($d)
    $d
}

function Remove-TempDirs {
    foreach ($d in $script:TempDirs) {
        if ([IO.Directory]::Exists($d)) { [IO.Directory]::Delete($d, $true) }
    }
    $script:TempDirs.Clear()
}

function Invoke-SelfTest {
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
        $bad = @(@('DelayMs',0),@('DelayMs',3600001),@('HoldMs',-1),@('HoldMs',51),@('JitterPx',51),
                 @('JitterPx',-1),@('StartTimerSec',3601),@('DurationSec',86401),@('MaxClicks',-1),
                 @('Button',3),@('PositionMode',3),@('Movement',2),@('StartStopKey',0x7B),@('RecordKey',0x41))
        foreach ($b in $bad) {
            $s = New-Valid; $s.($b[0]) = $b[1]
            Assert-True (($s.Validate() -join ';') -match $b[0]) "$($b[0])=$($b[1])"
        }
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
    Test 'elapsed shows full duration at duration stop' {
        $s = New-Fast; $s.DelayMs = 100; $s.DurationSec = 1; $f = New-Object MelFakeInput $true
        $e = Invoke-FakeRun $s $f
        Assert-True ($e.StopReason -eq 'duration' -and $e.ElapsedMs -ge 1000) "elapsed $($e.ElapsedMs)"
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
        Start-Sleep -Milliseconds 1500
        $p = [Diagnostics.Process]::GetCurrentProcess(); $before = $p.TotalProcessorTime
        $e = New-Object MelEngine $f; $e.Start($s); [void]$e.Join(5000); $p.Refresh()
        $used = ($p.TotalProcessorTime - $before).TotalMilliseconds
        Assert-True ($used -lt 300) "$used ms CPU in 3 s"
    }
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
    Test 'glide keeps its spacing after a stall' {
        $s = New-Fast; $s.PositionMode = 1; $s.Points = New-Pts @(,@(300,400,0)); $s.Movement = 1; $s.GlideMs = 50
        $s.DelayMs = 100; $s.MaxClicks = 4; $f = New-Object MelFakeInput $true
        $f.StallAfterClick = 2; $f.StallMs = 300
        [void](Invoke-FakeRun $s $f)
        $gap = $f.ClickTimes[2] - $f.ClickTimes[1]
        Assert-True ($gap -ge 349) "glide ran instantly after stall, gap $gap"
        Assert-True ([Math]::Abs($f.ClickTimes[3] - $f.ClickTimes[2] - 100) -lt 1) 'schedule resumes'
    }
    Test 'INPUT struct size matches the platform' {
        $want = if ([IntPtr]::Size -eq 8) { 40 } else { 28 }
        Assert-True ([MelNative]::InputSize -eq $want) "got $([MelNative]::InputSize)"
    }
    $wfName = 'self-test loads no WinForms'
    if ($script:HostPreloadedWinForms) { $wfName += ' (host preloads WinForms, not checked)' }
    Test $wfName {
        if ($script:HostPreloadedWinForms) { return }
        $n = [AppDomain]::CurrentDomain.GetAssemblies() | ForEach-Object { $_.GetName().Name }
        Assert-True ($n -notcontains 'System.Windows.Forms') 'not loaded'
    }
    Test 'core assembly has no WinForms reference' {
        $r = [MelNative].Assembly.GetReferencedAssemblies() | ForEach-Object { $_.Name }
        Assert-True ($r -notcontains 'System.Windows.Forms') 'MelNative references WinForms'
        Assert-True ($null -eq ('MelHotkeyWindow' -as [type])) 'UI type compiled into the self-test'
    }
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
    Test 'saving over an existing file replaces it atomically' {
        $p = Join-Path (New-TempDir) 'profiles.json'
        $st = Read-MelProfileStore -Path $p; Write-MelProfileStore -Path $p -Store $st
        $s = New-Object MelSettings; $s.DelayMs = 321; $st.Profiles['Default'] = $s
        Write-MelProfileStore -Path $p -Store $st
        Assert-True ((Read-MelProfileStore -Path $p).Profiles['Default'].DelayMs -eq 321 -and -not (Test-Path "$p.tmp")) 'replaced, no temp'
    }
    Test 'dark mode flag survives a round-trip, defaults to off' {
        $p = Join-Path (New-TempDir) 'profiles.json'
        $st = Read-MelProfileStore -Path $p; Assert-True (-not $st.DarkMode -and -not $st.DarkModeSet -and -not $st.AlwaysOnTop) 'off by default'
        $st.DarkMode = $true; $st.AlwaysOnTop = $true; Write-MelProfileStore -Path $p -Store $st
        $r = Read-MelProfileStore -Path $p
        Assert-True ($r.DarkMode -and $r.DarkModeSet -and $r.AlwaysOnTop) 'kept'
        Set-Content $p '{"version":1,"darkMode":"yes","profiles":{}}'
        Assert-True (-not (Read-MelProfileStore -Path $p).DarkMode) 'non-bool ignored'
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
    Test 'null and malformed points are dropped, never null' {
        $p = Join-Path (New-TempDir) 'profiles.json'
        Set-Content $p '{"version":1,"profiles":{"A":{"positionMode":2,"points":[null,5,"s",[1],{"x":1},{"x":1,"y":2,"delayMs":"q"},{"x":3,"y":4,"delayMs":7}]},"B":{"points":null},"C":{"points":5}}}'
        $r = Read-MelProfileStore -Path $p; $a = $r.Profiles['A']
        Assert-True ($a.Points.Length -eq 2 -and $null -ne $a.Points[0] -and $null -ne $a.Points[1]) 'two good points'
        Assert-True ($a.Points[0].X -eq 1 -and $a.Points[0].DelayMs -eq 0 -and $a.Points[1].DelayMs -eq 7) 'values'
        Assert-True ($a.Validate().Length -eq 0 -and $r.Profiles['B'].Points.Length -eq 0 -and $r.Profiles['C'].Points.Length -eq 0) 'valid, empty lists'
        Assert-True (-not (Test-Path "$p.bad")) 'file kept'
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
    Test 'rate text' {
        $s = New-Valid; Assert-True ((Format-Rate $s) -eq 'Rate: 10 clicks/s') (Format-Rate $s)
        $s.DelayMs = 2500; Assert-True ((Format-Rate $s) -match '^Rate: 1 click per 2.5 s$') (Format-Rate $s)
        $s.RandomDelay = $true; $s.MinDelayMs = 50; $s.MaxDelayMs = 100
        Assert-True ((Format-Rate $s) -eq 'Rate: 10 to 20 clicks/s') (Format-Rate $s)
    }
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

    Remove-TempDirs
    Write-Host "$script:TestPassed passed, $script:TestFailed failed"
    if ($script:TestFailed -gt 0) { exit 1 }
    exit 0
}

function New-MelShortcut {
    $dir = Split-Path -Parent $PSCommandPath
    $path = Join-Path $dir 'MelAutoClicker.lnk'
    $link = (New-Object -ComObject WScript.Shell).CreateShortcut($path)
    $link.TargetPath = Join-Path $env:WINDIR 'System32\conhost.exe'
    $link.Arguments = '--headless powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File "' + $PSCommandPath + '"'
    $link.WorkingDirectory = $dir
    $link.WindowStyle = 7
    $link.Save()
    Write-Host $path
}

function Add-MelPoint {
    param([MelPoint[]]$Points, [int]$Mode, [int]$X, [int]$Y)
    $list = New-Object System.Collections.ArrayList
    foreach ($p in $Points) {
        $c = New-Object MelPoint
        $c.X = $p.X; $c.Y = $p.Y; $c.DelayMs = $p.DelayMs
        [void]$list.Add($c)
    }
    if ($Mode -eq 2 -or ($Mode -eq 1 -and $list.Count -eq 0)) {
        $n = New-Object MelPoint
        $n.X = $X; $n.Y = $Y
        [void]$list.Add($n)
    } elseif ($Mode -eq 1) {
        $list[0].X = $X; $list[0].Y = $Y
    }
    ,$list.ToArray([MelPoint])
}

$script:FormFields = @(
    @{ N = 'Button';        G = 'Click';  L = 'Button';                   Items = 'Left', 'Right', 'Middle' },
    @{ N = 'IsDouble';      G = 'Click';  L = 'Type';                     Items = 'Single', 'Double'; Bool = $true },
    @{ N = 'HoldMs';        G = 'Click';  L = 'Hold (ms)' },
    @{ N = 'RandomDelay';   G = 'Timing'; L = 'Delay mode';               Items = 'Fixed', 'Random'; Bool = $true },
    @{ N = 'DelayMs';       G = 'Timing'; L = 'Delay (ms)';               Random = $false },
    @{ N = 'MinDelayMs';    G = 'Timing'; L = 'Min delay (ms)';           Random = $true },
    @{ N = 'MaxDelayMs';    G = 'Timing'; L = 'Max delay (ms)';           Random = $true },
    @{ N = 'StartTimerSec'; G = 'Timing'; L = 'Start timer (s)' },
    @{ N = 'DurationSec';   G = 'Timing'; L = 'Duration (s, 0 = no limit)' },
    @{ N = 'MaxClicks';     G = 'Timing'; L = 'Max clicks (0 = no limit)' },
    @{ N = 'PositionMode';  G = 'Position'; L = 'Mode';                   Items = 'Cursor', 'Fixed point', 'Sequence' },
    @{ N = 'Movement';      G = 'Position'; L = 'Movement';               Items = 'Jump', 'Glide'; Pos = 'Point' },
    @{ N = 'GlideMs';       G = 'Position'; L = 'Glide (ms)';             Pos = 'Glide' },
    @{ N = 'JitterPx';      G = 'Position'; L = 'Jitter (px)';            Pos = 'Point' },
    @{ N = 'StopOnManualMove'; G = 'Position'; L = 'Stop on manual mouse move'; Check = $true; Pos = 'Point' },
    @{ N = 'RestoreCursor'; G = 'Position'; L = 'Restore cursor after each click'; Check = $true; Pos = 'Point' }
)

$script:FieldTips = @{
    Button = 'Mouse button to click.'
    IsDouble = 'Single or double click. A double click counts as one click.'
    HoldMs = '0 to 50 ms. Time the button stays down. Must be less than the shortest delay.'
    RandomDelay = 'Fixed: the same delay each time. Random: a new delay between Min and Max for each click.'
    DelayMs = '1 to 3600000 ms from one click to the next.'
    MinDelayMs = '1 to 3600000 ms. Must not exceed Max delay.'
    MaxDelayMs = '1 to 3600000 ms.'
    StartTimerSec = '0 to 3600 s. Countdown before the first click.'
    DurationSec = '0 to 86400 s. 0 means no limit. The clock starts at the first click.'
    MaxClicks = '0 or more. 0 means no limit.'
    PositionMode = 'Cursor: click where the cursor is. Fixed point: click the first point in the list. Sequence: click each point in order, then loop.'
    Movement = 'Jump: move straight to the point. Glide: move smoothly over the Glide time.'
    GlideMs = '0 to 2000 ms. Must be less than the shortest delay minus Hold.'
    JitterPx = '0 to 50 px. Each click lands within this distance of the point on each axis.'
    StopOnManualMove = 'Stop the run if you move the mouse more than 10 px.'
    RestoreCursor = 'Move the cursor back to where it was after each click.'
}

function Format-Rate($s) {
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    $one = {
        param($ms)
        if ($ms -lt 1000) { [string]::Format($inv, '{0:0.##} clicks/s', 1000 / $ms) } else { [string]::Format($inv, '1 click per {0:0.##} s', $ms / 1000) }
    }
    if ($s.RandomDelay -and $s.MinDelayMs -ne $s.MaxDelayMs) {
        if ($s.MaxDelayMs -lt 1000) { return [string]::Format($inv, 'Rate: {0:0.##} to {1:0.##} clicks/s', 1000 / $s.MaxDelayMs, 1000 / $s.MinDelayMs) }
        return 'Rate: ' + (& $one $s.MaxDelayMs) + ' to ' + (& $one $s.MinDelayMs)
    }
    'Rate: ' + (& $one $(if ($s.RandomDelay) { $s.MinDelayMs } else { $s.DelayMs }))
}

function Get-MelSystemDark {
    try {
        (Get-ItemPropertyValue -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -Name AppsUseLightTheme -ErrorAction Stop) -eq 0
    } catch {
        $false
    }
}

$script:HotkeyVks = @(0x70..0x87 | Where-Object { $_ -ne 0x7B })

function Get-KeyName($vk) {
    'F' + ($vk - 0x6F)
}

function Get-MelTheme($dark) {
    $rgb = { param($r, $g, $b) [System.Drawing.Color]::FromArgb($r, $g, $b) }
    if ($dark) {
        return @{
            Back = (& $rgb 32 32 32); Fore = (& $rgb 230 230 230); Field = (& $rgb 48 48 52); Bad = (& $rgb 125 40 40)
            Border = (& $rgb 95 95 100); Header = (& $rgb 58 58 62); Select = (& $rgb 0 95 165); SelectFore = [System.Drawing.Color]::White
        }
    }
    @{
        Back = [System.Drawing.Color]::Empty; Fore = [System.Drawing.Color]::Empty
        Field = [System.Drawing.SystemColors]::Window; Bad = (& $rgb 255 200 200)
        Border = [System.Drawing.SystemColors]::ControlDark; Header = [System.Drawing.SystemColors]::Control
        Select = [System.Drawing.SystemColors]::Highlight; SelectFore = [System.Drawing.SystemColors]::HighlightText
    }
}

function Set-MelTheme($root) {
    if (-not $script:RecreateHandle) {
        $script:RecreateHandle = [System.Windows.Forms.Control].GetMethod('RecreateHandle', [System.Reflection.BindingFlags]'NonPublic, Instance')
    }
    $t = $script:Theme
    $dark = [bool]$script:Store.DarkMode
    $queue = New-Object System.Collections.Queue
    $queue.Enqueue($root)
    while ($queue.Count -gt 0) {
        $c = $queue.Dequeue()
        foreach ($k in $c.Controls) { $queue.Enqueue($k) }
        if ([object]::ReferenceEquals($c, $script:Ui.Button)) { continue }
        if ($c -is [System.Windows.Forms.TextBox]) {
            $c.BorderStyle = if ($dark) { 'FixedSingle' } else { 'Fixed3D' }
            $c.BackColor = $t.Field
            $c.ForeColor = $t.Fore
        } elseif ($c -is [System.Windows.Forms.ComboBox]) {
            $c.FlatStyle = if ($dark) { 'Flat' } else { 'Standard' }
            $c.BackColor = if ($dark) { $t.Field } else { $t.Back }
            $c.ForeColor = $t.Fore
            # A live DropDownList combo keeps its old background until its handle is recreated.
            if ($c.IsHandleCreated) { $script:RecreateHandle.Invoke($c, $null) }
        } elseif ($c -is [System.Windows.Forms.Button]) {
            $c.ForeColor = $t.Fore
            if ($dark) {
                $c.FlatStyle = 'Flat'
                $c.FlatAppearance.BorderColor = $t.Border
                $c.BackColor = $t.Field
            } else {
                $c.FlatStyle = 'Standard'
                $c.BackColor = $t.Back
                $c.UseVisualStyleBackColor = $true
            }
        } elseif ($c -is [System.Windows.Forms.DataGridView]) {
            $c.BackgroundColor = $t.Field
            $c.GridColor = $t.Border
            $c.EnableHeadersVisualStyles = -not $dark
            $c.DefaultCellStyle.BackColor = $t.Field
            $c.DefaultCellStyle.ForeColor = if ($dark) { $t.Fore } else { [System.Drawing.SystemColors]::ControlText }
            $c.DefaultCellStyle.SelectionBackColor = $t.Select
            $c.DefaultCellStyle.SelectionForeColor = $t.SelectFore
            $c.ColumnHeadersDefaultCellStyle.BackColor = $t.Header
            $c.ColumnHeadersDefaultCellStyle.SelectionBackColor = $t.Header
            $c.ColumnHeadersDefaultCellStyle.ForeColor = if ($dark) { $t.Fore } else { [System.Drawing.SystemColors]::WindowText }
        } else {
            $c.BackColor = $t.Back
            $c.ForeColor = $t.Fore
        }
    }
    if ($root.IsHandleCreated) { [MelDark]::SetTitleBar($root.Handle, $dark) }
}

function Set-DarkMode($on) {
    $script:Store.DarkMode = [bool]$on
    $script:Theme = Get-MelTheme $on
    $script:Loading = $true
    try {
        Set-MelTheme $script:Ui.Form
        $script:Ui.Status.ForeColor = $script:Theme.Fore
        $script:Ui.Pos.ForeColor = $script:Theme.Fore
        $script:Shown = @{}
    } finally {
        $script:Loading = $false
    }
    Update-Validation
}

function Set-StatusText($text) {
    if ($script:Ui.Status.Text -ne $text) { $script:Ui.Status.Text = $text }
}

function Format-Elapsed($ms) {
    $sec = [long][Math]::Floor($ms / 1000)
    '{0:00}:{1:00}:{2:00}' -f [Math]::Floor($sec / 3600), [Math]::Floor(($sec % 3600) / 60), ($sec % 60)
}

function Test-FieldRelevant($f) {
    if ($f.ContainsKey('Pos')) {
        if ($script:Ui.Fields['PositionMode'].SelectedIndex -eq 0) { return $false }
        if ($f.Pos -eq 'Glide' -and $script:Ui.Fields['Movement'].SelectedIndex -ne 1) { return $false }
        return $true
    }
    if (-not $f.ContainsKey('Random')) { return $true }
    $script:Ui.Fields['RandomDelay'].SelectedIndex -eq [int]$f.Random
}

function Update-Layout {
    $ui = $script:Ui
    $sig = '{0}|{1}|{2}' -f $ui.Fields['RandomDelay'].SelectedIndex, $ui.Fields['PositionMode'].SelectedIndex, $ui.Fields['Movement'].SelectedIndex
    if ($sig -eq $script:LayoutSig) { return }
    $script:LayoutSig = $sig
    $k = $ui.Button.Height / 32.0
    $ui.Form.SuspendLayout()
    $colY = @{}
    foreach ($g in $ui.Groups) {
        if (-not $colY.ContainsKey($g.X)) { $colY[$g.X] = 78 }
        $ry = 22
        foreach ($r in $g.Rows) {
            $show = Test-FieldRelevant $r.F
            for ($i = 0; $i -lt $r.C.Count; $i++) {
                $r.C[$i].Visible = $show
                if ($show) { $r.C[$i].Top = [int](($ry + $r.Off[$i]) * $k) }
            }
            if ($show) { $ry += $r.H }
        }
        $g.Box.Top = [int]($colY[$g.X] * $k)
        $g.Box.Height = [int](($ry + 10) * $k)
        $colY[$g.X] += $ry + 16
    }
    $y = ($colY.Values | Measure-Object -Maximum).Maximum
    $ui.Inputs.Height = [int]($y * $k)
    $ui.Button.Top = [int](($y + 4) * $k)
    $ui.Form.ClientSize = New-Object System.Drawing.Size($ui.Form.ClientSize.Width, [int](($y + 66) * $k))
    $ui.Form.ResumeLayout()
}

function Update-PosTimer {
    $ui = $script:Ui
    $on = (-not $script:Running) -and $ui.Fields['PositionMode'].SelectedIndex -ne 0 -and $ui.Form.WindowState -ne 'Minimized'
    if ($ui.PosTimer.Enabled -eq $on) { return }
    $ui.PosTimer.Enabled = $on
    if (-not $on) { $ui.Pos.Text = '' }
}

function Set-GridPoints($points) {
    $grid = $script:Ui.Grid
    $was = $script:Loading
    $script:Loading = $true
    $grid.Rows.Clear()
    foreach ($p in $points) {
        $d = if ($p.DelayMs -gt 0) { $p.DelayMs.ToString() } else { '' }
        [void]$grid.Rows.Add($p.X.ToString(), $p.Y.ToString(), $d)
    }
    $script:Loading = $was
}

function Read-GridPoints([switch]$Strict) {
    $grid = $script:Ui.Grid
    $mode = $script:Ui.Fields['PositionMode'].SelectedIndex
    $old = $script:Current.Points
    $list = New-Object System.Collections.ArrayList
    $names = 'X', 'Y', 'Delay'
    foreach ($row in $grid.Rows) {
        $vals = @(0, 0, 0)
        foreach ($i in 0..2) {
            $cell = $row.Cells[$i]
            $cell.Style.BackColor = [System.Drawing.Color]::Empty
            $cell.ErrorText = ''
            $text = "$($cell.Value)".Trim()
            if ($i -eq 2 -and $text -eq '') { continue }
            $v = 0
            if ([int]::TryParse($text, [System.Globalization.NumberStyles]::Integer, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$v)) {
                $vals[$i] = $v
                continue
            }
            $used = $Strict -or ($mode -eq 2) -or ($mode -eq 1 -and $row.Index -eq 0 -and $i -lt 2)
            if ($used) {
                $cell.Style.BackColor = $script:Theme.Bad
                $cell.ErrorText = 'Enter a whole number.'
                $script:ParseErrors += "Points: row $($row.Index + 1) $($names[$i]): enter a whole number"
            } elseif ($row.Index -lt $old.Length) {
                $o = $old[$row.Index]
                $vals[$i] = @($o.X, $o.Y, $o.DelayMs)[$i]
            }
        }
        $pt = New-Object MelPoint
        $pt.X = $vals[0]; $pt.Y = $vals[1]; $pt.DelayMs = $vals[2]
        [void]$list.Add($pt)
    }
    ,$list.ToArray([MelPoint])
}

function Invoke-GridEdit([scriptblock]$Action) {
    $script:Loading = $true
    try { & $Action } finally { $script:Loading = $false }
    Update-Validation
}

function Move-GridRow($step) {
    $grid = $script:Ui.Grid
    [void]$grid.EndEdit()
    if ($grid.SelectedRows.Count -eq 0) { return }
    $i = $grid.SelectedRows[0].Index
    $j = $i + $step
    if ($j -lt 0 -or $j -ge $grid.Rows.Count) { return }
    Invoke-GridEdit {
        foreach ($c in 0..2) {
            $tmp = $grid.Rows[$i].Cells[$c].Value
            $grid.Rows[$i].Cells[$c].Value = $grid.Rows[$j].Cells[$c].Value
            $grid.Rows[$j].Cells[$c].Value = $tmp
        }
        $grid.CurrentCell = $grid.Rows[$j].Cells[0]
    }
}

function Remove-GridRow {
    $grid = $script:Ui.Grid
    [void]$grid.EndEdit()
    if ($grid.SelectedRows.Count -eq 0) { return }
    $i = $grid.SelectedRows[0].Index
    Invoke-GridEdit {
        $grid.Rows.RemoveAt($i)
        if ($grid.Rows.Count -gt 0) {
            $grid.CurrentCell = $grid.Rows[[Math]::Min($i, $grid.Rows.Count - 1)].Cells[0]
        }
    }
}

function Clear-GridRows {
    [void]$script:Ui.Grid.EndEdit()
    Invoke-GridEdit { $script:Ui.Grid.Rows.Clear() }
}

function Add-GridRow {
    [void]$script:Ui.Grid.EndEdit()
    Invoke-GridEdit { [void]$script:Ui.Grid.Rows.Add('0', '0', '') }
}

function Add-RecordedPoint {
    if ($script:Running -or $script:Engine.IsRunning) { return }
    $mode = $script:Ui.Fields['PositionMode'].SelectedIndex
    if ($mode -eq 0) { return }
    $grid = $script:Ui.Grid
    [void]$grid.EndEdit()
    $script:ParseErrors = @()
    $pts = Read-GridPoints -Strict
    if ($script:ParseErrors.Count -gt 0) { Set-StatusText $script:ParseErrors[0]; return }
    $pos = [System.Windows.Forms.Cursor]::Position
    Set-GridPoints (Add-MelPoint -Points $pts -Mode $mode -X $pos.X -Y $pos.Y)
    $grid.CurrentCell = $grid.Rows[$(if ($mode -eq 2) { $grid.Rows.Count - 1 } else { 0 })].Cells[0]
    Update-Validation
}

function Set-FieldBad($name, $msg) {
    if (-not $script:Bad.ContainsKey($name)) { $script:Bad[$name] = $msg }
}

function Sync-FieldErrors {
    foreach ($f in $script:FormFields) {
        $c = $script:Ui.Fields[$f.N]
        if ($c -isnot [System.Windows.Forms.TextBox]) { continue }
        $msg = [string]$script:Bad[$f.N]
        if ($script:Shown[$f.N] -ceq $msg) { continue }
        $script:Shown[$f.N] = $msg
        $c.BackColor = if ($msg) { $script:Theme.Bad } else { $script:Theme.Field }
        $script:Ui.Errors.SetError($c, $msg)
    }
}

function Read-FormSettings {
    $s = $script:Current.Clone()
    $script:ParseErrors = @()
    $script:Bad = @{}
    foreach ($f in $script:FormFields) {
        $c = $script:Ui.Fields[$f.N]
        if ($c -is [System.Windows.Forms.ComboBox]) {
            $i = $c.SelectedIndex
            $s.($f.N) = if ($f.ContainsKey('Bool')) { $i -eq 1 } else { $i }
            continue
        }
        if ($c -is [System.Windows.Forms.CheckBox]) {
            $s.($f.N) = $c.Checked
            continue
        }
        if (-not (Test-FieldRelevant $f)) { continue }
        $v = 0
        if ([int]::TryParse($c.Text.Trim(), [System.Globalization.NumberStyles]::Integer, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$v)) {
            $s.($f.N) = $v
        } else {
            Set-FieldBad $f.N 'Enter a whole number.'
            $script:ParseErrors += "$($f.N): enter a whole number"
        }
    }
    $s.Points = Read-GridPoints
    if ($script:ParseErrors.Count -gt 0) { return $null }
    $s
}

function Update-Validation {
    Update-Layout
    $s = Read-FormSettings
    if ($s) {
        $errs = @($s.Validate())
        foreach ($e in $errs) {
            $name, $msg = $e -split ': ', 2
            $msg = $msg.Substring(0, 1).ToUpper() + $msg.Substring(1) + '.'
            Set-FieldBad $name $msg
            if ($e -match '^Points: point (\d+) delay') {
                $cell = $script:Ui.Grid.Rows[[int]$Matches[1] - 1].Cells[2]
                $cell.Style.BackColor = $script:Theme.Bad
                $cell.ErrorText = $msg
            }
        }
    } else {
        $errs = @($script:ParseErrors)
    }
    Sync-FieldErrors
    $script:Valid = $errs.Count -eq 0
    $rate = if ($script:Valid) { Format-Rate $s } else { '' }
    if ($script:Ui.Rate.Text -ne $rate) { $script:Ui.Rate.Text = $rate }
    if ($script:Valid) { $script:Current = $s }
    $script:Errors = $errs
    if (-not $script:Running) {
        $script:Ui.Button.Enabled = $script:Valid
        $info = (@($script:Notice, $script:HotkeyNote) | Where-Object { $_ }) -join ' '
        $script:IdleText = if ($errs.Count -gt 0) { $errs[0] } elseif ($info) { $info } else { 'Ready' }
        Set-StatusText $script:IdleText
    }
    Set-RunButtonText
    Update-PosTimer
}

function Set-RunButtonText {
    $b = $script:Ui.Button
    $text = '{0} ({1})' -f $(if ($script:Running) { 'Stop' } else { 'Start' }), (Get-KeyName $script:Current.StartStopKey)
    if ($b.Text -ne $text) { $b.Text = $text }
    $color = if ($script:Running) { [System.Drawing.Color]::FromArgb(196, 43, 28) }
        elseif ($b.Enabled) { [System.Drawing.Color]::FromArgb(16, 124, 16) }
        else { [System.Drawing.Color]::FromArgb(128, 128, 128) }
    if ($b.BackColor -ne $color) { $b.BackColor = $color }
}

function Add-Notice($text) {
    $script:Notice = (@($script:Notice, $text) | Where-Object { $_ }) -join ' '
}

function Update-HotkeyNote {
    $notes = @()
    if ($script:KeyFailed['StartStopKey']) {
        $notes += (Get-KeyName $script:Current.StartStopKey) + ' is used by another app. Use the Start button.'
    }
    if ($script:KeyFailed['RecordKey']) {
        $notes += (Get-KeyName $script:Current.RecordKey) + ' is used by another app. Pick another record key or type the coordinates in the list.'
    }
    $script:HotkeyNote = $notes -join ' '
}

function Set-HotkeyPair($ss, $rk, [switch]$Apply) {
    $hk = $script:Hotkeys
    if (-not $hk) { return $true }
    $want = @(
        @{ Id = [MelHotkeyWindow]::StartStopId; N = 'StartStopKey'; New = $ss; Old = $script:Current.StartStopKey },
        @{ Id = [MelHotkeyWindow]::RecordId; N = 'RecordKey'; New = $rk; Old = $script:Current.RecordKey }
    )
    $want = @($want | Where-Object { $_.New -ne $_.Old -or ($Apply -and $script:KeyFailed[$_.N]) })
    foreach ($w in $want) { $hk.Unbind($w.Id) }
    if ($Apply) {
        $all = $true
        foreach ($w in $want) {
            $bound = [bool]$hk.Bind($w.Id, $w.New)
            $script:KeyFailed[$w.N] = -not $bound
            if (-not $bound) { $all = $false }
        }
        return $all
    }
    $ok = $true
    foreach ($w in $want) {
        if (-not $hk.Bind($w.Id, $w.New)) { $ok = $false; break }
    }
    if (-not $ok) {
        foreach ($w in $want) { $hk.Unbind($w.Id) }
        foreach ($w in $want) { [void]$hk.Bind($w.Id, $w.Old) }
        return $false
    }
    foreach ($w in $want) { $script:KeyFailed[$w.N] = $false }
    $true
}

function Select-Hotkey($name) {
    $other = if ($name -eq 'StartStopKey') { 'RecordKey' } else { 'StartStopKey' }
    $combo = $script:Ui.Keys[$name]
    $vk = $script:HotkeyVks[$combo.SelectedIndex]
    $script:Notice = ''
    $err = $null
    if ($vk -eq $script:Current.$other) {
        $err = 'Start/Stop and Record keys must differ.'
    } else {
        $pair = @{ StartStopKey = $script:Current.StartStopKey; RecordKey = $script:Current.RecordKey }
        $pair[$name] = $vk
        if (-not (Set-HotkeyPair $pair.StartStopKey $pair.RecordKey)) { $err = 'Key is in use by another app' }
    }
    if ($err) {
        $script:Notice = $err
        $script:Loading = $true
        $combo.SelectedIndex = [array]::IndexOf($script:HotkeyVks, [int]$script:Current.$name)
        $script:Loading = $false
    } else {
        $script:Current.$name = $vk
    }
    Update-HotkeyNote
    Update-Validation
}

function Write-FormSettings($s) {
    $s = $s.Clone()
    [void](Set-HotkeyPair $s.StartStopKey $s.RecordKey -Apply)
    $script:Current = $s
    Update-HotkeyNote
    $script:Loading = $true
    foreach ($n in 'StartStopKey', 'RecordKey') {
        $script:Ui.Keys[$n].SelectedIndex = [array]::IndexOf($script:HotkeyVks, [int]$s.$n)
    }
    foreach ($f in $script:FormFields) {
        $c = $script:Ui.Fields[$f.N]
        $v = $s.($f.N)
        if ($c -is [System.Windows.Forms.ComboBox]) { $c.SelectedIndex = [int]$v }
        elseif ($c -is [System.Windows.Forms.CheckBox]) { $c.Checked = [bool]$v }
        else { $c.Text = $v.ToString() }
    }
    Set-GridPoints $s.Points
    $script:Loading = $false
    Update-Validation
}

function Set-Running($on) {
    $script:Running = $on
    $script:Ui.Inputs.Enabled = -not $on
    $script:Ui.Timer.Enabled = $on
    $script:Ui.Button.Enabled = $on -or $script:Valid
    Set-RunButtonText
    Update-PosTimer
}

function Sync-Current {
    [void]$script:Ui.Grid.EndEdit()
    Update-Validation
}

function Save-ProfileStore {
    try {
        Write-MelProfileStore -Path $script:ProfilePath -Store $script:Store
    } catch {
        Add-Notice ('Could not save profiles: ' + $_.Exception.Message)
    }
}

function Update-ProfileBar {
    $combo = $script:Ui.Profile
    $was = $script:Loading
    $script:Loading = $true
    $combo.Items.Clear()
    foreach ($k in $script:Store.Profiles.Keys) { [void]$combo.Items.Add($k) }
    $combo.SelectedIndex = $combo.FindStringExact($script:ActiveProfile)
    $script:Loading = $was
    $canEdit = $script:ActiveProfile -ine 'Default'
    $script:Ui.Rename.Enabled = $canEdit
    $script:Ui.Delete.Enabled = $canEdit
}

function Set-ActiveProfile($name) {
    $script:ActiveProfile = $name
    $script:Store.LastProfile = $name
    Update-ProfileBar
}

function New-NameDialog($title, $initial) {
    $d = New-Object System.Windows.Forms.Form
    $d.Text = $title
    $d.Font = $script:Ui.Form.Font
    $d.FormBorderStyle = 'FixedDialog'
    $d.StartPosition = 'CenterParent'
    $d.MaximizeBox = $false
    $d.MinimizeBox = $false
    $d.ShowInTaskbar = $false
    $d.ClientSize = New-Object System.Drawing.Size(300, 84)
    $t = New-Object System.Windows.Forms.TextBox
    $t.Location = New-Object System.Drawing.Point(12, 12)
    $t.Size = New-Object System.Drawing.Size(276, 23)
    $t.MaxLength = $script:MelProfileNameMax
    $t.Text = $initial
    $ok = New-Object System.Windows.Forms.Button
    $ok.Text = 'OK'
    $ok.DialogResult = 'OK'
    $ok.Location = New-Object System.Drawing.Point(132, 48)
    $ok.Size = New-Object System.Drawing.Size(75, 26)
    $cancel = New-Object System.Windows.Forms.Button
    $cancel.Text = 'Cancel'
    $cancel.DialogResult = 'Cancel'
    $cancel.Location = New-Object System.Drawing.Point(213, 48)
    $cancel.Size = New-Object System.Drawing.Size(75, 26)
    $d.Controls.AddRange(@($t, $ok, $cancel))
    $d.AcceptButton = $ok
    $d.CancelButton = $cancel
    $d.Tag = $t
    if ($script:Store.DarkMode) {
        Set-MelTheme $d
        $d.Add_Shown({ [MelDark]::SetTitleBar($this.Handle, $true) })
    }
    $d
}

function Read-ProfileName($title, $initial) {
    $d = New-NameDialog $title $initial
    $script:InDialog = $true
    try {
        if ($d.ShowDialog($script:Ui.Form) -ne [System.Windows.Forms.DialogResult]::OK) { return $null }
        $d.Tag.Text.Trim()
    } finally {
        $script:InDialog = $false
        $d.Dispose()
    }
}

function Copy-CurrentToProfile($key) {
    $script:Store.Profiles[$key] = $script:Current.Clone()
    $script:Store.LastProfile = $key
}

function Invoke-ProfileSave {
    $script:Notice = ''
    Sync-Current
    Copy-CurrentToProfile $script:ActiveProfile
    Save-ProfileStore
    if (-not $script:Notice) { $script:Notice = "Saved profile '$script:ActiveProfile'." }
    Update-Validation
}

function Invoke-ProfileSwitch($name) {
    if ($name -ieq $script:ActiveProfile) { return }
    $script:Notice = ''
    Sync-Current
    Copy-CurrentToProfile $script:ActiveProfile
    Set-ActiveProfile $name
    Save-ProfileStore
    Write-FormSettings $script:Store.Profiles[$name]
}

function Invoke-ProfileSaveAs {
    $name = Read-ProfileName 'Save profile as' ''
    if ($null -eq $name) { return }
    $script:Notice = ''
    Sync-Current
    $err = Add-MelProfile -Store $script:Store -Name $name -Settings $script:Current
    if ($err) {
        $script:Notice = $err
    } else {
        Set-ActiveProfile (Find-MelProfileKey $script:Store $name.Trim())
        Save-ProfileStore
        if (-not $script:Notice) { $script:Notice = "Saved profile '$script:ActiveProfile'." }
    }
    Update-Validation
}

function Invoke-ProfileRename {
    $name = Read-ProfileName 'Rename profile' $script:ActiveProfile
    if ($null -eq $name) { return }
    $script:Notice = ''
    Sync-Current
    $err = Rename-MelProfile -Store $script:Store -Old $script:ActiveProfile -New $name
    if ($err) {
        $script:Notice = $err
    } else {
        $key = Find-MelProfileKey $script:Store $name.Trim()
        Copy-CurrentToProfile $key
        Set-ActiveProfile $key
        Save-ProfileStore
        if (-not $script:Notice) { $script:Notice = "Renamed to '$script:ActiveProfile'." }
    }
    Update-Validation
}

function Invoke-ProfileDelete {
    $gone = $script:ActiveProfile
    $script:InDialog = $true
    try {
        $answer = [System.Windows.Forms.MessageBox]::Show($script:Ui.Form, "Delete profile '$gone'?", 'MelAutoClicker', 'YesNo', 'Question', 'Button2')
    } finally {
        $script:InDialog = $false
    }
    if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    $script:Notice = ''
    $err = Remove-MelProfile -Store $script:Store -Name $gone
    if ($err) {
        $script:Notice = $err
        Update-Validation
        return
    }
    Set-ActiveProfile $script:Store.LastProfile
    Save-ProfileStore
    $first = $script:Notice
    $script:Notice = ''
    Write-FormSettings $script:Store.Profiles[$script:ActiveProfile]
    $script:Notice = (@("Deleted profile '$gone'.", $first, $script:Notice) | Where-Object { $_ }) -join ' '
    Update-Validation
}

function Show-MelBox([string]$text, [string]$icon) {
    Add-Type -AssemblyName System.Windows.Forms
    $owner = New-Object System.Windows.Forms.Form
    try {
        $owner.TopMost = $true
        $owner.ShowInTaskbar = $false
        [void]$owner.Handle
        [void][System.Windows.Forms.MessageBox]::Show($owner, $text, 'MelAutoClicker', 'OK', $icon)
    } finally {
        $owner.Dispose()
    }
}

function Save-OnClose {
    try {
        Sync-Current
        Copy-CurrentToProfile $script:ActiveProfile
        Write-MelProfileStore -Path $script:ProfilePath -Store $script:Store
    } catch {
        Show-MelBox ('Could not save profiles: ' + $_.Exception.Message) 'Warning'
    }
}

function Stop-MelOnFatal {
    try { if ($script:Ui -and $script:Ui.Timer) { $script:Ui.Timer.Stop() } } catch {}
    try { if ($script:Ui -and $script:Ui.PosTimer) { $script:Ui.PosTimer.Stop() } } catch {}
    try { if ($script:Engine) { $script:Engine.Stop() } } catch {}
    try { if ($script:Engine) { [void]$script:Engine.Join(200) } } catch {}
    try { if ($script:Hotkeys) { $script:Hotkeys.ReleaseAll() } } catch {}
}

function Update-Status {
    $e = $script:Engine
    if ($e.IsRunning) {
        if ($e.State -eq [MelState]::Countdown) {
            Set-StatusText "Starting in $($e.CountdownRemainingSec) s"
        } else {
            $clicks = $e.ClickCount
            $text = 'Running  |  clicks {0}  |  {1}' -f $clicks, (Format-Elapsed $e.ElapsedMs)
            $n = $script:Current.Points.Length
            if ($script:Current.PositionMode -eq 2 -and $n -gt 0 -and $clicks -gt 0) {
                $text += '  |  point {0}/{1}' -f (($e.CurrentPointIndex + $n - 1) % $n + 1), $n
            }
            Set-StatusText $text
        }
        return
    }
    Set-Running $false
    $script:IdleText = 'Stopped: {0}  |  clicks {1}  |  {2}' -f $e.StopReason, $e.ClickCount, (Format-Elapsed $e.ElapsedMs)
    Set-StatusText $script:IdleText
}

function Toggle-Run {
    $e = $script:Engine
    if ($e.IsRunning) { $e.Stop(); return }
    [void]$script:Ui.Grid.EndEdit()
    Update-Validation
    if (-not $script:Valid) { Set-StatusText $script:Errors[0]; return }
    $vs = [System.Windows.Forms.SystemInformation]::VirtualScreen
    $errs = $script:Current.ValidateForStart($vs.X, $vs.Y, $vs.Width, $vs.Height)
    if ($errs.Length -gt 0) { Set-StatusText $errs[0]; return }
    Set-Running $true
    $e.Start($script:Current)
}

function New-MelForm {
    $form = New-Object System.Windows.Forms.Form
    $form.SuspendLayout()
    $form.Text = 'MelAutoClicker'
    $form.Font = New-Object System.Drawing.Font('Segoe UI', 9)
    $form.FormBorderStyle = 'FixedSingle'
    $form.MaximizeBox = $false
    $form.AutoScaleDimensions = New-Object System.Drawing.SizeF(96, 96)
    $form.AutoScaleMode = 'Dpi'

    $inputs = New-Object System.Windows.Forms.Panel
    $inputs.Location = New-Object System.Drawing.Point(0, 0)
    $form.Controls.Add($inputs)

    $change = { if (-not $script:Loading) { Update-Validation } }

    $addLabel = {
        param($text, $x, $y, $w)
        $l = New-Object System.Windows.Forms.Label
        $l.Text = $text
        $l.AutoSize = $false
        $l.Location = New-Object System.Drawing.Point($x, $y)
        $l.Size = New-Object System.Drawing.Size($w, 20)
        $inputs.Controls.Add($l)
    }
    & $addLabel 'Profile' 12 15 50
    $profileBox = New-Object System.Windows.Forms.ComboBox
    $profileBox.DropDownStyle = 'DropDownList'
    $profileBox.Location = New-Object System.Drawing.Point(66, 12)
    $profileBox.Size = New-Object System.Drawing.Size(190, 23)
    $profileBox.Add_SelectedIndexChanged({
        if (-not $script:Loading -and $script:Ui.Profile.SelectedIndex -ge 0) { Invoke-ProfileSwitch ([string]$script:Ui.Profile.SelectedItem) }
    })
    $inputs.Controls.Add($profileBox)
    $barButtons = @{}
    $bx = 262
    $barDefs = @(
        @{ T = 'Save'; W = 60; A = { Invoke-ProfileSave } },
        @{ T = 'Save As'; W = 70; A = { Invoke-ProfileSaveAs } },
        @{ T = 'Rename'; W = 70; A = { Invoke-ProfileRename } },
        @{ T = 'Delete'; W = 60; A = { Invoke-ProfileDelete } }
    )
    foreach ($d in $barDefs) {
        $b = New-Object System.Windows.Forms.Button
        $b.Text = $d.T
        $b.Location = New-Object System.Drawing.Point($bx, 11)
        $b.Size = New-Object System.Drawing.Size($d.W, 26)
        $b.Add_Click($d.A)
        $inputs.Controls.Add($b)
        $barButtons[$d.T] = $b
        $bx += $d.W + 4
    }
    $keyBoxes = @{}
    $kx = 12
    foreach ($k in @(@('StartStopKey', 'Start/Stop key', 92), @('RecordKey', 'Record key', 76))) {
        & $addLabel $k[1] $kx 47 $k[2]
        $c =New-Object System.Windows.Forms.ComboBox
        $c.DropDownStyle = 'DropDownList'
        foreach ($vk in $script:HotkeyVks) { [void]$c.Items.Add((Get-KeyName $vk)) }
        $c.Location = New-Object System.Drawing.Point(($kx + $k[2] + 4), 44)
        $c.Size = New-Object System.Drawing.Size(64, 23)
        $keyBoxes[$k[0]] = $c
        $inputs.Controls.Add($c)
        $kx += $k[2] + 4 + 64 + 24
    }
    $darkBox = New-Object System.Windows.Forms.CheckBox
    $darkBox.Text = 'Dark mode'
    $darkBox.Location = New-Object System.Drawing.Point(($kx + 8), 45)
    $darkBox.Size = New-Object System.Drawing.Size(92, 23)
    $darkBox.Add_CheckedChanged({ if (-not $script:Loading) { Set-DarkMode $script:Ui.Dark.Checked } })
    $inputs.Controls.Add($darkBox)
    $topBox = New-Object System.Windows.Forms.CheckBox
    $topBox.Text = 'Always on top'
    $topBox.Location = New-Object System.Drawing.Point(($kx + 104), 45)
    $topBox.Size = New-Object System.Drawing.Size(120, 23)
    $topBox.Add_CheckedChanged({
        $script:Store.AlwaysOnTop = $script:Ui.Top.Checked
        $script:Ui.Form.TopMost = $script:Ui.Top.Checked
    })
    $inputs.Controls.Add($topBox)
    $tips = New-Object System.Windows.Forms.ToolTip
    $tips.AutoPopDelay = 15000
    $tips.SetToolTip($keyBoxes.StartStopKey, 'Starts or stops a run from any app. F1 to F24, except F12.')
    $tips.SetToolTip($keyBoxes.RecordKey, 'Records the cursor position as a point. F1 to F24, except F12.')
    $tips.SetToolTip($darkBox, 'Dark window colours. Saved for all profiles.')
    $tips.SetToolTip($topBox, 'Keep this window above other windows.')
    $errors = New-Object System.Windows.Forms.ErrorProvider
    $errors.BlinkStyle = 'NeverBlink'
    $errors.ContainerControl = $form
    $keyBoxes.StartStopKey.Add_SelectedIndexChanged({ if (-not $script:Loading) { Select-Hotkey 'StartStopKey' } })
    $keyBoxes.RecordKey.Add_SelectedIndexChanged({ if (-not $script:Loading) { Select-Hotkey 'RecordKey' } })

    $fields = @{}
    $groups = @()
    $colY = @{ 12 = 78; 374 = 78 }
    $grid = $null
    $pointButtons = @()
    foreach ($g in ($script:FormFields | ForEach-Object { $_.G } | Select-Object -Unique)) {
        $rows = @($script:FormFields | Where-Object { $_.G -eq $g })
        $isPos = $g -eq 'Position'
        $x = if ($isPos) { 374 } else { 12 }
        $box = New-Object System.Windows.Forms.GroupBox
        $box.Text = $g
        $box.Location = New-Object System.Drawing.Point($x, $colY[$x])
        $box.Size = New-Object System.Drawing.Size($(if ($isPos) { 380 } else { 350 }), (26 + 28 * $rows.Count + 6 + $(if ($isPos) { 146 } else { 0 })))
        $ry = 22
        $grows = @()
        foreach ($f in $rows) {
            $label = New-Object System.Windows.Forms.Label
            $label.Text = $f.L
            $label.AutoSize = $false
            $label.Location = New-Object System.Drawing.Point(12, ($ry + 3))
            $label.Size = New-Object System.Drawing.Size(165, 20)
            if ($f.ContainsKey('Check')) {
                $c = New-Object System.Windows.Forms.CheckBox
                $c.Text = $f.L
                $c.Location = New-Object System.Drawing.Point(12, $ry)
                $c.Size = New-Object System.Drawing.Size(340, 23)
                $c.Add_CheckedChanged($change)
                $box.Controls.Add($c)
                $fields[$f.N] = $c
                $tips.SetToolTip($c, $script:FieldTips[$f.N])
                $grows += @{ F = $f; C = @($c); Off = @(0); H = 28 }
                $ry += 28
                continue
            }
            if ($f.ContainsKey('Items')) {
                $c = New-Object System.Windows.Forms.ComboBox
                $c.DropDownStyle = 'DropDownList'
                [void]$c.Items.AddRange($f.Items)
                $c.Add_SelectedIndexChanged($change)
            } else {
                $c = New-Object System.Windows.Forms.TextBox
                $c.Add_TextChanged($change)
            }
            $c.Location = New-Object System.Drawing.Point(185, $ry)
            $c.Size = New-Object System.Drawing.Size($(if ($isPos) { 170 } else { 150 }), 23)
            $box.Controls.Add($label)
            $box.Controls.Add($c)
            $fields[$f.N] = $c
            $tips.SetToolTip($label, $script:FieldTips[$f.N])
            $tips.SetToolTip($c, $script:FieldTips[$f.N])
            if ($c -is [System.Windows.Forms.TextBox]) {
                $errors.SetIconAlignment($c, 'MiddleLeft')
                $errors.SetIconPadding($c, 2)
            }
            $grows += @{ F = $f; C = @($label, $c); Off = @(3, 0); H = 28 }
            $ry += 28

            if ($f.N -eq 'MaxDelayMs') {
                $rate = New-Object System.Windows.Forms.Label
                $rate.AutoSize = $false
                $rate.Location = New-Object System.Drawing.Point(12, $ry)
                $rate.Size = New-Object System.Drawing.Size(323, 18)
                $rate.TextAlign = 'TopRight'
                $box.Controls.Add($rate)
                $grows += @{ F = @{}; C = @($rate); Off = @(0); H = 22 }
                $ry += 22
            }

            if ($f.N -eq 'PositionMode') {
                $grid = New-Object System.Windows.Forms.DataGridView
                $grid.Location = New-Object System.Drawing.Point(12, $ry)
                $grid.Size = New-Object System.Drawing.Size(356, 112)
                $grid.AllowUserToAddRows = $false
                $grid.AllowUserToDeleteRows = $false
                $grid.AllowUserToResizeRows = $false
                $grid.RowHeadersVisible = $false
                $grid.MultiSelect = $false
                $grid.SelectionMode = 'FullRowSelect'
                $grid.ColumnHeadersHeightSizeMode = 'DisableResizing'
                $grid.AutoSizeColumnsMode = 'Fill'
                $grid.BackgroundColor = [System.Drawing.SystemColors]::Window
                foreach ($h in 'X', 'Y', 'Delay (ms)') {
                    $col = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
                    $col.HeaderText = $h
                    $col.SortMode = 'NotSortable'
                    [void]$grid.Columns.Add($col)
                }
                $grid.Add_CellValueChanged($change)
                $box.Controls.Add($grid)
                $grows += @{ F = @{ Pos = 'Point' }; C = @($grid); Off = @(0); H = 116 }
                $ry += 116

                $bx = 12
                $defs = @(
                    @{ T = 'Add'; W = 66; A = { Add-GridRow } },
                    @{ T = 'Remove'; W = 70; A = { Remove-GridRow } },
                    @{ T = 'Clear'; W = 66; A = { Clear-GridRows } },
                    @{ T = 'Up'; W = 66; A = { Move-GridRow -1 } },
                    @{ T = 'Down'; W = 66; A = { Move-GridRow 1 } }
                )
                foreach ($d in $defs) {
                    $b = New-Object System.Windows.Forms.Button
                    $b.Text = $d.T
                    $b.Location = New-Object System.Drawing.Point($bx, $ry)
                    $b.Size = New-Object System.Drawing.Size($d.W, 26)
                    $b.Add_Click($d.A)
                    $box.Controls.Add($b)
                    $pointButtons += $b
                    $bx += $d.W + 4
                }
                $grows += @{ F = @{ Pos = 'Point' }; C = $pointButtons; Off = @(0, 0, 0, 0, 0); H = 30 }
                $ry += 30
            }
        }
        $inputs.Controls.Add($box)
        $groups += @{ Box = $box; X = $x; Rows = $grows }
        $colY[$x] += $box.Height + 6
    }
    $y = [Math]::Max($colY[12], $colY[374])
    $inputs.Size = New-Object System.Drawing.Size(766, $y)

    $button = New-Object System.Windows.Forms.Button
    $button.Text = 'Start'
    $button.FlatStyle = 'Flat'
    $button.FlatAppearance.BorderSize = 0
    $button.ForeColor = [System.Drawing.Color]::White
    $button.Location = New-Object System.Drawing.Point(12, ($y + 4))
    $button.Size = New-Object System.Drawing.Size(742, 32)
    $button.Add_Click({ Toggle-Run })
    $form.Controls.Add($button)

    $strip = New-Object System.Windows.Forms.StatusStrip
    $strip.SizingGrip = $false
    $status = New-Object System.Windows.Forms.ToolStripStatusLabel
    $status.Spring = $true
    $status.TextAlign = 'MiddleLeft'
    [void]$strip.Items.Add($status)
    $posLabel = New-Object System.Windows.Forms.ToolStripStatusLabel
    [void]$strip.Items.Add($posLabel)
    $form.Controls.Add($strip)

    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 250
    $timer.Add_Tick({ Update-Status })
    $posTimer = New-Object System.Windows.Forms.Timer
    $posTimer.Interval = 100
    $posTimer.Add_Tick({
        $p = [System.Windows.Forms.Cursor]::Position
        $t = 'Cursor {0}, {1}' -f $p.X, $p.Y
        if ($script:Ui.Pos.Text -ne $t) { $script:Ui.Pos.Text = $t }
    })

    $form.ClientSize = New-Object System.Drawing.Size(766, ($y + 4 + 32 + 8 + 22))
    $form.ResumeLayout($false)

    $script:Ui = @{
        Form = $form; Inputs = $inputs; Fields = $fields; Button = $button; Status = $status; Timer = $timer; Grid = $grid; PointButtons = $pointButtons
        Profile = $profileBox; Rename = $barButtons['Rename']; Delete = $barButtons['Delete']; Keys = $keyBoxes; Dark = $darkBox; Top = $topBox
        Groups = $groups; Rate = $rate; Errors = $errors; Pos = $posLabel; PosTimer = $posTimer
    }
    $script:Running = $false
    $script:Loading = $false
    $script:InDialog = $false
    $script:Shown = @{}
    $script:LayoutSig = $null
    $script:Hotkeys = $null
    $script:HotkeyNote = ''
    $script:Notice = ''
    $script:KeyFailed = @{ StartStopKey = $false; RecordKey = $false }
    $script:Store = Read-MelProfileStore -Path $script:ProfilePath
    $script:ActiveProfile = $script:Store.LastProfile
    Update-ProfileBar
    $script:Notice = $script:Store.Notice
    if (-not $script:Store.DarkModeSet) { $script:Store.DarkMode = Get-MelSystemDark }
    $script:Theme = Get-MelTheme $script:Store.DarkMode
    if ($script:Store.DarkMode) {
        $script:Loading = $true
        $darkBox.Checked = $true
        $script:Loading = $false
        Set-MelTheme $form
        $status.ForeColor = $script:Theme.Fore
        $posLabel.ForeColor = $script:Theme.Fore
    }
    if ($script:Store.AlwaysOnTop) { $topBox.Checked = $true }
    Write-FormSettings $script:Store.Profiles[$script:ActiveProfile]

    $form.Add_Shown({
        $hk = New-Object MelHotkeyWindow -ArgumentList $script:Ui.Form.Handle
        $hk.add_Pressed([Action[int]]{
            param($id)
            if ($script:InDialog) { return }
            if ($id -eq [MelHotkeyWindow]::StartStopId) { Toggle-Run }
            elseif ($id -eq [MelHotkeyWindow]::RecordId) { Add-RecordedPoint }
        })
        $script:Hotkeys = $hk
        $script:KeyFailed['StartStopKey'] = -not $hk.Bind([MelHotkeyWindow]::StartStopId, $script:Current.StartStopKey)
        $script:KeyFailed['RecordKey'] = -not $hk.Bind([MelHotkeyWindow]::RecordId, $script:Current.RecordKey)
        Update-HotkeyNote
        Update-Validation
        if ($script:Store.DarkMode) { [MelDark]::SetTitleBar($script:Ui.Form.Handle, $true) }
    })
    $form.Add_Resize({ Update-PosTimer })
    $form.Add_FormClosing({
        $script:Ui.Timer.Stop()
        $script:Ui.PosTimer.Stop()
        $script:Engine.Stop()
        [void]$script:Engine.Join(200)
        Save-OnClose
        if ($script:Hotkeys) { $script:Hotkeys.ReleaseAll(); $script:Hotkeys = $null }
    })
    $form
}

function Add-MelUiType {
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    if ('MelHotkeyWindow' -as [type]) { return }
    $refs = @('System.Windows.Forms')
    if ($PSVersionTable.PSEdition -eq 'Core') { $refs += 'System.Windows.Forms.Primitives', 'System.Runtime', 'System.Threading', 'System.Threading.Thread', 'System.Collections', 'System.Runtime.InteropServices' }
    if ('MelNative' -as [type]) {
        $usings = "using System;`nusing System.Diagnostics;`nusing System.Threading;`nusing System.Runtime.InteropServices;`nusing System.Collections.Generic;`n"
        Add-Type -TypeDefinition ($usings + $script:MelUiSource) -ReferencedAssemblies $refs
    } else {
        Add-Type -TypeDefinition ($script:MelCoreSource + "`n" + $script:MelUiSource) -ReferencedAssemblies $refs
    }
}

try {
    if ($CreateShortcut) { New-MelShortcut; exit 0 }

    if ($SelfTest -or $DryRun) {
        if (-not ('MelNative' -as [type])) { Add-Type -TypeDefinition $script:MelCoreSource }
    }

    if ($SelfTest) {
        Invoke-SelfTest
    } elseif ($DryRun) {
        $s = New-Object MelSettings
        $s.StartTimerSec = 0
        $s.DurationSec = 2
        $e = New-Object MelEngine (New-Object MelFakeInput $false)
        $e.Start($s)
        [void]$e.Join(10000)
        Write-Host "clicks=$($e.ClickCount) reason=$($e.StopReason)"
        exit 0
    } else {
        $created = $false
        $script:Mutex = [System.Threading.Mutex]::new($true, 'Local\MelAutoClicker', [ref]$created)
        if (-not $created) {
            Show-MelBox 'MelAutoClicker is already running.' 'Information'
            exit 0
        }
        Add-MelUiType
        [MelNative]::SetDpiAware()
        [System.Windows.Forms.Application]::EnableVisualStyles()
        [System.Windows.Forms.Application]::SetUnhandledExceptionMode([System.Windows.Forms.UnhandledExceptionMode]::ThrowException)
        $script:ProfilePath = Get-MelProfilePath
        $script:Engine = New-Object MelEngine (New-Object MelNative)
        [System.Windows.Forms.Application]::Run((New-MelForm))
    }
} catch {
    if ($SelfTest -or $DryRun -or $CreateShortcut) {
        [Console]::Error.WriteLine($_.Exception.Message)
        exit 1
    }
    $detail = ($_ | Out-String).Trim()
    if ($detail.Length -gt 1500) { $detail = $detail.Substring(0, 1500) + '...' }
    Stop-MelOnFatal
    try { Show-MelBox $detail 'Error' } catch {}
    exit 1
}
