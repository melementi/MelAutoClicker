param([switch]$DryRun, [switch]$SelfTest, [switch]$UiCheck)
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
            MelPoint p = src[i];
            c.Points[i] = p == null ? new MelPoint() : new MelPoint { X = p.X, Y = p.Y, DelayMs = p.DelayMs };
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
        if (StartStopKey == RecordKey) e.Add("RecordKey: must differ from Start/Stop key");

        int minDelay = 0;
        bool delayValid = true;
        if (RandomDelay)
        {
            bool rangeOk = true;
            if (MinDelayMs < 1 || MinDelayMs > MaxDelay) { e.Add("MinDelayMs: must be 1 to 3600000"); rangeOk = false; }
            if (MaxDelayMs < 1 || MaxDelayMs > MaxDelay) { e.Add("MaxDelayMs: must be 1 to 3600000"); rangeOk = false; }
            if (rangeOk && MinDelayMs > MaxDelayMs) { e.Add("MinDelayMs: must not exceed max delay"); rangeOk = false; }
            delayValid = rangeOk;
            if (rangeOk) minDelay = MinDelayMs;
        }
        else
        {
            if (DelayMs < 1 || DelayMs > MaxDelay) { e.Add("DelayMs: must be 1 to 3600000"); delayValid = false; }
            else minDelay = DelayMs;
        }

        if (PositionMode == 2 && Points != null && Points.Length > 0)
        {
            // The global delay only matters if some point has no delay of its own.
            bool usesGlobal = false, pointValid = false;
            int pointMin = 0;
            for (int i = 0; i < Points.Length; i++)
            {
                int d = Points[i] == null ? 0 : Points[i].DelayMs;
                if (d == 0) { usesGlobal = true; continue; }
                if (d < 1 || d > MaxDelay) e.Add("Points: point " + (i + 1) + " delay must be 1 to 3600000");
                else if (!pointValid || d < pointMin) { pointMin = d; pointValid = true; }
            }
            if (!usesGlobal) { minDelay = pointMin; delayValid = pointValid; }
            else if (pointValid && (!delayValid || pointMin < minDelay)) { minDelay = pointMin; delayValid = true; }
        }

        int totalHold = IsDouble ? HoldMs * 2 : HoldMs;
        if (delayValid && HoldMs >= 0 && HoldMs <= 50 && totalHold >= minDelay)
            e.Add(IsDouble ? "HoldMs: twice hold time must be less than the shortest delay for double click" : "HoldMs: must be less than the shortest delay");

        if (Movement == 1 && PositionMode != 0)
        {
            if (GlideMs < 0 || GlideMs > 2000) e.Add("GlideMs: must be 0 to 2000");
            else if (delayValid && GlideMs > 0 && HoldMs >= 0 && HoldMs <= 50 && GlideMs >= minDelay - totalHold)
                e.Add("GlideMs: must be less than the shortest delay minus hold time");
        }
        return e.ToArray();
    }

    public string[] ValidateForStart(int vx, int vy, int vw, int vh)
    {
        return ValidateForStart(new int[] { vx, vy, vw, vh });
    }

    // screens: flat list of monitor rectangles (x, y, width, height, x, y, width, height, ...).
    // A point is on the desktop when it lies inside at least one of them.
    public string[] ValidateForStart(int[] screens)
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
                    if (p == null || !OnScreen(screens, p.X, p.Y))
                        e.Add("Points: point " + (i + 1) + " is outside the desktop");
                }
            }
        }
        return e.ToArray();
    }

    static bool OnScreen(int[] screens, int x, int y)
    {
        if (screens == null) return false;
        for (int i = 0; i + 3 < screens.Length; i += 4)
        {
            int sx = screens[i], sy = screens[i + 1];
            if (x >= sx && y >= sy && (long)x < (long)sx + screens[i + 2] && (long)y < (long)sy + screens[i + 3]) return true;
        }
        return false;
    }
}

public interface IInput
{
    void BeginRun();
    void EndRun();
    void SignalStop();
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
    long finalElapsedMs;
    bool finalElapsedSet;
    long originBits;
    volatile bool originSet;
    double origin;
    double durationEnd;

    public MelEngine(IInput input)
    {
        this.input = input;
    }

    public bool IsRunning { get { return running; } }
    public bool ThreadAlive { get { Thread t = thread; return t != null && t.IsAlive; } }
    public long ClickCount { get { return Interlocked.Read(ref clickCount); } }
    public long ElapsedMs
    {
        get
        {
            if (!running) return Interlocked.Read(ref finalElapsedMs);
            if (!originSet) return 0;
            double org = BitConverter.Int64BitsToDouble(Interlocked.Read(ref originBits));
            double ms = input.NowMs() - org;
            return ms > 0 ? (long)ms : 0;
        }
    }
    public MelState State { get { return (MelState)state; } }
    public int StateCode { get { return state; } }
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
            Interlocked.Exchange(ref finalElapsedMs, 0);
            finalElapsedSet = false;
            Interlocked.Exchange(ref originBits, 0);
            countdown = cfg.StartTimerSec;
            pointIndex = 0;
            originSet = false;
            durationEnd = double.MaxValue;
            state = (int)(cfg.StartTimerSec > 0 ? MelState.Countdown : MelState.Running);
            running = true;
            Thread t = new Thread(Run);
            t.IsBackground = true;
            t.Name = "MelEngine";
            thread = t;
            try
            {
                t.Start();
            }
            catch
            {
                running = false;
                state = (int)MelState.Idle;
                thread = null;
                throw;
            }
        }
    }

    public void Stop()
    {
        stopFlag = true;
        input.SignalStop();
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
            if (stopFlag) input.SignalStop();
            stopReason = Loop();
        }
        catch (Exception ex)
        {
            stopReason = "error: " + ex.Message;
        }
        finally
        {
            if (!finalElapsedSet && originSet)
            {
                double ms = input.NowMs() - origin;
                Interlocked.Exchange(ref finalElapsedMs, ms > 0 ? (long)ms : 0);
                finalElapsedSet = true;
            }
            try
            {
                input.EndRun();
            }
            catch (Exception ex)
            {
                if (string.IsNullOrEmpty(stopReason) || !stopReason.StartsWith("error:"))
                    stopReason = "error: " + ex.Message;
            }
            state = (int)MelState.Idle;
            running = false;
        }
    }

    string Loop()
    {
        MelSettings s = cfg;
        int mode = s.PositionMode;
        int npts = s.Points == null ? 0 : s.Points.Length;
        if (mode != 0 && npts == 0) return "error: no points configured";

        double countStart = input.NowMs();
        for (int n = s.StartTimerSec; n > 0; n--)
        {
            countdown = n;
            if (!WaitUntil(countStart + (s.StartTimerSec - n + 1) * 1000.0)) return EndReason();
        }
        countdown = 0;
        state = (int)MelState.Running;

        Random rng = new Random();
        int lead = (mode != 0 && s.Movement == 1) ? s.GlideMs : 0;
        bool trackMove = mode != 0 && s.StopOnManualMove;
        bool needPrePos = mode != 0 && (s.StopOnManualMove || s.RestoreCursor || lead > 0);
        int refX = 0, refY = 0, preX = 0, preY = 0;
        if (trackMove) input.GetPos(out refX, out refY);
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
            if (originSet && target >= durationEnd)
            {
                if (!WaitUntil(durationEnd)) return EndReason();
            }

            if (mode != 0)
            {
                if (needPrePos)
                {
                    int cx, cy;
                    input.GetPos(out cx, out cy);
                    if (trackMove && (Math.Abs(cx - refX) > 10 || Math.Abs(cy - refY) > 10)) return "mouse moved";
                    preX = cx;
                    preY = cy;
                }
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
                else
                {
                    int g = Glide(preX, preY, tx, ty, target, lead, trackMove);
                    if (g == 2) return "mouse moved";
                    if (g == 1)
                    {
                        if (s.RestoreCursor) input.MoveTo(preX, preY);
                        return EndReason();
                    }
                }
                if (trackMove) input.GetPos(out refX, out refY);
            }

            if (!originSet)
            {
                origin = target;
                if (s.DurationSec > 0) durationEnd = origin + s.DurationSec * 1000.0;
                Interlocked.Exchange(ref originBits, BitConverter.DoubleToInt64Bits(origin));
                originSet = true;
            }
            input.Click(s.Button, s.IsDouble, s.HoldMs);
            if (mode == 2) pointIndex = (pointIndex + 1) % npts;
            long count = Interlocked.Increment(ref clickCount);
            if (mode != 0 && s.RestoreCursor)
            {
                input.MoveTo(preX, preY);
                if (trackMove) input.GetPos(out refX, out refY);
            }
            if (s.MaxClicks > 0 && count >= s.MaxClicks) return "max clicks";

            target += delay;
            double now = input.NowMs();
            if (now > target - lead) target = now + lead;
        }
    }

    int Glide(int px, int py, int tx, int ty, double target, int lead, bool stopOnManualMove)
    {
        int steps = Math.Max(1, lead / 5);
        double start = target - lead;
        int expectX = px, expectY = py;
        for (int i = 1; i <= steps; i++)
        {
            if (!WaitUntil(start + (double)lead * i / steps)) return 1;
            if (stopOnManualMove)
            {
                int cx, cy;
                input.GetPos(out cx, out cy);
                if (Math.Abs(cx - expectX) > 10 || Math.Abs(cy - expectY) > 10) return 2;
            }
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
            if (stopOnManualMove && i < steps)
            {
                input.GetPos(out expectX, out expectY);
            }
        }
        return 0;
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
                if (originSet)
                {
                    double dur = durationEnd - origin;
                    Interlocked.Exchange(ref finalElapsedMs, dur > 0 ? (long)dur : 0);
                    finalElapsedSet = true;
                }
                return false;
            }
            if (now >= t) return true;
            double remaining = Math.Min(t, durationEnd) - now;
            input.Wait(remaining);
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
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
    static extern IntPtr CreateEventW(IntPtr attrs, bool manualReset, bool initialState, string name);
    [DllImport("kernel32.dll")]
    static extern bool SetEvent(IntPtr handle);
    [DllImport("kernel32.dll")]
    static extern uint WaitForSingleObject(IntPtr handle, uint ms);
    [DllImport("kernel32.dll")]
    static extern uint WaitForMultipleObjects(uint count, IntPtr[] handles, bool waitAll, uint ms);
    [DllImport("kernel32.dll")]
    static extern bool CloseHandle(IntPtr handle);
    [DllImport("kernel32.dll")]
    static extern IntPtr GetCurrentProcess();
    [DllImport("kernel32.dll")]
    static extern bool SetProcessWorkingSetSize(IntPtr proc, IntPtr minSize, IntPtr maxSize);
    [DllImport("winmm.dll")]
    static extern uint timeBeginPeriod(uint ms);
    [DllImport("winmm.dll")]
    static extern uint timeEndPeriod(uint ms);

    readonly Stopwatch watch = Stopwatch.StartNew();
    readonly INPUT[] one = new INPUT[1];
    readonly INPUT[] two = new INPUT[2];
    readonly INPUT[] four = new INPUT[4];
    readonly object stopGate = new object();
    readonly IntPtr[] waitHandles = new IntPtr[2];
    static readonly int inputSize = Marshal.SizeOf(typeof(INPUT));
    IntPtr timer = IntPtr.Zero;
    IntPtr stopEvent = IntPtr.Zero;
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

    public static void TrimWorkingSet()
    {
        try { SetProcessWorkingSetSize(GetCurrentProcess(), (IntPtr)(-1), (IntPtr)(-1)); }
        catch (Exception) { }
    }

    public void BeginRun()
    {
        EndRun();
        timer = CreateWaitableTimerExW(IntPtr.Zero, null, 0x2, 0x1F0003);
        if (timer == IntPtr.Zero) periodActive = timeBeginPeriod(1) == 0;
        IntPtr ev = CreateEventW(IntPtr.Zero, true, false, null);
        lock (stopGate)
        {
            stopEvent = ev;
        }
        waitHandles[0] = timer;
        waitHandles[1] = ev;
    }

    public void SignalStop()
    {
        lock (stopGate)
        {
            if (stopEvent != IntPtr.Zero) SetEvent(stopEvent);
        }
    }

    public void EndRun()
    {
        IntPtr ev;
        lock (stopGate)
        {
            ev = stopEvent;
            stopEvent = IntPtr.Zero;
        }
        if (ev != IntPtr.Zero) CloseHandle(ev);
        waitHandles[0] = IntPtr.Zero;
        waitHandles[1] = IntPtr.Zero;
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
        double clamped = Math.Min(ms, 4000000000.0);
        IntPtr ev = waitHandles[1];
        if (timer != IntPtr.Zero)
        {
            long due = -(long)(clamped * 10000.0);
            if (due == 0) due = -1;
            if (SetWaitableTimer(timer, ref due, 0, IntPtr.Zero, IntPtr.Zero, false))
            {
                uint timeout = (uint)Math.Min(clamped + 1000.0, 4000000000.0);
                if (ev != IntPtr.Zero) WaitForMultipleObjects(2, waitHandles, false, timeout);
                else WaitForSingleObject(timer, timeout);
                return;
            }
        }
        if (ev != IntPtr.Zero)
        {
            WaitForSingleObject(ev, (uint)Math.Ceiling(clamped));
            return;
        }
        Thread.Sleep((int)Math.Min(Math.Ceiling(clamped), (double)int.MaxValue));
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
        if (sent % 2 == 1 && !TryRelease(up))
            throw new InvalidOperationException("Mouse button may be stuck down: SendInput failed to release it.");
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
        if (!SetCursorPos(x, y))
            throw new InvalidOperationException("SetCursorPos was blocked or failed.");
    }

    public void GetPos(out int x, out int y)
    {
        POINT p;
        if (!GetCursorPos(out p))
            throw new InvalidOperationException("GetCursorPos was blocked or failed.");
        x = p.X;
        y = p.Y;
    }
}
'@

$script:MelTestSource = @'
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
    readonly object stopGate = new object();
    ManualResetEvent stopEv;
    int waitCount;

    public int WaitCount { get { return waitCount; } }

    public MelFakeInput(bool virtualTime)
    {
        this.virtualTime = virtualTime;
    }

    public void BeginRun()
    {
        BeginCount++;
        if (!virtualTime)
        {
            lock (stopGate)
            {
                if (stopEv != null) stopEv.Close();
                stopEv = new ManualResetEvent(false);
            }
        }
    }

    public void SignalStop()
    {
        if (!virtualTime)
        {
            lock (stopGate)
            {
                if (stopEv != null) stopEv.Set();
            }
        }
    }

    public void EndRun()
    {
        EndCount++;
        if (!virtualTime)
        {
            lock (stopGate)
            {
                if (stopEv != null)
                {
                    stopEv.Close();
                    stopEv = null;
                }
            }
        }
    }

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
        else
        {
            int d = (int)Math.Min(Math.Ceiling(ms), (double)int.MaxValue);
            if (d <= 0) return;
            ManualResetEvent ev = stopEv;
            if (ev != null) ev.WaitOne(d);
            else Thread.Sleep(d);
        }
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
        Wait((isDouble ? 2 : 1) * holdMs + ClickCostMs);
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
        if (Handle == IntPtr.Zero || id < 1 || id >= keys.Length) return false;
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
        if (id < 1 || id >= keys.Length) return;
        if (Handle != IntPtr.Zero && keys[id] != 0) UnregisterHotKey(Handle, id);
        keys[id] = 0;
    }

    public void ReleaseAll()
    {
        if (Handle != IntPtr.Zero)
        {
            for (int id = 1; id < keys.Length; id++)
            {
                if (keys[id] != 0) UnregisterHotKey(Handle, id);
                keys[id] = 0;
            }
            ReleaseHandle();
        }
        else
        {
            for (int id = 1; id < keys.Length; id++) keys[id] = 0;
        }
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

    // NativeWindow drops WndProc exceptions by default. Route them like a Control does.
    protected override void OnThreadException(Exception e)
    {
        System.Windows.Forms.Application.OnThreadException(e);
    }
}

public static class MelDark
{
    [DllImport("dwmapi.dll")]
    static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int value, int size);

    public static void SetTitleBar(IntPtr hwnd, bool dark)
    {
        if (hwnd == IntPtr.Zero) return;
        int v = dark ? 1 : 0;
        try
        {
            if (DwmSetWindowAttribute(hwnd, 20, ref v, 4) != 0)
                DwmSetWindowAttribute(hwnd, 19, ref v, 4);
        }
        catch (Exception) { }
    }
}

public static class MelPalette
{
    public static readonly System.Drawing.Color Back = System.Drawing.Color.FromArgb(24, 25, 28);
    public static readonly System.Drawing.Color Surface = System.Drawing.Color.FromArgb(34, 36, 40);
    public static readonly System.Drawing.Color Border = System.Drawing.Color.FromArgb(54, 57, 65);
    public static readonly System.Drawing.Color Fore = System.Drawing.Color.FromArgb(241, 243, 245);
    public static readonly System.Drawing.Color Muted = System.Drawing.Color.FromArgb(154, 162, 177);
    public static readonly System.Drawing.Color Disabled = System.Drawing.Color.FromArgb(112, 120, 134);
    public static readonly System.Drawing.Color Field = System.Drawing.Color.FromArgb(26, 28, 32);
    public static readonly System.Drawing.Color FieldBorder = System.Drawing.Color.FromArgb(64, 68, 78);
    public static readonly System.Drawing.Color FieldDisabled = System.Drawing.Color.FromArgb(30, 32, 36);
    public static readonly System.Drawing.Color Focus = System.Drawing.Color.FromArgb(76, 194, 255);
    public static readonly System.Drawing.Color Accent = System.Drawing.Color.FromArgb(59, 130, 246);
    public static readonly System.Drawing.Color Bad = System.Drawing.Color.FromArgb(62, 29, 33);
    public static readonly System.Drawing.Color BadBorder = System.Drawing.Color.FromArgb(248, 113, 113);
    public static readonly System.Drawing.Color Track = System.Drawing.Color.FromArgb(23, 24, 28);
    public static readonly System.Drawing.Color TrackBorder = System.Drawing.Color.FromArgb(50, 53, 60);
    public static readonly System.Drawing.Color SegActive = System.Drawing.Color.FromArgb(33, 56, 84);
    public static readonly System.Drawing.Color SegActiveBorder = System.Drawing.Color.FromArgb(76, 154, 235);
    public static readonly System.Drawing.Color SegActiveFore = System.Drawing.Color.FromArgb(224, 242, 254);
    public static readonly System.Drawing.Color SegHover = System.Drawing.Color.FromArgb(40, 43, 50);
    public static readonly System.Drawing.Color BtnFill = System.Drawing.Color.FromArgb(42, 45, 52);
    public static readonly System.Drawing.Color BtnHover = System.Drawing.Color.FromArgb(52, 56, 64);
    public static readonly System.Drawing.Color BtnPress = System.Drawing.Color.FromArgb(36, 38, 44);
    public static readonly System.Drawing.Color BtnDisabled = System.Drawing.Color.FromArgb(36, 38, 45);
    public static readonly System.Drawing.Color ToggleOnFill = System.Drawing.Color.FromArgb(33, 56, 84);
    public static readonly System.Drawing.Color ToggleOnHover = System.Drawing.Color.FromArgb(40, 68, 102);
    public static readonly System.Drawing.Color ToggleOnBorder = System.Drawing.Color.FromArgb(76, 154, 235);
    public static readonly System.Drawing.Color ToggleOnFore = System.Drawing.Color.FromArgb(224, 242, 254);
    public static readonly System.Drawing.Color StartFill = System.Drawing.Color.FromArgb(22, 163, 74);
    public static readonly System.Drawing.Color StartHover = System.Drawing.Color.FromArgb(21, 128, 61);
    public static readonly System.Drawing.Color StartPress = System.Drawing.Color.FromArgb(22, 101, 52);
    public static readonly System.Drawing.Color StartDisabled = System.Drawing.Color.FromArgb(44, 47, 55);
    public static readonly System.Drawing.Color StopFill = System.Drawing.Color.FromArgb(220, 38, 38);
    public static readonly System.Drawing.Color StopHover = System.Drawing.Color.FromArgb(185, 28, 28);
    public static readonly System.Drawing.Color StopPress = System.Drawing.Color.FromArgb(153, 27, 27);
    public static readonly System.Drawing.Color Header = System.Drawing.Color.FromArgb(40, 42, 48);
    public static readonly System.Drawing.Color Select = System.Drawing.Color.FromArgb(33, 66, 105);
    public static readonly System.Drawing.Color SelectFore = System.Drawing.Color.White;
    public static readonly System.Drawing.Color DotReady = System.Drawing.Color.FromArgb(34, 197, 94);
    public static readonly System.Drawing.Color DotRun = System.Drawing.Color.FromArgb(34, 197, 94);
    public static readonly System.Drawing.Color DotWarn = System.Drawing.Color.FromArgb(251, 191, 36);
    public static readonly System.Drawing.Color DotErr = System.Drawing.Color.FromArgb(248, 113, 113);
    public static readonly System.Drawing.Color DotIdle = System.Drawing.Color.FromArgb(148, 163, 184);

    static readonly Dictionary<int, System.Drawing.SolidBrush> brushes = new Dictionary<int, System.Drawing.SolidBrush>();
    static readonly Dictionary<long, System.Drawing.Pen> pens = new Dictionary<long, System.Drawing.Pen>();
    static System.Drawing.Font fontBase;
    static System.Drawing.Font boldFont;
    static System.Drawing.Font smallFont;
    static System.Drawing.Font badgeFont;

    public static System.Drawing.SolidBrush Brush(System.Drawing.Color c)
    {
        int k = c.ToArgb();
        System.Drawing.SolidBrush b;
        if (!brushes.TryGetValue(k, out b))
        {
            b = new System.Drawing.SolidBrush(c);
            brushes[k] = b;
        }
        return b;
    }

    public static System.Drawing.Pen Pen(System.Drawing.Color c, float width, bool round)
    {
        int w10 = (int)Math.Round(width * 10f);
        long k = ((long)(uint)c.ToArgb() << 20) | ((long)(w10 & 0xFFFF) << 1) | (round ? 1L : 0L);
        System.Drawing.Pen p;
        if (!pens.TryGetValue(k, out p))
        {
            p = new System.Drawing.Pen(c, w10 / 10f);
            if (round)
            {
                p.StartCap = System.Drawing.Drawing2D.LineCap.Round;
                p.EndCap = System.Drawing.Drawing2D.LineCap.Round;
                p.LineJoin = System.Drawing.Drawing2D.LineJoin.Round;
            }
            pens[k] = p;
        }
        return p;
    }

    static void CheckFontBase(System.Drawing.Font f)
    {
        if (object.ReferenceEquals(fontBase, f)) return;
        DisposeFonts();
        fontBase = f;
    }

    public static System.Drawing.Font BoldFont(System.Drawing.Font f)
    {
        CheckFontBase(f);
        if (boldFont == null) boldFont = new System.Drawing.Font(f, System.Drawing.FontStyle.Bold);
        return boldFont;
    }

    public static System.Drawing.Font SmallFont(System.Drawing.Font f)
    {
        CheckFontBase(f);
        if (smallFont == null) smallFont = new System.Drawing.Font(f.FontFamily, Math.Max(7.5f, f.Size - 0.5f), f.Unit);
        return smallFont;
    }

    public static System.Drawing.Font BadgeFont(System.Drawing.Font f)
    {
        CheckFontBase(f);
        if (badgeFont == null) badgeFont = new System.Drawing.Font(f.FontFamily, Math.Max(7.5f, f.Size - 1f), System.Drawing.FontStyle.Bold, f.Unit);
        return badgeFont;
    }

    static void DisposeFonts()
    {
        if (boldFont != null) { boldFont.Dispose(); boldFont = null; }
        if (smallFont != null) { smallFont.Dispose(); smallFont = null; }
        if (badgeFont != null) { badgeFont.Dispose(); badgeFont = null; }
        fontBase = null;
    }

    public static void Dispose()
    {
        foreach (System.Drawing.SolidBrush b in brushes.Values) b.Dispose();
        brushes.Clear();
        foreach (System.Drawing.Pen p in pens.Values) p.Dispose();
        pens.Clear();
        DisposeFonts();
    }
}

public sealed class MelPathCache : IDisposable
{
    System.Drawing.Drawing2D.GraphicsPath path;
    float x, y, w, h, r;

    public System.Drawing.Drawing2D.GraphicsPath Get(float nx, float ny, float nw, float nh, float nr)
    {
        if (path != null && x == nx && y == ny && w == nw && h == nh && r == nr) return path;
        if (path != null) path.Dispose();
        x = nx; y = ny; w = nw; h = nh; r = nr;
        path = MelGfx.RoundedRect(new System.Drawing.RectangleF(nx, ny, nw, nh), nr);
        return path;
    }

    public void Dispose()
    {
        if (path != null) { path.Dispose(); path = null; }
    }
}

public static class MelGfx
{
    [DllImport("user32.dll")]
    static extern bool DestroyIcon(IntPtr hIcon);

    public static System.Drawing.Drawing2D.GraphicsPath RoundedRect(System.Drawing.RectangleF r, float radius)
    {
        System.Drawing.Drawing2D.GraphicsPath p = new System.Drawing.Drawing2D.GraphicsPath();
        if (r.Width <= 0f || r.Height <= 0f) return p;
        float d = Math.Min(radius * 2f, Math.Min(r.Width, r.Height));
        if (d <= 0.5f)
        {
            p.AddRectangle(r);
            return p;
        }
        p.AddArc(r.X, r.Y, d, d, 180, 90);
        p.AddArc(r.Right - d, r.Y, d, d, 270, 90);
        p.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90);
        p.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
        p.CloseFigure();
        return p;
    }

    public static System.Drawing.Icon CreateAppIcon()
    {
        using (System.Drawing.Bitmap bmp = new System.Drawing.Bitmap(32, 32))
        {
            using (System.Drawing.Graphics g = System.Drawing.Graphics.FromImage(bmp))
            {
                g.SmoothingMode = System.Drawing.Drawing2D.SmoothingMode.AntiAlias;
                g.Clear(System.Drawing.Color.Transparent);
                using (System.Drawing.Drawing2D.GraphicsPath bg = RoundedRect(new System.Drawing.RectangleF(1f, 1f, 29f, 29f), 6.5f))
                using (System.Drawing.SolidBrush br = new System.Drawing.SolidBrush(System.Drawing.Color.FromArgb(35, 34, 39)))
                using (System.Drawing.Pen rim = new System.Drawing.Pen(System.Drawing.Color.FromArgb(52, 255, 255, 255), 1f))
                {
                    g.FillPath(br, bg);
                    g.DrawPath(rim, bg);
                }
                using (System.Drawing.Pen ring1 = new System.Drawing.Pen(System.Drawing.Color.FromArgb(190, 82, 214, 240), 1.4f))
                using (System.Drawing.Pen ring2 = new System.Drawing.Pen(System.Drawing.Color.FromArgb(145, 76, 154, 235), 1.3f))
                {
                    g.DrawArc(ring2, 4.5f, 4.5f, 14f, 14f, 115, 260);
                    g.DrawArc(ring1, 7.2f, 7.2f, 8.6f, 8.6f, 115, 260);
                }
                System.Drawing.PointF[] ptr = new System.Drawing.PointF[]
                {
                    new System.Drawing.PointF(11.5f, 10.5f),
                    new System.Drawing.PointF(14.0f, 24.5f),
                    new System.Drawing.PointF(17.5f, 21.0f),
                    new System.Drawing.PointF(21.4f, 25.6f),
                    new System.Drawing.PointF(23.8f, 23.6f),
                    new System.Drawing.PointF(19.8f, 19.0f),
                    new System.Drawing.PointF(24.8f, 17.5f)
                };
                using (System.Drawing.Drawing2D.LinearGradientBrush gb = new System.Drawing.Drawing2D.LinearGradientBrush(
                    new System.Drawing.PointF(11f, 10f), new System.Drawing.PointF(24f, 26f),
                    System.Drawing.Color.FromArgb(88, 250, 228), System.Drawing.Color.FromArgb(46, 128, 255)))
                {
                    g.FillPolygon(gb, ptr);
                }
            }
            IntPtr hIcon = bmp.GetHicon();
            try
            {
                using (System.Drawing.Icon tmp = System.Drawing.Icon.FromHandle(hIcon))
                {
                    return (System.Drawing.Icon)tmp.Clone();
                }
            }
            finally
            {
                DestroyIcon(hIcon);
            }
        }
    }
}

public sealed class MelCardPanel : System.Windows.Forms.Panel
{
    readonly MelPathCache borderPath = new MelPathCache();
    public System.Drawing.Color SurfaceColor;
    public System.Drawing.Color BorderColor;
    public float CornerRadius;

    public MelCardPanel()
    {
        BackColor = MelPalette.Surface;
        SurfaceColor = MelPalette.Surface;
        BorderColor = MelPalette.Border;
        CornerRadius = 8f;
        SetStyle(
            System.Windows.Forms.ControlStyles.UserPaint |
            System.Windows.Forms.ControlStyles.AllPaintingInWmPaint |
            System.Windows.Forms.ControlStyles.OptimizedDoubleBuffer |
            System.Windows.Forms.ControlStyles.ResizeRedraw,
            true);
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing) borderPath.Dispose();
        base.Dispose(disposing);
    }

    protected override void OnPaint(System.Windows.Forms.PaintEventArgs e)
    {
        System.Drawing.Color outer = Parent != null ? Parent.BackColor : BackColor;
        e.Graphics.Clear(outer);
        e.Graphics.SmoothingMode = System.Drawing.Drawing2D.SmoothingMode.AntiAlias;
        float scale = e.Graphics.DpiX / 96f;
        System.Drawing.Drawing2D.GraphicsPath path = borderPath.Get(0.5f, 0.5f, Width - 1.5f, Height - 1.5f, CornerRadius * scale);
        e.Graphics.FillPath(MelPalette.Brush(SurfaceColor), path);
        e.Graphics.DrawPath(MelPalette.Pen(BorderColor, 1f, false), path);
    }
}

public sealed class MelSegmented : System.Windows.Forms.Control
{
    readonly MelPathCache trackPath = new MelPathCache();
    readonly MelPathCache activePath = new MelPathCache();
    readonly MelPathCache hoverPath = new MelPathCache();
    string[] items = new string[0];
    int selectedIndex = 0;
    int hoverIndex = -1;

    public System.Drawing.Color TrackColor;
    public System.Drawing.Color TrackBorderColor;
    public System.Drawing.Color ActiveBackColor;
    public System.Drawing.Color ActiveBorderColor;
    public System.Drawing.Color ActiveForeColor;
    public System.Drawing.Color InactiveForeColor;
    public System.Drawing.Color HoverBackColor;
    public System.Drawing.Color DisabledForeColor;
    public float CornerRadius;

    public event EventHandler SelectedIndexChanged;

    public MelSegmented()
    {
        TrackColor = MelPalette.Track;
        TrackBorderColor = MelPalette.TrackBorder;
        ActiveBackColor = MelPalette.SegActive;
        ActiveBorderColor = MelPalette.SegActiveBorder;
        ActiveForeColor = MelPalette.SegActiveFore;
        InactiveForeColor = MelPalette.Muted;
        HoverBackColor = MelPalette.SegHover;
        DisabledForeColor = MelPalette.Disabled;
        CornerRadius = 6f;
        TabStop = true;
        Cursor = System.Windows.Forms.Cursors.Hand;
        SetStyle(
            System.Windows.Forms.ControlStyles.UserPaint |
            System.Windows.Forms.ControlStyles.AllPaintingInWmPaint |
            System.Windows.Forms.ControlStyles.OptimizedDoubleBuffer |
            System.Windows.Forms.ControlStyles.ResizeRedraw |
            System.Windows.Forms.ControlStyles.Selectable,
            true);
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing)
        {
            trackPath.Dispose();
            activePath.Dispose();
            hoverPath.Dispose();
        }
        base.Dispose(disposing);
    }

    public string[] Items
    {
        get { return items; }
        set
        {
            items = value ?? new string[0];
            if (selectedIndex >= items.Length) selectedIndex = 0;
            Invalidate();
        }
    }

    public int SelectedIndex
    {
        get { return selectedIndex; }
        set
        {
            if (items.Length == 0 || value < 0 || value >= items.Length) return;
            if (selectedIndex == value) return;
            selectedIndex = value;
            Invalidate();
            EventHandler h = SelectedIndexChanged;
            if (h != null) h(this, EventArgs.Empty);
        }
    }

    int HitIndex(int x)
    {
        if (items.Length == 0 || Width <= 0) return -1;
        int idx = (int)Math.Floor((double)x * items.Length / Width);
        if (idx < 0) idx = 0;
        if (idx >= items.Length) idx = items.Length - 1;
        return idx;
    }

    protected override bool IsInputKey(System.Windows.Forms.Keys keyData)
    {
        if (keyData == System.Windows.Forms.Keys.Left || keyData == System.Windows.Forms.Keys.Right) return true;
        return base.IsInputKey(keyData);
    }

    protected override void OnKeyDown(System.Windows.Forms.KeyEventArgs e)
    {
        base.OnKeyDown(e);
        if (!Enabled || items.Length == 0) return;
        if (e.KeyCode == System.Windows.Forms.Keys.Left && selectedIndex > 0)
        {
            SelectedIndex = selectedIndex - 1;
            e.Handled = true;
        }
        else if (e.KeyCode == System.Windows.Forms.Keys.Right && selectedIndex < items.Length - 1)
        {
            SelectedIndex = selectedIndex + 1;
            e.Handled = true;
        }
    }

    protected override void OnMouseMove(System.Windows.Forms.MouseEventArgs e)
    {
        base.OnMouseMove(e);
        if (!Enabled) return;
        int idx = HitIndex(e.X);
        if (idx != hoverIndex) { hoverIndex = idx; Invalidate(); }
    }

    protected override void OnMouseLeave(EventArgs e)
    {
        base.OnMouseLeave(e);
        if (hoverIndex != -1) { hoverIndex = -1; Invalidate(); }
    }

    protected override void OnMouseDown(System.Windows.Forms.MouseEventArgs e)
    {
        base.OnMouseDown(e);
        if (!Enabled || e.Button != System.Windows.Forms.MouseButtons.Left) return;
        Focus();
        int idx = HitIndex(e.X);
        if (idx >= 0) SelectedIndex = idx;
    }

    protected override void OnGotFocus(EventArgs e) { base.OnGotFocus(e); Invalidate(); }
    protected override void OnLostFocus(EventArgs e) { base.OnLostFocus(e); Invalidate(); }
    protected override void OnEnabledChanged(EventArgs e)
    {
        base.OnEnabledChanged(e);
        Cursor = Enabled ? System.Windows.Forms.Cursors.Hand : System.Windows.Forms.Cursors.Default;
        hoverIndex = -1;
        Invalidate();
    }

    protected override void OnPaint(System.Windows.Forms.PaintEventArgs e)
    {
        System.Drawing.Color outer = Parent != null ? Parent.BackColor : BackColor;
        e.Graphics.Clear(outer);
        e.Graphics.SmoothingMode = System.Drawing.Drawing2D.SmoothingMode.AntiAlias;
        float scale = e.Graphics.DpiX / 96f;
        System.Drawing.Drawing2D.GraphicsPath tp = trackPath.Get(0.5f, 0.5f, Width - 1.5f, Height - 1.5f, CornerRadius * scale);
        e.Graphics.FillPath(MelPalette.Brush(TrackColor), tp);
        e.Graphics.DrawPath(MelPalette.Pen(Focused && ShowFocusCues ? ActiveBorderColor : TrackBorderColor, 1f, false), tp);
        if (items.Length == 0) return;

        float pad = 2.5f * scale;
        float innerW = Width - pad * 2f;
        float segW = innerW / items.Length;
        float pillR = Math.Max(3f, (CornerRadius - 1.5f) * scale);
        float segH = Height - pad * 2f;
        System.Windows.Forms.TextFormatFlags flags =
            System.Windows.Forms.TextFormatFlags.HorizontalCenter |
            System.Windows.Forms.TextFormatFlags.VerticalCenter |
            System.Windows.Forms.TextFormatFlags.SingleLine |
            System.Windows.Forms.TextFormatFlags.NoPrefix;

        for (int i = 0; i < items.Length; i++)
        {
            float sx = pad + i * segW;
            float sw = segW - (i < items.Length - 1 ? 1f : 0f);
            bool active = i == selectedIndex;
            if (active)
            {
                System.Drawing.Drawing2D.GraphicsPath pp = activePath.Get(sx, pad, sw, segH, pillR);
                e.Graphics.FillPath(MelPalette.Brush(ActiveBackColor), pp);
                e.Graphics.DrawPath(MelPalette.Pen(ActiveBorderColor, 1f, false), pp);
            }
            else if (Enabled && i == hoverIndex)
            {
                System.Drawing.Drawing2D.GraphicsPath pp = hoverPath.Get(sx, pad, sw, segH, pillR);
                e.Graphics.FillPath(MelPalette.Brush(HoverBackColor), pp);
            }
            System.Drawing.Color fc = !Enabled ? DisabledForeColor : (active ? ActiveForeColor : InactiveForeColor);
            System.Drawing.Rectangle tr = System.Drawing.Rectangle.Round(new System.Drawing.RectangleF(sx, pad, sw, segH));
            System.Drawing.Font tf = active ? MelPalette.BoldFont(Font) : Font;
            System.Windows.Forms.TextRenderer.DrawText(e.Graphics, items[i], tf, tr, fc, flags);
        }
    }
}

public sealed class MelPillButton : System.Windows.Forms.Button
{
    readonly MelPathCache borderPath = new MelPathCache();
    bool hovered;
    bool pressed;

    public float CornerRadius;
    public System.Drawing.Color FillColor;
    public System.Drawing.Color HoverFillColor;
    public System.Drawing.Color PressFillColor;
    public System.Drawing.Color DisabledFillColor;
    public System.Drawing.Color TextColor;
    public System.Drawing.Color DisabledTextColor;
    public System.Drawing.Color BorderColor;
    public bool HasBorder;
    public bool TextAlignLeft;
    public string SecondaryText;
    public System.Drawing.Color SecondaryColor;

    public MelPillButton()
    {
        CornerRadius = 6f;
        FillColor = MelPalette.BtnFill;
        HoverFillColor = MelPalette.BtnHover;
        PressFillColor = MelPalette.BtnPress;
        DisabledFillColor = MelPalette.BtnDisabled;
        TextColor = MelPalette.Fore;
        DisabledTextColor = MelPalette.Disabled;
        BorderColor = MelPalette.Border;
        HasBorder = true;
        SecondaryText = "";
        SecondaryColor = MelPalette.Muted;
        Cursor = System.Windows.Forms.Cursors.Hand;
        SetStyle(
            System.Windows.Forms.ControlStyles.UserPaint |
            System.Windows.Forms.ControlStyles.AllPaintingInWmPaint |
            System.Windows.Forms.ControlStyles.OptimizedDoubleBuffer |
            System.Windows.Forms.ControlStyles.ResizeRedraw,
            true);
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing) borderPath.Dispose();
        base.Dispose(disposing);
    }

    protected override void OnMouseEnter(EventArgs e) { base.OnMouseEnter(e); hovered = true; Invalidate(); }
    protected override void OnMouseLeave(EventArgs e) { base.OnMouseLeave(e); hovered = false; pressed = false; Invalidate(); }
    protected override void OnMouseDown(System.Windows.Forms.MouseEventArgs e)
    {
        base.OnMouseDown(e);
        if (e.Button == System.Windows.Forms.MouseButtons.Left) { pressed = true; Invalidate(); }
    }
    protected override void OnMouseUp(System.Windows.Forms.MouseEventArgs e)
    {
        base.OnMouseUp(e);
        if (pressed) { pressed = false; Invalidate(); }
    }
    protected override void OnEnabledChanged(EventArgs e)
    {
        base.OnEnabledChanged(e);
        Cursor = Enabled ? System.Windows.Forms.Cursors.Hand : System.Windows.Forms.Cursors.Default;
        hovered = false;
        pressed = false;
        Invalidate();
    }

    protected override void OnPaint(System.Windows.Forms.PaintEventArgs e)
    {
        System.Drawing.Color outer = Parent != null ? Parent.BackColor : BackColor;
        e.Graphics.Clear(outer);
        e.Graphics.SmoothingMode = System.Drawing.Drawing2D.SmoothingMode.AntiAlias;
        float scale = e.Graphics.DpiX / 96f;
        System.Drawing.Color fill = !Enabled ? DisabledFillColor : (pressed ? PressFillColor : (hovered ? HoverFillColor : FillColor));
        System.Drawing.Color fore = Enabled ? TextColor : DisabledTextColor;
        System.Drawing.Drawing2D.GraphicsPath path = borderPath.Get(0.5f, 0.5f, Width - 1.5f, Height - 1.5f, CornerRadius * scale);
        e.Graphics.FillPath(MelPalette.Brush(fill), path);
        if (HasBorder || (Focused && ShowFocusCues))
        {
            bool foc = Focused && ShowFocusCues;
            System.Drawing.Color bc = foc ? MelPalette.Focus : BorderColor;
            e.Graphics.DrawPath(MelPalette.Pen(bc, foc ? 1.5f : 1f, false), path);
        }
        int pad = (int)Math.Round(10 * scale);
        if (TextAlignLeft)
        {
            System.Drawing.Rectangle leftR = new System.Drawing.Rectangle(pad, 0, Math.Max(0, Width - pad * 2), Height);
            System.Windows.Forms.TextRenderer.DrawText(e.Graphics, Text, Font, leftR, fore,
                System.Windows.Forms.TextFormatFlags.Left | System.Windows.Forms.TextFormatFlags.VerticalCenter |
                System.Windows.Forms.TextFormatFlags.SingleLine | System.Windows.Forms.TextFormatFlags.NoPrefix);
            if (!string.IsNullOrEmpty(SecondaryText))
            {
                int rightX = pad + System.Windows.Forms.TextRenderer.MeasureText(e.Graphics, Text, Font).Width + (int)Math.Round(6 * scale);
                int rightW = Width - rightX - pad;
                if (rightW > 0)
                {
                    System.Drawing.Rectangle rightR = new System.Drawing.Rectangle(rightX, 0, rightW, Height);
                    System.Windows.Forms.TextRenderer.DrawText(e.Graphics, SecondaryText, MelPalette.SmallFont(Font), rightR, Enabled ? SecondaryColor : DisabledTextColor,
                        System.Windows.Forms.TextFormatFlags.Right | System.Windows.Forms.TextFormatFlags.VerticalCenter |
                        System.Windows.Forms.TextFormatFlags.SingleLine | System.Windows.Forms.TextFormatFlags.EndEllipsis |
                        System.Windows.Forms.TextFormatFlags.NoPrefix);
                }
            }
        }
        else
        {
            System.Drawing.Rectangle r = new System.Drawing.Rectangle(2, 0, Math.Max(0, Width - 4), Height);
            System.Windows.Forms.TextRenderer.DrawText(e.Graphics, Text, Font, r, fore,
                System.Windows.Forms.TextFormatFlags.HorizontalCenter | System.Windows.Forms.TextFormatFlags.VerticalCenter |
                System.Windows.Forms.TextFormatFlags.SingleLine | System.Windows.Forms.TextFormatFlags.NoPrefix);
        }
    }
}

public sealed class MelFieldBox : System.Windows.Forms.Panel
{
    readonly MelPathCache borderPath = new MelPathCache();
    string unit = "";
    public readonly System.Windows.Forms.TextBox Input;
    public bool HasError;
    public float CornerRadius;
    public System.Drawing.Color FillColor;
    public System.Drawing.Color BorderColor;
    public System.Drawing.Color FocusBorderColor;
    public System.Drawing.Color ErrorFillColor;
    public System.Drawing.Color ErrorBorderColor;
    public System.Drawing.Color UnitColor;
    public System.Drawing.Color TextColor;
    public System.Drawing.Color DisabledFillColor;

    public string Unit
    {
        get { return unit; }
        set
        {
            value = value ?? "";
            if (unit == value) return;
            unit = value;
            LayoutInner();
            Invalidate();
        }
    }

    public MelFieldBox()
    {
        BackColor = MelPalette.Surface;
        CornerRadius = 6f;
        FillColor = MelPalette.Field;
        BorderColor = MelPalette.FieldBorder;
        FocusBorderColor = MelPalette.Focus;
        ErrorFillColor = MelPalette.Bad;
        ErrorBorderColor = MelPalette.BadBorder;
        UnitColor = MelPalette.Muted;
        TextColor = MelPalette.Fore;
        DisabledFillColor = MelPalette.FieldDisabled;
        Cursor = System.Windows.Forms.Cursors.IBeam;

        Input = new System.Windows.Forms.TextBox();
        Input.BorderStyle = System.Windows.Forms.BorderStyle.None;
        Input.BackColor = FillColor;
        Input.ForeColor = TextColor;
        Input.GotFocus += delegate { Invalidate(); };
        Input.LostFocus += delegate { Invalidate(); };
        Controls.Add(Input);

        SetStyle(
            System.Windows.Forms.ControlStyles.UserPaint |
            System.Windows.Forms.ControlStyles.AllPaintingInWmPaint |
            System.Windows.Forms.ControlStyles.OptimizedDoubleBuffer |
            System.Windows.Forms.ControlStyles.ResizeRedraw,
            true);
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing) borderPath.Dispose();
        base.Dispose(disposing);
    }

    public void SyncColors()
    {
        System.Drawing.Color bg = !Enabled ? DisabledFillColor : (HasError ? ErrorFillColor : FillColor);
        Input.BackColor = bg;
        Input.ForeColor = TextColor;
        LayoutInner();
        Invalidate();
    }

    void LayoutInner()
    {
        if (Width <= 0 || Height <= 0) return;
        int padL = Math.Max(6, Height / 4);
        int unitW = 0;
        if (!string.IsNullOrEmpty(unit))
        {
            unitW = System.Windows.Forms.TextRenderer.MeasureText(unit, Font).Width + 4;
        }
        int errW = HasError ? (Height - 6) : 0;
        int padR = Math.Max(6, padL) + unitW + errW;
        int ih = Input.PreferredHeight;
        Input.Location = new System.Drawing.Point(padL, Math.Max(2, (Height - ih) / 2));
        Input.Width = Math.Max(16, Width - padL - padR);
    }

    protected override void OnResize(EventArgs e) { base.OnResize(e); LayoutInner(); }
    protected override void OnFontChanged(EventArgs e) { base.OnFontChanged(e); Input.Font = Font; LayoutInner(); }
    protected override void OnEnabledChanged(EventArgs e)
    {
        base.OnEnabledChanged(e);
        Cursor = Enabled ? System.Windows.Forms.Cursors.IBeam : System.Windows.Forms.Cursors.Default;
        SyncColors();
    }
    protected override void OnMouseDown(System.Windows.Forms.MouseEventArgs e)
    {
        base.OnMouseDown(e);
        if (Enabled) Input.Focus();
    }

    protected override void OnPaint(System.Windows.Forms.PaintEventArgs e)
    {
        System.Drawing.Color outer = Parent != null ? Parent.BackColor : BackColor;
        e.Graphics.Clear(outer);
        if (Width <= 1 || Height <= 1) return;
        e.Graphics.SmoothingMode = System.Drawing.Drawing2D.SmoothingMode.AntiAlias;
        float scale = e.Graphics.DpiX / 96f;
        System.Drawing.Color bg = !Enabled ? DisabledFillColor : (HasError ? ErrorFillColor : FillColor);
        System.Drawing.Color bc = HasError ? ErrorBorderColor : (Input.Focused ? FocusBorderColor : BorderColor);
        float bw = (HasError || Input.Focused) ? 1.4f : 1f;
        System.Drawing.Drawing2D.GraphicsPath path = borderPath.Get(0.5f, 0.5f, Width - 1.5f, Height - 1.5f, CornerRadius * scale);
        e.Graphics.FillPath(MelPalette.Brush(bg), path);
        e.Graphics.DrawPath(MelPalette.Pen(bc, bw, false), path);
        int rightX = Width - (int)Math.Round(6 * scale);
        if (HasError)
        {
            int d = (int)Math.Round(14 * scale);
            int ex = rightX - d;
            int ey = (Height - d) / 2;
            e.Graphics.FillEllipse(MelPalette.Brush(ErrorBorderColor), ex, ey, d, d);
            System.Windows.Forms.TextRenderer.DrawText(e.Graphics, "!", MelPalette.BadgeFont(Font), new System.Drawing.Rectangle(ex, ey, d, d),
                System.Drawing.Color.White,
                System.Windows.Forms.TextFormatFlags.HorizontalCenter | System.Windows.Forms.TextFormatFlags.VerticalCenter |
                System.Windows.Forms.TextFormatFlags.SingleLine | System.Windows.Forms.TextFormatFlags.NoPrefix);
            rightX = ex - (int)Math.Round(4 * scale);
        }
        if (!string.IsNullOrEmpty(unit))
        {
            int uw = System.Windows.Forms.TextRenderer.MeasureText(e.Graphics, unit, Font).Width;
            System.Drawing.Rectangle ur = new System.Drawing.Rectangle(Math.Max(0, rightX - uw), 0, uw, Height);
            System.Windows.Forms.TextRenderer.DrawText(e.Graphics, unit, Font, ur, UnitColor,
                System.Windows.Forms.TextFormatFlags.Right | System.Windows.Forms.TextFormatFlags.VerticalCenter |
                System.Windows.Forms.TextFormatFlags.SingleLine | System.Windows.Forms.TextFormatFlags.NoPrefix);
        }
    }
}

public sealed class MelStatusBar : System.Windows.Forms.Control
{
    [StructLayout(LayoutKind.Sequential)]
    struct CURPOINT { public int X; public int Y; }
    [DllImport("user32.dll")]
    static extern bool GetCursorPos(out CURPOINT p);

    public string StatusText;
    public string RightText;
    public System.Drawing.Color DotColor;
    public System.Drawing.Color DividerColor;
    public System.Drawing.Color TextColor;
    public System.Drawing.Color RightTextColor;

    int lastCurX = int.MinValue;
    int lastCurY = int.MinValue;
    int lastRunMode = -1;
    int lastCountdown = -1;
    long lastClicks = -1;
    long lastSec = -1;
    int lastPt = -1;
    int trackMode;
    int trackPoints;

    public MelStatusBar()
    {
        BackColor = MelPalette.Surface;
        StatusText = "Ready";
        RightText = "";
        DotColor = MelPalette.DotReady;
        DividerColor = MelPalette.Border;
        TextColor = MelPalette.Fore;
        RightTextColor = MelPalette.Muted;
        SetStyle(
            System.Windows.Forms.ControlStyles.UserPaint |
            System.Windows.Forms.ControlStyles.AllPaintingInWmPaint |
            System.Windows.Forms.ControlStyles.OptimizedDoubleBuffer |
            System.Windows.Forms.ControlStyles.ResizeRedraw,
            true);
    }

    public void SetState(string text, System.Drawing.Color dot)
    {
        text = text ?? "";
        if (StatusText == text && DotColor == dot) return;
        StatusText = text;
        DotColor = dot;
        Invalidate();
    }

    public void SetRight(string text)
    {
        text = text ?? "";
        if (RightText == text) return;
        RightText = text;
        Invalidate();
    }

    public void PollCursor()
    {
        CURPOINT p;
        if (!GetCursorPos(out p)) return;
        if (p.X == lastCurX && p.Y == lastCurY) return;
        lastCurX = p.X;
        lastCurY = p.Y;
        SetRight("Cursor " + p.X.ToString(System.Globalization.CultureInfo.InvariantCulture) + ", " + p.Y.ToString(System.Globalization.CultureInfo.InvariantCulture));
    }

    public void ClearRight()
    {
        lastCurX = int.MinValue;
        lastCurY = int.MinValue;
        SetRight("");
    }

    public void AttachPosTimer(System.Windows.Forms.Timer t)
    {
        t.Tick += delegate { PollCursor(); };
    }

    public void BeginRunTracking(int mode, int pointCount)
    {
        trackMode = mode;
        trackPoints = pointCount;
        lastRunMode = -1;
        lastCountdown = -1;
        lastClicks = -1;
        lastSec = -1;
        lastPt = -1;
    }

    public void UpdateRunning(bool isCountdown, int cd, long clicks, long elapsedMs, int mode, int pointCount)
    {
        if (isCountdown)
        {
            if (lastRunMode == 0 && lastCountdown == cd) return;
            lastRunMode = 0;
            lastCountdown = cd;
            SetState("Starting in " + cd + " s", MelPalette.DotWarn);
            return;
        }
        long sec = elapsedMs > 0 ? elapsedMs / 1000 : 0;
        int pt = (mode == 2 && pointCount > 0 && clicks > 0) ? (int)((clicks - 1) % pointCount) + 1 : 0;
        if (lastRunMode == 1 && lastClicks == clicks && lastSec == sec && lastPt == pt) return;
        lastRunMode = 1;
        lastClicks = clicks;
        lastSec = sec;
        lastPt = pt;
        string elapsed = string.Format("{0:00}:{1:00}:{2:00}", sec / 3600, (sec % 3600) / 60, sec % 60);
        string text = "Running  \u00B7  " + clicks + (clicks == 1 ? " click" : " clicks") + "  \u00B7  " + elapsed;
        if (pt > 0) text += "  \u00B7  point " + pt + "/" + pointCount;
        SetState(text, MelPalette.DotRun);
    }

    public void AttachRunTimer(System.Windows.Forms.Timer t, object engine, Action onStopped)
    {
        if (engine == null) return;
        Type et = engine.GetType();
        Func<bool> getRunning = (Func<bool>)Delegate.CreateDelegate(typeof(Func<bool>), engine, et.GetProperty("IsRunning").GetGetMethod());
        Func<int> getState = (Func<int>)Delegate.CreateDelegate(typeof(Func<int>), engine, et.GetProperty("StateCode").GetGetMethod());
        Func<int> getCountdown = (Func<int>)Delegate.CreateDelegate(typeof(Func<int>), engine, et.GetProperty("CountdownRemainingSec").GetGetMethod());
        Func<long> getClicks = (Func<long>)Delegate.CreateDelegate(typeof(Func<long>), engine, et.GetProperty("ClickCount").GetGetMethod());
        Func<long> getElapsed = (Func<long>)Delegate.CreateDelegate(typeof(Func<long>), engine, et.GetProperty("ElapsedMs").GetGetMethod());
        t.Tick += delegate
        {
            if (getRunning())
            {
                UpdateRunning(getState() == 1, getCountdown(), getClicks(), getElapsed(), trackMode, trackPoints);
            }
            else if (onStopped != null)
            {
                onStopped();
            }
        };
    }

    protected override void OnPaint(System.Windows.Forms.PaintEventArgs e)
    {
        e.Graphics.Clear(BackColor);
        e.Graphics.SmoothingMode = System.Drawing.Drawing2D.SmoothingMode.AntiAlias;
        float scale = e.Graphics.DpiX / 96f;
        e.Graphics.DrawLine(MelPalette.Pen(DividerColor, 1f, false), 0, 0, Width, 0);
        int pad = (int)Math.Round(14 * scale);
        int dot = (int)Math.Round(7.5f * scale);
        e.Graphics.FillEllipse(MelPalette.Brush(DotColor), pad, (Height - dot) / 2f, dot, dot);
        int rightW = 0;
        if (!string.IsNullOrEmpty(RightText))
        {
            rightW = System.Windows.Forms.TextRenderer.MeasureText(e.Graphics, RightText, Font).Width + pad;
            System.Drawing.Rectangle rr = new System.Drawing.Rectangle(Width - rightW, 1, rightW - pad, Height - 1);
            System.Windows.Forms.TextRenderer.DrawText(e.Graphics, RightText, Font, rr, RightTextColor,
                System.Windows.Forms.TextFormatFlags.Right | System.Windows.Forms.TextFormatFlags.VerticalCenter |
                System.Windows.Forms.TextFormatFlags.SingleLine | System.Windows.Forms.TextFormatFlags.NoPrefix);
        }
        int textX = pad + dot + (int)Math.Round(8 * scale);
        int textW = Math.Max(0, Width - textX - rightW - (int)Math.Round(8 * scale));
        System.Drawing.Rectangle lr = new System.Drawing.Rectangle(textX, 1, textW, Height - 1);
        System.Windows.Forms.TextRenderer.DrawText(e.Graphics, StatusText, Font, lr, TextColor,
            System.Windows.Forms.TextFormatFlags.Left | System.Windows.Forms.TextFormatFlags.VerticalCenter |
            System.Windows.Forms.TextFormatFlags.SingleLine | System.Windows.Forms.TextFormatFlags.EndEllipsis |
            System.Windows.Forms.TextFormatFlags.NoPrefix);
    }
}

public sealed class MelMenuColors : System.Windows.Forms.ProfessionalColorTable
{
    readonly System.Drawing.Color back, border, hover;
    public MelMenuColors(System.Drawing.Color back, System.Drawing.Color border, System.Drawing.Color hover)
    {
        this.back = back;
        this.border = border;
        this.hover = hover;
        UseSystemColors = false;
    }
    public override System.Drawing.Color ToolStripDropDownBackground { get { return back; } }
    public override System.Drawing.Color ImageMarginGradientBegin { get { return back; } }
    public override System.Drawing.Color ImageMarginGradientMiddle { get { return back; } }
    public override System.Drawing.Color ImageMarginGradientEnd { get { return back; } }
    public override System.Drawing.Color MenuBorder { get { return border; } }
    public override System.Drawing.Color MenuItemBorder { get { return hover; } }
    public override System.Drawing.Color MenuItemSelected { get { return hover; } }
    public override System.Drawing.Color SeparatorDark { get { return border; } }
    public override System.Drawing.Color SeparatorLight { get { return back; } }
}

public sealed class MelCheckBox : System.Windows.Forms.CheckBox
{
    readonly MelPathCache boxPath = new MelPathCache();
    readonly System.Drawing.PointF[] checkPts = new System.Drawing.PointF[3];
    bool hovered;
    public System.Drawing.Color BoxFillColor;
    public System.Drawing.Color BoxBorderColor;
    public System.Drawing.Color CheckedFillColor;
    public System.Drawing.Color HoverBorderColor;
    public System.Drawing.Color DisabledColor;

    public MelCheckBox()
    {
        BackColor = MelPalette.Surface;
        ForeColor = MelPalette.Fore;
        BoxFillColor = MelPalette.Field;
        BoxBorderColor = MelPalette.FieldBorder;
        CheckedFillColor = MelPalette.Accent;
        HoverBorderColor = MelPalette.Focus;
        DisabledColor = MelPalette.Disabled;
        Cursor = System.Windows.Forms.Cursors.Hand;
        SetStyle(
            System.Windows.Forms.ControlStyles.UserPaint |
            System.Windows.Forms.ControlStyles.AllPaintingInWmPaint |
            System.Windows.Forms.ControlStyles.OptimizedDoubleBuffer |
            System.Windows.Forms.ControlStyles.ResizeRedraw,
            true);
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing) boxPath.Dispose();
        base.Dispose(disposing);
    }

    protected override void OnMouseEnter(EventArgs e) { base.OnMouseEnter(e); hovered = true; Invalidate(); }
    protected override void OnMouseLeave(EventArgs e) { base.OnMouseLeave(e); hovered = false; Invalidate(); }
    protected override void OnEnabledChanged(EventArgs e)
    {
        base.OnEnabledChanged(e);
        Cursor = Enabled ? System.Windows.Forms.Cursors.Hand : System.Windows.Forms.Cursors.Default;
        hovered = false;
        Invalidate();
    }

    protected override void OnPaint(System.Windows.Forms.PaintEventArgs e)
    {
        System.Drawing.Color bg = Parent != null ? Parent.BackColor : BackColor;
        e.Graphics.Clear(bg);
        e.Graphics.SmoothingMode = System.Drawing.Drawing2D.SmoothingMode.AntiAlias;
        float scale = e.Graphics.DpiX / 96f;
        float sz = 15f * scale;
        float by = (Height - sz) / 2f;
        System.Drawing.Drawing2D.GraphicsPath p = boxPath.Get(0.5f, by, sz, sz, 3.5f * scale);
        if (Checked)
        {
            System.Drawing.Color cf = Enabled ? CheckedFillColor : DisabledColor;
            e.Graphics.FillPath(MelPalette.Brush(cf), p);
            if (Focused && ShowFocusCues)
                e.Graphics.DrawPath(MelPalette.Pen(HoverBorderColor, 1.4f, false), p);
            checkPts[0] = new System.Drawing.PointF(0.5f + sz * 0.24f, by + sz * 0.52f);
            checkPts[1] = new System.Drawing.PointF(0.5f + sz * 0.43f, by + sz * 0.72f);
            checkPts[2] = new System.Drawing.PointF(0.5f + sz * 0.77f, by + sz * 0.30f);
            e.Graphics.DrawLines(MelPalette.Pen(System.Drawing.Color.White, 1.8f * scale, true), checkPts);
        }
        else
        {
            e.Graphics.FillPath(MelPalette.Brush(BoxFillColor), p);
            System.Drawing.Color bc = (hovered && Enabled) || (Focused && ShowFocusCues) ? HoverBorderColor : BoxBorderColor;
            e.Graphics.DrawPath(MelPalette.Pen(bc, 1.1f, false), p);
        }
        int tx = (int)Math.Round(sz + 7f * scale);
        System.Drawing.Rectangle tr = new System.Drawing.Rectangle(tx, 0, Math.Max(0, Width - tx), Height);
        System.Windows.Forms.TextRenderer.DrawText(e.Graphics, Text, Font, tr, Enabled ? ForeColor : DisabledColor,
            System.Windows.Forms.TextFormatFlags.Left | System.Windows.Forms.TextFormatFlags.VerticalCenter |
            System.Windows.Forms.TextFormatFlags.SingleLine | System.Windows.Forms.TextFormatFlags.NoPrefix);
    }
}

public sealed class MelSelect : System.Windows.Forms.Control
{
    readonly MelPathCache borderPath = new MelPathCache();
    readonly System.Drawing.PointF[] chevPts = new System.Drawing.PointF[3];
    public readonly List<string> Items = new List<string>();
    int selectedIndex = -1;
    bool hovered;
    float dpiScale = 1f;
    DateTime lastClose = DateTime.MinValue;
    System.Windows.Forms.ToolStripDropDown popup;

    public float CornerRadius;
    public System.Drawing.Color FillColor;
    public System.Drawing.Color HoverFillColor;
    public System.Drawing.Color BorderColor;
    public System.Drawing.Color FocusBorderColor;
    public System.Drawing.Color TextColor;
    public System.Drawing.Color ChevronColor;
    public System.Drawing.Color DisabledFillColor;
    public System.Drawing.Color DisabledTextColor;
    public System.Drawing.Color PopupBackColor;
    public System.Drawing.Color PopupHoverColor;
    public System.Drawing.Color PopupSelectColor;
    public System.Drawing.Color PopupSelectForeColor;

    public event EventHandler SelectedIndexChanged;

    public MelSelect()
    {
        CornerRadius = 6f;
        FillColor = MelPalette.Field;
        HoverFillColor = MelPalette.BtnHover;
        BorderColor = MelPalette.FieldBorder;
        FocusBorderColor = MelPalette.Focus;
        TextColor = MelPalette.Fore;
        ChevronColor = MelPalette.Muted;
        DisabledFillColor = MelPalette.FieldDisabled;
        DisabledTextColor = MelPalette.Disabled;
        PopupBackColor = MelPalette.Surface;
        PopupHoverColor = MelPalette.BtnHover;
        PopupSelectColor = MelPalette.Select;
        PopupSelectForeColor = MelPalette.SelectFore;
        TabStop = true;
        Cursor = System.Windows.Forms.Cursors.Hand;
        SetStyle(
            System.Windows.Forms.ControlStyles.UserPaint |
            System.Windows.Forms.ControlStyles.AllPaintingInWmPaint |
            System.Windows.Forms.ControlStyles.OptimizedDoubleBuffer |
            System.Windows.Forms.ControlStyles.ResizeRedraw |
            System.Windows.Forms.ControlStyles.Selectable,
            true);
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing)
        {
            if (popup != null) popup.Close();
            borderPath.Dispose();
        }
        base.Dispose(disposing);
    }

    public int SelectedIndex
    {
        get { return selectedIndex; }
        set
        {
            if (value < -1 || value >= Items.Count) return;
            if (selectedIndex == value) return;
            selectedIndex = value;
            Invalidate();
            EventHandler h = SelectedIndexChanged;
            if (h != null) h(this, EventArgs.Empty);
        }
    }

    public string SelectedItem
    {
        get { return (selectedIndex >= 0 && selectedIndex < Items.Count) ? Items[selectedIndex] : null; }
    }

    public int FindStringExact(string s)
    {
        for (int i = 0; i < Items.Count; i++)
        {
            if (string.Equals(Items[i], s, StringComparison.OrdinalIgnoreCase)) return i;
        }
        return -1;
    }

    void OpenPopup()
    {
        if (!Enabled || Items.Count == 0) return;
        if (popup != null) { popup.Close(); return; }
        if ((DateTime.UtcNow - lastClose).TotalMilliseconds < 180) return;
        float scale = dpiScale > 0f ? dpiScale : 1f;
        int rowH = (int)Math.Round(24 * scale);
        int visible = Math.Min(Items.Count, 8);
        int listH = visible * rowH + 2;

        System.Windows.Forms.ListBox lb = new System.Windows.Forms.ListBox();
        lb.BorderStyle = System.Windows.Forms.BorderStyle.None;
        lb.Font = Font;
        lb.BackColor = PopupBackColor;
        lb.ForeColor = TextColor;
        lb.DrawMode = System.Windows.Forms.DrawMode.OwnerDrawFixed;
        lb.ItemHeight = rowH;
        lb.IntegralHeight = false;
        lb.Size = new System.Drawing.Size(Math.Max(Width - 2, (int)Math.Round(80 * scale)), listH);
        foreach (string it in Items) lb.Items.Add(it);
        if (selectedIndex >= 0 && selectedIndex < lb.Items.Count) lb.SelectedIndex = selectedIndex;

        int hoverRow = -1;
        MelSelect self = this;
        lb.DrawItem += delegate(object sender, System.Windows.Forms.DrawItemEventArgs de)
        {
            if (de.Index < 0 || de.Index >= lb.Items.Count) return;
            bool sel = de.Index == lb.SelectedIndex;
            bool hov = de.Index == hoverRow;
            System.Drawing.Color bg = sel ? self.PopupSelectColor : (hov ? self.PopupHoverColor : self.PopupBackColor);
            System.Drawing.Color fg = sel ? self.PopupSelectForeColor : self.TextColor;
            de.Graphics.FillRectangle(MelPalette.Brush(bg), de.Bounds);
            int p = (int)Math.Round(8 * scale);
            System.Drawing.Rectangle tr = new System.Drawing.Rectangle(de.Bounds.X + p, de.Bounds.Y, Math.Max(0, de.Bounds.Width - p * 2), de.Bounds.Height);
            System.Windows.Forms.TextRenderer.DrawText(de.Graphics, lb.Items[de.Index].ToString(), lb.Font, tr, fg,
                System.Windows.Forms.TextFormatFlags.Left | System.Windows.Forms.TextFormatFlags.VerticalCenter |
                System.Windows.Forms.TextFormatFlags.SingleLine | System.Windows.Forms.TextFormatFlags.EndEllipsis |
                System.Windows.Forms.TextFormatFlags.NoPrefix);
        };
        lb.MouseMove += delegate(object sender, System.Windows.Forms.MouseEventArgs me)
        {
            int idx = lb.IndexFromPoint(me.Location);
            if (idx != hoverRow)
            {
                int prev = hoverRow;
                hoverRow = idx;
                if (prev >= 0 && prev < lb.Items.Count) lb.Invalidate(lb.GetItemRectangle(prev));
                if (idx >= 0 && idx < lb.Items.Count) lb.Invalidate(lb.GetItemRectangle(idx));
            }
        };
        lb.MouseLeave += delegate
        {
            if (hoverRow != -1)
            {
                int prev = hoverRow;
                hoverRow = -1;
                if (prev >= 0 && prev < lb.Items.Count) lb.Invalidate(lb.GetItemRectangle(prev));
            }
        };

        System.Windows.Forms.ToolStripDropDown dd = new System.Windows.Forms.ToolStripDropDown();
        dd.Padding = new System.Windows.Forms.Padding(1);
        dd.BackColor = BorderColor;
        dd.DropShadowEnabled = true;
        System.Windows.Forms.ToolStripControlHost host = new System.Windows.Forms.ToolStripControlHost(lb);
        host.Margin = System.Windows.Forms.Padding.Empty;
        host.Padding = System.Windows.Forms.Padding.Empty;
        host.AutoSize = false;
        host.Size = lb.Size;
        dd.Items.Add(host);

        lb.MouseUp += delegate(object sender, System.Windows.Forms.MouseEventArgs me)
        {
            if (me.Button != System.Windows.Forms.MouseButtons.Left || !self.Enabled) return;
            if (!lb.ClientRectangle.Contains(me.Location)) return;
            int idx = lb.IndexFromPoint(me.Location);
            if (idx >= 0 && idx < self.Items.Count)
            {
                dd.Close();
                self.SelectedIndex = idx;
            }
        };
        lb.KeyDown += delegate(object sender, System.Windows.Forms.KeyEventArgs ke)
        {
            if (ke.KeyCode == System.Windows.Forms.Keys.Enter && lb.SelectedIndex >= 0)
            {
                int idx = lb.SelectedIndex;
                dd.Close();
                if (self.Enabled) self.SelectedIndex = idx;
                ke.Handled = true;
            }
            else if (ke.KeyCode == System.Windows.Forms.Keys.Escape)
            {
                dd.Close();
                ke.Handled = true;
            }
        };
        dd.Closed += delegate
        {
            if (object.ReferenceEquals(self.popup, dd)) self.popup = null;
            self.lastClose = DateTime.UtcNow;
            if (!self.IsDisposed && self.IsHandleCreated)
            {
                self.BeginInvoke((System.Windows.Forms.MethodInvoker)delegate
                {
                    host.Dispose();
                    lb.Dispose();
                    dd.Dispose();
                });
            }
            else
            {
                host.Dispose();
                lb.Dispose();
                dd.Dispose();
            }
        };
        popup = dd;
        dd.Show(this, 0, Height + 2);
        lb.Focus();
    }

    protected override bool IsInputKey(System.Windows.Forms.Keys keyData)
    {
        if (keyData == System.Windows.Forms.Keys.Up || keyData == System.Windows.Forms.Keys.Down) return true;
        return base.IsInputKey(keyData);
    }

    protected override void OnKeyDown(System.Windows.Forms.KeyEventArgs e)
    {
        base.OnKeyDown(e);
        if (!Enabled || Items.Count == 0) return;
        if (e.KeyCode == System.Windows.Forms.Keys.Up && selectedIndex > 0)
        {
            SelectedIndex = selectedIndex - 1;
            e.Handled = true;
        }
        else if (e.KeyCode == System.Windows.Forms.Keys.Down && selectedIndex < Items.Count - 1)
        {
            SelectedIndex = selectedIndex + 1;
            e.Handled = true;
        }
        else if (e.KeyCode == System.Windows.Forms.Keys.Space || e.KeyCode == System.Windows.Forms.Keys.Enter)
        {
            OpenPopup();
            e.Handled = true;
        }
    }

    protected override void OnMouseEnter(EventArgs e) { base.OnMouseEnter(e); hovered = true; Invalidate(); }
    protected override void OnMouseLeave(EventArgs e) { base.OnMouseLeave(e); hovered = false; Invalidate(); }
    protected override void OnGotFocus(EventArgs e) { base.OnGotFocus(e); Invalidate(); }
    protected override void OnLostFocus(EventArgs e) { base.OnLostFocus(e); Invalidate(); }
    protected override void OnEnabledChanged(EventArgs e)
    {
        base.OnEnabledChanged(e);
        Cursor = Enabled ? System.Windows.Forms.Cursors.Hand : System.Windows.Forms.Cursors.Default;
        hovered = false;
        if (!Enabled && popup != null) popup.Close();
        Invalidate();
    }
    protected override void OnMouseDown(System.Windows.Forms.MouseEventArgs e)
    {
        base.OnMouseDown(e);
        if (!Enabled || e.Button != System.Windows.Forms.MouseButtons.Left) return;
        Focus();
        OpenPopup();
    }

    protected override void OnPaint(System.Windows.Forms.PaintEventArgs e)
    {
        System.Drawing.Color outer = Parent != null ? Parent.BackColor : BackColor;
        e.Graphics.Clear(outer);
        e.Graphics.SmoothingMode = System.Drawing.Drawing2D.SmoothingMode.AntiAlias;
        float scale = e.Graphics.DpiX / 96f;
        dpiScale = scale;
        System.Drawing.Color bg = !Enabled ? DisabledFillColor : (hovered ? HoverFillColor : FillColor);
        System.Drawing.Color bc = (Focused && ShowFocusCues) ? FocusBorderColor : BorderColor;
        System.Drawing.Drawing2D.GraphicsPath path = borderPath.Get(0.5f, 0.5f, Width - 1.5f, Height - 1.5f, CornerRadius * scale);
        e.Graphics.FillPath(MelPalette.Brush(bg), path);
        e.Graphics.DrawPath(MelPalette.Pen(bc, (Focused && ShowFocusCues) ? 1.4f : 1f, false), path);
        int padL = (int)Math.Round(9 * scale);
        int chevSpace = (int)Math.Round(22 * scale);
        string text = SelectedItem ?? "";
        System.Drawing.Rectangle tr = new System.Drawing.Rectangle(padL, 0, Math.Max(0, Width - padL - chevSpace), Height);
        System.Windows.Forms.TextRenderer.DrawText(e.Graphics, text, Font, tr, Enabled ? TextColor : DisabledTextColor,
            System.Windows.Forms.TextFormatFlags.Left | System.Windows.Forms.TextFormatFlags.VerticalCenter |
            System.Windows.Forms.TextFormatFlags.SingleLine | System.Windows.Forms.TextFormatFlags.EndEllipsis |
            System.Windows.Forms.TextFormatFlags.NoPrefix);
        float cx = Width - 12f * scale;
        float cy = Height / 2f;
        float cw = 3.5f * scale;
        float ch = 2f * scale;
        chevPts[0] = new System.Drawing.PointF(cx - cw, cy - ch);
        chevPts[1] = new System.Drawing.PointF(cx, cy + ch);
        chevPts[2] = new System.Drawing.PointF(cx + cw, cy - ch);
        e.Graphics.DrawLines(MelPalette.Pen(Enabled ? ChevronColor : DisabledTextColor, 1.4f * scale, true), chevPts);
    }
}
'@

$script:MelProfileNameMax = 40
$script:MelFieldOrder = 'Button','IsDouble','HoldMs','RandomDelay','DelayMs','MinDelayMs','MaxDelayMs',
    'StartTimerSec','DurationSec','MaxClicks','PositionMode','Movement','GlideMs','JitterPx',
    'StopOnManualMove','RestoreCursor','StartStopKey','RecordKey'
$script:MelBoolFields = 'IsDouble','RandomDelay','StopOnManualMove','RestoreCursor'

function Get-MelProfilePath {
    $base = if ($env:APPDATA) { $env:APPDATA } else { [Environment]::GetFolderPath('ApplicationData') }
    Join-Path $base 'MelAutoClicker\profiles.json'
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
    $o['points'] = @(foreach ($p in $settings.Points) {
        if ($null -ne $p) { [ordered]@{ x = $p.X; y = $p.Y; delayMs = $p.DelayMs } }
    })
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
    if ([string]::IsNullOrEmpty($name)) { return 'Profile name must not be empty.' }
    if ($name.Length -gt $script:MelProfileNameMax) { return "Profile name must be at most $script:MelProfileNameMax characters." }
}

function Find-MelProfileKey($store, $name) {
    foreach ($k in $store.Profiles.get_Keys()) { if ($k -ieq $name) { return $k } }
}

function Read-MelProfileStore {
    param([string]$Path)
    $Path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    $store = @{ Profiles = [ordered]@{}; LastProfile = 'Default'; Notice = ''; AlwaysOnTop = $false; ReadOnly = $false }
    $store.Profiles['Default'] = New-Object MelSettings
    try {
        $text = [IO.File]::ReadAllText($Path)
    } catch {
        $ex = $_.Exception
        if ($ex -is [System.Management.Automation.MethodInvocationException] -and $ex.InnerException) { $ex = $ex.InnerException }
        if ($ex -is [IO.FileNotFoundException] -or $ex -is [IO.DirectoryNotFoundException]) { return $store }
        $store.ReadOnly = $true
        $store.Notice = 'The profiles file could not be read: ' + $_.Exception.Message + ' Defaults were loaded, and profiles will not be saved until the app is restarted.'
        return $store
    }

    try {
        $root = ConvertFrom-Json -InputObject $text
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
                foreach ($k in $profiles.get_Keys()) { if ($k -ieq $name) { $dup = $true; break } }
                if ($dup) { continue }
                $profiles[$name] = ConvertFrom-MelProfileJson $prop.Value
            }
        }
        if (-not $profiles.Contains('Default')) {
            $withDefault = [ordered]@{ Default = (New-Object MelSettings) }
            foreach ($k in $profiles.get_Keys()) { $withDefault[$k] = $profiles[$k] }
            $profiles = $withDefault
        }
        $store.Profiles = $profiles
        $lp = Get-MelProp $root 'lastProfile'
        if ($lp -and $lp.Value -is [string]) {
            $key = Find-MelProfileKey $store $lp.Value.Trim()
            if ($key) { $store.LastProfile = $key }
        }
        $top = Get-MelProp $root 'alwaysOnTop'
        if ($top -and $top.Value -is [bool]) { $store.AlwaysOnTop = $top.Value }
    } catch {
        $store.Profiles = [ordered]@{ Default = (New-Object MelSettings) }
        $store.LastProfile = 'Default'
        $bad = "$Path.bad"
        $stamp = [DateTime]::Now.ToString('yyyyMMddHHmmss')
        $n = 0
        while ([IO.File]::Exists($bad)) { $n++; $bad = "$Path.$stamp" + $(if ($n -gt 1) { "-$n" }) + '.bad' }
        try {
            [IO.File]::Move($Path, $bad)
            $store.Notice = 'The profiles file was invalid. It was renamed to ' + [IO.Path]::GetFileName($bad) + ' and defaults were loaded.'
        } catch {
            $store.Notice = 'The profiles file was invalid and could not be renamed. Defaults were loaded.'
        }
    }
    $store
}

function Write-MelProfileStore {
    param([string]$Path, $Store)
    $Path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    if ($Store.ReadOnly) { throw 'the profiles file could not be read when the app started, so it was not overwritten.' }
    $profiles = [ordered]@{}
    foreach ($k in $Store.Profiles.get_Keys()) { $profiles[$k] = ConvertTo-MelProfileJson $Store.Profiles[$k] }
    $root = [ordered]@{ version = 1; lastProfile = $Store.LastProfile; alwaysOnTop = [bool]$Store.AlwaysOnTop; profiles = $profiles }
    $json = ConvertTo-Json -InputObject $root -Depth 6

    $dir = [IO.Path]::GetDirectoryName($Path)
    if (-not [IO.Directory]::Exists($dir)) { [void][IO.Directory]::CreateDirectory($dir) }
    $tmp = "$Path.tmp"
    try {
        [IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding $false))
        if ([IO.File]::Exists($Path)) { [IO.File]::Replace($tmp, $Path, [NullString]::Value) } else { [IO.File]::Move($tmp, $Path) }
    } catch {
        try { if ([IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) } } catch {}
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
    foreach ($k in $Store.Profiles.get_Keys()) {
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
        $s = New-Valid; $s.PositionMode = 2; $s.Movement = 1; $s.DelayMs = 100; $s.GlideMs = 500
        $s.Points = New-Pts @(@(1,1,2000),@(2,2,2000))
        Assert-True ($s.Validate().Length -eq 0) ('unused global delay does not limit glide: ' + ($s.Validate() -join '; '))
        $s.Points[1].DelayMs = 0
        Assert-True ($s.Validate().Length -gt 0) 'global delay counts when a point uses it'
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
    Test 'real time: prompt stop response, no leftover thread' {
        $s = New-Fast; $s.DelayMs = 3600000; $f = New-Object MelFakeInput $false
        $e = New-Object MelEngine $f; $e.Start($s); Start-Sleep -Milliseconds 200
        $w = [Diagnostics.Stopwatch]::StartNew(); $e.Stop(); [void]$e.Join(1000); $w.Stop()
        Assert-True ($w.ElapsedMilliseconds -lt 250) "took $($w.ElapsedMilliseconds) ms"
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
    Test 'always on top flag survives a round-trip, defaults to off' {
        $p = Join-Path (New-TempDir) 'profiles.json'
        $st = Read-MelProfileStore -Path $p; Assert-True (-not $st.AlwaysOnTop) 'off by default'
        $st.AlwaysOnTop = $true; Write-MelProfileStore -Path $p -Store $st
        $r = Read-MelProfileStore -Path $p
        Assert-True ($r.AlwaysOnTop) 'kept'
        Set-Content $p '{"version":1,"alwaysOnTop":"yes","darkMode":false,"profiles":{}}'
        Assert-True (-not (Read-MelProfileStore -Path $p).AlwaysOnTop) 'non-bool and legacy darkMode ignored'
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
    Test 'an older .bad file is kept when another corrupt file is renamed' {
        $p = Join-Path (New-TempDir) 'profiles.json'; Set-Content "$p.bad" 'old'; Set-Content $p '{ not json'
        $r = Read-MelProfileStore -Path $p
        $bads = @(Get-ChildItem -LiteralPath (Split-Path $p) -Filter 'profiles.json.*bad')
        Assert-True ($r.Notice -and -not (Test-Path $p) -and $bads.Count -eq 2) 'renamed to a new name'
        Assert-True ((Get-Content -LiteralPath "$p.bad") -eq 'old') 'older .bad kept'
    }
    Test 'unreadable file is kept and not overwritten' {
        $p = Join-Path (New-TempDir) 'profiles.json'; Set-Content $p '{"version":1,"profiles":{"A":{}}}'
        $fs = [IO.File]::Open($p, 'Open', 'Read', 'None')
        try { $r = Read-MelProfileStore -Path $p } finally { $fs.Dispose() }
        Assert-True ($r.Notice -and $r.ReadOnly -and (Test-Path $p) -and -not (Test-Path "$p.bad")) 'kept, notice'
        $threw = $false
        try { Write-MelProfileStore -Path $p -Store $r } catch { $threw = $true }
        Assert-True ($threw -and (Read-MelProfileStore -Path $p).Profiles.Contains('A')) 'not overwritten'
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
    Test 'a profile named Keys does not break the store' {
        $p = Join-Path (New-TempDir) 'profiles.json'; $st = Read-MelProfileStore -Path $p
        $s = New-Object MelSettings; $s.DelayMs = 222
        Assert-True ($null -eq (Add-MelProfile -Store $st -Name 'Keys' -Settings $s)) 'added'
        Assert-True ((Find-MelProfileKey $st 'keys') -ceq 'Keys') 'found'
        $st.LastProfile = 'Keys'; Write-MelProfileStore -Path $p -Store $st
        $r = Read-MelProfileStore -Path $p
        Assert-True (-not $r.Notice -and $r.LastProfile -ceq 'Keys' -and $r.Profiles['Keys'].DelayMs -eq 222) 'round-trip'
        Assert-True ((@($r.Profiles.get_Keys()) -join ',') -ceq 'Default,Keys') 'names'
        Assert-True ($null -eq (Rename-MelProfile -Store $r -Old 'Keys' -New 'Values') -and $r.Profiles.Contains('Values')) 'rename'
    }
    Test 'rate text' {
        $s = New-Valid; Assert-True ((Format-Rate $s) -eq 'Rate: 10 clicks/s') (Format-Rate $s)
        $s.DelayMs = 2500; Assert-True ((Format-Rate $s) -match '^Rate: 1 click per 2.5 s$') (Format-Rate $s)
        $s.RandomDelay = $true; $s.MinDelayMs = 50; $s.MaxDelayMs = 100
        Assert-True ((Format-Rate $s) -eq 'Rate: 10 to 20 clicks/s') (Format-Rate $s)
        $s = New-Valid; $s.PositionMode = 2; $s.Points = New-Pts @(@(1,1,2000),@(2,2,2000))
        Assert-True ((Format-Rate $s) -eq 'Rate: avg 1 click per 2 s') (Format-Rate $s)
        $s.Points[1].DelayMs = 0
        Assert-True ((Format-Rate $s) -eq 'Rate: avg 1 click per 1.05 s') (Format-Rate $s)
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
    Test 'double-click hold counts twice in validation' {
        $s = New-Valid; $s.IsDouble = $true; $s.DelayMs = 50; $s.HoldMs = 25
        Assert-True (($s.Validate() -join ';') -match 'HoldMs') '2 * hold < delay'
        $s.HoldMs = 24; Assert-True ($s.Validate().Length -eq 0) 'valid double hold'
        $s.PositionMode = 1; $s.Movement = 1; $s.DelayMs = 100; $s.HoldMs = 20; $s.GlideMs = 60
        Assert-True (($s.Validate() -join ';') -match 'GlideMs') 'glide < delay - 2*hold'
        $s.GlideMs = 59; Assert-True ($s.Validate().Length -eq 0) 'valid double glide'
    }
    Test 'invalid delay produces no spurious HoldMs or GlideMs errors' {
        $s = New-Valid; $s.DelayMs = 0; $s.HoldMs = 0
        $e = $s.Validate(); Assert-True ($e.Length -eq 1 -and $e[0] -like 'DelayMs:*') ($e -join '; ')
        $s = New-Valid; $s.RandomDelay = $true; $s.MinDelayMs = 0; $s.MaxDelayMs = 100; $s.HoldMs = 0
        $e = $s.Validate(); Assert-True ($e.Length -eq 1 -and $e[0] -like 'MinDelayMs:*') ($e -join '; ')
    }
    Test 'manual move during glide stops with mouse moved and does not overwrite cursor' {
        $s = New-Fast; $s.PositionMode = 1; $s.Points = New-Pts @(,@(300,300,0)); $s.Movement = 1; $s.GlideMs = 50
        $s.DelayMs = 100; $s.RestoreCursor = $true; $s.StopOnManualMove = $true
        $f = New-Object MelFakeInput $true; $f.CursorX = 10; $f.CursorY = 10
        $f.ManualMoveAtWait = 3; $f.ManualMoveToX = 900; $f.ManualMoveToY = 900
        $e = Invoke-FakeRun $s $f
        Assert-True ($e.StopReason -eq 'mouse moved' -and $e.ClickCount -eq 0) "reason=$($e.StopReason) clicks=$($e.ClickCount)"
        Assert-True ($f.CursorX -eq 900 -and $f.CursorY -eq 900) "cursor=$($f.CursorX),$($f.CursorY)"
    }
    Test 'glide does not move cursor for a click past durationEnd' {
        $s = New-Fast; $s.PositionMode = 2; $s.Points = New-Pts @(@(100,100,0),@(500,500,0))
        $s.Movement = 1; $s.GlideMs = 50; $s.DelayMs = 100; $s.DurationSec = 1
        $f = New-Object MelFakeInput $true; $f.CursorX = 0; $f.CursorY = 0
        $e = Invoke-FakeRun $s $f
        Assert-True ($e.StopReason -eq 'duration' -and $e.ClickCount -eq 10) "reason=$($e.StopReason) clicks=$($e.ClickCount)"
        Assert-True ($f.CursorX -eq 500 -and $f.CursorY -eq 500) "cursor moved to $($f.CursorX),$($f.CursorY)"
    }
    Test 'medium stall between 1x and 2x delay causes no burst click' {
        $s = New-Fast; $s.DelayMs = 100; $s.MaxClicks = 6; $f = New-Object MelFakeInput $true
        $f.StallAfterClick = 3; $f.StallMs = 190
        [void](Invoke-FakeRun $s $f)
        Assert-True (($f.ClickTimes[3] - $f.ClickTimes[2]) -ge 190) 'stall seen'
        Assert-True (($f.ClickTimes[4] - $f.ClickTimes[3]) -ge 99) "burst gap $($f.ClickTimes[4] - $f.ClickTimes[3])"
    }
    Test 'countdown is initialized immediately on Start' {
        $s = New-Fast; $s.StartTimerSec = 5; $f = New-Object MelFakeInput $false
        $e = New-Object MelEngine $f; $e.Start($s)
        $rem = $e.CountdownRemainingSec
        $e.Stop(); [void]$e.Join(500)
        Assert-True ($rem -ge 4 -and $rem -le 5) "got $rem"
    }
    Test 'Merge-MelValidSettings preserves valid edits while keeping last valid bad fields' {
        $base = New-Valid; $base.HoldMs = 10; $base.Points = New-Pts @(,@(1,2,30))
        $cand = $base.Clone(); $cand.Button = 1; $cand.DelayMs = 250; $cand.HoldMs = 99; $cand.MaxClicks = 50
        $cand.Points = New-Pts @(@(10,20,9999999),@(30,40,0))
        $m = Merge-MelValidSettings -Base $base -Candidate $cand -BadFields @{ HoldMs = 'err' } -BadPointDelays @(0)
        Assert-True ($m.Button -eq 1 -and $m.DelayMs -eq 250 -and $m.MaxClicks -eq 50) 'valid scalars kept'
        Assert-True ($m.HoldMs -eq 10) 'bad scalar kept old valid value'
        Assert-True ($m.Points.Length -eq 2 -and $m.Points[0].X -eq 10 -and $m.Points[0].DelayMs -eq 30 -and $m.Points[1].X -eq 30) 'points merged'
        Assert-True ($m.Validate().Length -eq 0) 'merged is valid'

        $cand2 = $base.Clone(); $cand2.Button = 2; $cand2.DelayMs = 5
        $m2 = Merge-MelValidSettings -Base $base -Candidate $cand2 -BadFields @{ HoldMs = 'err' } -BadPointDelays @()
        Assert-True ($m2.Button -eq 2 -and $m2.DelayMs -eq 100 -and $m2.HoldMs -eq 10 -and $m2.Validate().Length -eq 0) 'cross-field conflict resolved'
    }
    Test 'core source excludes test-only MelFakeInput' {
        Assert-True ($script:MelCoreSource -notmatch 'MelFakeInput') 'MelCoreSource clean'
        Assert-True ($script:MelTestSource -match 'class MelFakeInput') 'MelTestSource has fake'
    }
    Test 'More options summary and friendly error names' {
        $s = New-Valid
        Assert-True ((Format-MoreSummary $s) -eq ('3s start ' + [char]0x00B7 + ' F6')) (Format-MoreSummary $s)
        $s.DurationSec = 10; $s.MaxClicks = 50; $s.HoldMs = 15; $s.PositionMode = 2; $s.JitterPx = 5; $s.RestoreCursor = $true; $s.StopOnManualMove = $false
        $sum = Format-MoreSummary $s
        Assert-True ($sum -match '3s start' -and $sum -match '10s limit' -and $sum -match '50 clicks' -and $sum -match '15ms hold' -and $sum -match '5px jitter' -and $sum -match 'restore' -and $sum -match 'free mouse' -and $sum -match 'F6/F7') $sum
        Assert-True ((Format-MelError 'HoldMs: must be 0 to 50') -eq 'Button hold: must be 0 to 50') 'friendly hold'
        Assert-True ((Format-MelError 'Points: record at least one point') -eq 'Points: record at least one point') 'pass-through'
    }
    Test 'real time: long wait uses a single Wait call and stops immediately' {
        $s = New-Fast; $s.DelayMs = 3600000; $f = New-Object MelFakeInput $false
        $e = New-Object MelEngine $f; $e.Start($s); Start-Sleep -Milliseconds 120
        $waits = $f.WaitCount
        $w = [Diagnostics.Stopwatch]::StartNew(); $e.Stop(); [void]$e.Join(1000); $w.Stop()
        Assert-True ($waits -eq 1) "expected 1 wait call, got $waits"
        Assert-True ($w.ElapsedMilliseconds -lt 250) "stop took $($w.ElapsedMilliseconds) ms"
    }
    Test 'real time: MelNative wait ends on the stop event, not its timeout' {
        $n = New-Object MelNative
        $n.BeginRun()
        try {
            # Control: an unsignalled wait runs to its timeout.
            $w = [Diagnostics.Stopwatch]::StartNew(); $n.Wait(200); $w.Stop()
            Assert-True ($w.ElapsedMilliseconds -ge 150) "unsignalled wait took only $($w.ElapsedMilliseconds) ms"
            # The stop event is manual-reset, so once SignalStop sets it, a 5 s wait must return at once.
            # If SignalStop did not set the event, this wait would take the full 5 s and fail.
            $n.SignalStop()
            $w = [Diagnostics.Stopwatch]::StartNew(); $n.Wait(5000); $w.Stop()
            Assert-True ($w.ElapsedMilliseconds -lt 250) "signalled wait took $($w.ElapsedMilliseconds) ms"
        } finally { $n.EndRun() }
    }
    Test 'real time: engine stops a MelNative countdown promptly' {
        $s = New-Fast; $s.StartTimerSec = 10
        $e = New-Object MelEngine (New-Object MelNative)
        $e.Start($s)
        # Stop just after a one-second countdown step begins, so an unsignalled wait
        # still has about 900 ms left and cannot pass the 250 ms limit by expiring.
        $sync = [Diagnostics.Stopwatch]::StartNew()
        while ($e.CountdownRemainingSec -eq 10 -and $sync.ElapsedMilliseconds -lt 3000) { Start-Sleep -Milliseconds 5 }
        if ($e.CountdownRemainingSec -ne 9) { $e.Stop(); [void]$e.Join(1000) }
        Assert-True ($e.CountdownRemainingSec -eq 9) "countdown did not step: $($e.CountdownRemainingSec)"
        Start-Sleep -Milliseconds 50
        $w = [Diagnostics.Stopwatch]::StartNew()
        $e.Stop(); $done = $e.Join(1000)
        $w.Stop()
        Assert-True ($done -and $e.ClickCount -eq 0 -and $e.StopReason -eq 'stopped') "done=$done clicks=$($e.ClickCount) reason=$($e.StopReason)"
        Assert-True ($w.ElapsedMilliseconds -lt 250) "stop took $($w.ElapsedMilliseconds) ms"
    }
    Test 'real time: ElapsedMs tracks live time during run and freezes on stop' {
        $s = New-Fast; $s.DelayMs = 500; $f = New-Object MelFakeInput $false
        $e = New-Object MelEngine $f; $e.Start($s); Start-Sleep -Milliseconds 150
        $live = $e.ElapsedMs
        $e.Stop(); [void]$e.Join(1000)
        $after = $e.ElapsedMs
        Start-Sleep -Milliseconds 60
        $frozen = $e.ElapsedMs
        Assert-True ($live -ge 50) "live=$live"
        Assert-True ($after -ge $live -and $frozen -eq $after) "after=$after frozen=$frozen"
    }
    Test 'ValidateForStart rejects multi-monitor dead zones and accepts negative monitors' {
        $screens = [int[]]@(-1920, 0, 1920, 1080, 0, 0, 2560, 1440)
        $s = New-Valid; $s.PositionMode = 2
        $s.Points = New-Pts @(@(-500, 500, 0), @(1000, 1300, 0))
        Assert-True ($s.ValidateForStart($screens).Length -eq 0) 'points on both monitors pass'
        $s.Points = New-Pts @(,@(-500, 1200, 0))
        Assert-True (($s.ValidateForStart($screens) -join ';') -match 'outside the desktop') 'gap below 1080p monitor rejected'
        $s.Points = New-Pts @(,@(2560, 0, 0))
        Assert-True (($s.ValidateForStart($screens) -join ';') -match 'outside the desktop') 'exclusive right edge rejected'
    }
    Test 'null point entries do not crash Clone, Validate, ValidateForStart, or Add-MelPoint' {
        $s = New-Valid; $s.PositionMode = 2
        $s.Points = New-Object 'MelPoint[]' 1
        Assert-True ($s.Validate().Length -eq 0) 'Validate tolerates null point'
        Assert-True (($s.ValidateForStart(0, 0, 1920, 1080) -join ';') -match 'outside the desktop') 'ValidateForStart rejects null point'
        $c = $s.Clone()
        Assert-True ($c.Points.Length -eq 1 -and $null -ne $c.Points[0]) 'Clone replaces null with default MelPoint'
        $added = Add-MelPoint -Points $s.Points -Mode 2 -X 5 -Y 6
        Assert-True ($added.Length -eq 1 -and $added[0].X -eq 5 -and $added[0].Y -eq 6) 'Add-MelPoint skips null'
    }
    Test 'engine reports clean error when started with empty points in Fixed/Sequence mode' {
        $s = New-Fast; $s.PositionMode = 1; $s.Points = New-Object 'MelPoint[]' 0
        $e = Invoke-FakeRun $s (New-Object MelFakeInput $true)
        Assert-True ($e.StopReason -eq 'error: no points configured' -and $e.ClickCount -eq 0) "got $($e.StopReason)"
    }
    Test 'countdown follows an absolute schedule with no cumulative drift' {
        $s = New-Fast; $s.StartTimerSec = 60; $s.MaxClicks = 1
        $f = New-Object MelFakeInput $true
        $e = Invoke-FakeRun $s $f
        Assert-True ($e.ClickCount -eq 1 -and [Math]::Abs($f.ClickTimes[0] - 60000) -lt 1) "first click at $($f.ClickTimes[0])"
    }
    Test 'Test-MelProfileName handles null safely' {
        Assert-True ([bool](Test-MelProfileName $null)) 'null rejected cleanly'
    }

    Remove-TempDirs
    Write-Host "$script:TestPassed passed, $script:TestFailed failed"
    if ($script:TestFailed -gt 0) { exit 1 }
    exit 0
}

function Add-MelPoint {
    param([MelPoint[]]$Points, [int]$Mode, [int]$X, [int]$Y)
    $list = New-Object System.Collections.ArrayList
    foreach ($p in $Points) {
        if ($null -eq $p) { continue }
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
    @{ N = 'Button' },
    @{ N = 'IsDouble';         Bool = $true },
    @{ N = 'HoldMs';           More = $true },
    @{ N = 'RandomDelay';      Bool = $true },
    @{ N = 'DelayMs';          Random = $false },
    @{ N = 'MinDelayMs';       Random = $true },
    @{ N = 'MaxDelayMs';       Random = $true },
    @{ N = 'StartTimerSec';    More = $true },
    @{ N = 'DurationSec';      More = $true },
    @{ N = 'MaxClicks';        More = $true },
    @{ N = 'PositionMode' },
    @{ N = 'Movement';         Pos = 'Point' },
    @{ N = 'GlideMs';          Pos = 'Glide' },
    @{ N = 'JitterPx';         Pos = 'Point'; More = $true },
    @{ N = 'StopOnManualMove'; Pos = 'Point'; More = $true },
    @{ N = 'RestoreCursor';    Pos = 'Point'; More = $true }
)

$script:MoreFieldNames = @($script:FormFields | Where-Object { $_.More } | ForEach-Object { $_.N })

$script:FieldTips = @{
    Button = 'Mouse button to click.'
    IsDouble = 'Single or double click. A double click counts as one click.'
    HoldMs = '0 to 50 ms. Time the button stays down (applied to each click in a double click). Total hold must be less than the shortest delay.'
    RandomDelay = 'Fixed: the same delay each time. Random: a new delay between Min and Max for each click.'
    DelayMs = '1 to 3600000 ms from one click to the next.'
    MinDelayMs = '1 to 3600000 ms. Must not exceed Max delay.'
    MaxDelayMs = '1 to 3600000 ms.'
    StartTimerSec = '0 to 3600 s. Countdown before the first click.'
    DurationSec = '0 to 86400 s. 0 means no limit. The clock starts at the first click.'
    MaxClicks = '0 or more. 0 means no limit.'
    PositionMode = 'Cursor: click where the cursor is. Fixed point: click the first point in the list. Sequence: click each point in order, then loop.'
    Movement = 'Jump: move straight to the point. Glide: move smoothly over the Glide time.'
    GlideMs = '0 to 2000 ms. Must be less than the shortest delay minus total hold time.'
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
    $lo = if ($s.RandomDelay) { $s.MinDelayMs } else { $s.DelayMs }
    $hi = if ($s.RandomDelay) { $s.MaxDelayMs } else { $s.DelayMs }
    $avg = ''
    # Sequence points with their own delay change the rate: show the average over one pass.
    if ($s.PositionMode -eq 2 -and $s.Points -and $s.Points.Length -gt 0 -and
        @($s.Points | Where-Object { $null -ne $_ -and $_.DelayMs -gt 0 }).Count -gt 0) {
        $sumLo = 0.0; $sumHi = 0.0
        foreach ($p in $s.Points) {
            if ($null -ne $p -and $p.DelayMs -gt 0) { $sumLo += $p.DelayMs; $sumHi += $p.DelayMs } else { $sumLo += $lo; $sumHi += $hi }
        }
        $lo = $sumLo / $s.Points.Length
        $hi = $sumHi / $s.Points.Length
        $avg = 'avg '
    }
    if ($lo -ne $hi) {
        if ($hi -lt 1000) { return [string]::Format($inv, 'Rate: {0}{1:0.##} to {2:0.##} clicks/s', $avg, 1000 / $hi, 1000 / $lo) }
        return 'Rate: ' + $avg + (& $one $hi) + ' to ' + (& $one $lo)
    }
    'Rate: ' + $avg + (& $one $lo)
}

function Format-MoreSummary($s) {
    $parts = @()
    if ($s.StartTimerSec -gt 0) { $parts += "$($s.StartTimerSec)s start" }
    if ($s.DurationSec -gt 0) { $parts += "$($s.DurationSec)s limit" }
    if ($s.MaxClicks -gt 0) { $parts += "$($s.MaxClicks) clicks" }
    if ($s.HoldMs -gt 0) { $parts += "$($s.HoldMs)ms hold" }
    if ($s.PositionMode -ne 0) {
        if ($s.JitterPx -gt 0) { $parts += "$($s.JitterPx)px jitter" }
        if ($s.RestoreCursor) { $parts += 'restore' }
        if (-not $s.StopOnManualMove) { $parts += 'free mouse' }
    }
    $keys = if ($s.PositionMode -ne 0) { (Get-KeyName $s.StartStopKey) + '/' + (Get-KeyName $s.RecordKey) } else { Get-KeyName $s.StartStopKey }
    $parts += $keys
    $parts -join (' ' + [char]0x00B7 + ' ')
}

$script:HotkeyVks = @(0x70..0x87 | Where-Object { $_ -ne 0x7B })

function Get-KeyName($vk) {
    'F' + ($vk - 0x6F)
}

function Set-TogglePillStyle($btn, $active) {
    if ($active) {
        $btn.FillColor = [MelPalette]::ToggleOnFill
        $btn.HoverFillColor = [MelPalette]::ToggleOnHover
        $btn.PressFillColor = [MelPalette]::ToggleOnHover
        $btn.BorderColor = [MelPalette]::ToggleOnBorder
        $btn.TextColor = [MelPalette]::ToggleOnFore
    } else {
        $btn.FillColor = [MelPalette]::BtnFill
        $btn.HoverFillColor = [MelPalette]::BtnHover
        $btn.PressFillColor = [MelPalette]::BtnPress
        $btn.BorderColor = [MelPalette]::Border
        $btn.TextColor = [MelPalette]::Fore
    }
    $btn.DisabledFillColor = [MelPalette]::BtnDisabled
    $btn.DisabledTextColor = [MelPalette]::Disabled
    $btn.HasBorder = $true
    $btn.Invalidate()
}

function Set-StatusState($text, $kind) {
    $dot = switch ($kind) {
        'Running'   { [MelPalette]::DotRun }
        'Countdown' { [MelPalette]::DotWarn }
        'Error'     { [MelPalette]::DotErr }
        'Stopped'   { [MelPalette]::DotIdle }
        default     { [MelPalette]::DotReady }
    }
    $script:Ui.StatusBar.SetState($text, $dot)
}

function Format-Elapsed($ms) {
    $sec = if ($ms -gt 0) { [long][Math]::Floor($ms / 1000) } else { 0L }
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

function Ensure-MelGrid {
    $ui = $script:Ui
    if ($null -ne $ui.Grid) { return }
    $k = $ui.Button.Width / 432.0
    $s = { param($v) [int][Math]::Round($v * $k) }

    $gridWrap = New-Object MelCardPanel
    $gridWrap.BackColor = [MelPalette]::Field
    $gridWrap.SurfaceColor = [MelPalette]::Field
    $gridWrap.BorderColor = [MelPalette]::FieldBorder
    $gridWrap.CornerRadius = 2
    $gridWrap.Padding = New-Object System.Windows.Forms.Padding(1)
    $gridWrap.Location = New-Object System.Drawing.Point((& $s 14), (& $s 78))
    $gridWrap.Size = New-Object System.Drawing.Size((& $s 404), (& $s 80))

    $grid = New-Object System.Windows.Forms.DataGridView
    $grid.Dock = 'Fill'
    $grid.BorderStyle = 'None'
    $grid.CellBorderStyle = 'SingleHorizontal'
    $grid.ColumnHeadersBorderStyle = 'Single'
    $grid.ColumnHeadersHeight = & $s 23
    $grid.RowTemplate.Height = & $s 22
    $padH = & $s 5
    $grid.DefaultCellStyle.Padding = New-Object System.Windows.Forms.Padding($padH, 0, $padH, 0)
    $grid.ColumnHeadersDefaultCellStyle.Padding = New-Object System.Windows.Forms.Padding($padH, 0, $padH, 0)
    $grid.BackgroundColor = [MelPalette]::Field
    $grid.GridColor = [MelPalette]::Border
    $grid.EnableHeadersVisualStyles = $false
    $grid.DefaultCellStyle.BackColor = [MelPalette]::Field
    $grid.DefaultCellStyle.ForeColor = [MelPalette]::Fore
    $grid.DefaultCellStyle.SelectionBackColor = [MelPalette]::Select
    $grid.DefaultCellStyle.SelectionForeColor = [MelPalette]::SelectFore
    $grid.ColumnHeadersDefaultCellStyle.BackColor = [MelPalette]::Header
    $grid.ColumnHeadersDefaultCellStyle.SelectionBackColor = [MelPalette]::Header
    $grid.ColumnHeadersDefaultCellStyle.ForeColor = [MelPalette]::Muted
    $grid.AllowUserToAddRows = $false
    $grid.AllowUserToDeleteRows = $false
    $grid.AllowUserToResizeRows = $false
    $grid.RowHeadersVisible = $false
    $grid.MultiSelect = $false
    $grid.SelectionMode = 'FullRowSelect'
    $grid.ColumnHeadersHeightSizeMode = 'DisableResizing'
    $grid.AutoSizeColumnsMode = 'Fill'
    foreach ($h in 'X', 'Y', 'Delay (ms)') {
        $col = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
        $col.HeaderText = $h
        $col.SortMode = 'NotSortable'
        [void]$grid.Columns.Add($col)
    }
    $grid.Add_CellValueChanged($script:OnFieldChange)
    $gridWrap.Controls.Add($grid)
    $ui.TargetCard.Controls.Add($gridWrap)
    $ui.Grid = $grid
    $ui.PointControls += $gridWrap

    if ($null -ne $script:PendingPoints) {
        $pts = $script:PendingPoints
        $script:PendingPoints = $null
        Set-GridPoints $pts
    }
}

function Update-Layout {
    $ui = $script:Ui
    $rand = $ui.Fields['RandomDelay'].SelectedIndex
    $mode = $ui.Fields['PositionMode'].SelectedIndex
    $move = $ui.Fields['Movement'].SelectedIndex
    $more = [bool]$script:MoreOpen
    $sig = '{0}|{1}|{2}|{3}' -f $rand, $mode, $move, $more
    if ($sig -eq $script:LayoutSig) { return }
    $script:LayoutSig = $sig
    $k = $ui.Button.Width / 432.0
    $s = { param($v) [int][Math]::Round($v * $k) }

    $ui.Form.SuspendLayout()

    # Card 1: Click & Timing
    $isRand = $rand -eq 1
    $ui.DelayLabel.Visible = -not $isRand
    $ui.Fields['DelayMs'].Visible = -not $isRand
    $ui.RangeLabel.Visible = $isRand
    $ui.Fields['MinDelayMs'].Visible = $isRand
    $ui.RangeDash.Visible = $isRand
    $ui.Fields['MaxDelayMs'].Visible = $isRand
    if ($isRand) {
        $ui.Rate.Location = New-Object System.Drawing.Point((& $s 112), (& $s 146))
        $ui.Rate.Size = New-Object System.Drawing.Size((& $s 306), (& $s 18))
        $card1H = 172
    } else {
        $ui.Rate.Location = New-Object System.Drawing.Point((& $s 254), (& $s 119))
        $ui.Rate.Size = New-Object System.Drawing.Size((& $s 164), (& $s 20))
        $card1H = 154
    }
    $ui.ClickCard.Top = & $s 48
    $ui.ClickCard.Height = & $s $card1H
    $y = 48 + $card1H + 8

    # Card 2: Target
    $hasPts = $mode -ne 0
    if ($hasPts) { Ensure-MelGrid }
    $ui.CursorHint.Visible = -not $hasPts
    foreach ($c in $ui.PointControls) { $c.Visible = $hasPts }
    $ui.Fields['GlideMs'].Visible = $hasPts -and ($move -eq 1)
    if ($null -ne $ui.Grid) { $ui.Grid.Columns[2].Visible = ($mode -eq 2) }
    $card2H = if ($hasPts) { 202 } else { 74 }
    $ui.TargetCard.Top = & $s $y
    $ui.TargetCard.Height = & $s $card2H
    $y += $card2H + 8

    # Collapsible More options
    $ui.MoreBtn.Top = & $s $y
    $ui.MoreBtn.Text = ($(if ($more) { [char]0x25BE } else { [char]0x25B8 }) + '  More options')
    $y += 30
    $ui.MoreCard.Visible = $more
    if ($more) {
        $y += 6
        $ui.MoreCard.Top = & $s $y
        foreach ($c in $ui.MorePointControls) { $c.Visible = $hasPts }
        $hkY = if ($hasPts) { 142 } else { 82 }
        $ui.StartKeyLabel.Top = & $s ($hkY + 3)
        $ui.Keys['StartStopKey'].Top = & $s $hkY
        $ui.RecordKeyLabel.Top = & $s ($hkY + 3)
        $ui.Keys['RecordKey'].Top = & $s $hkY
        $moreH = if ($hasPts) { 178 } else { 120 }
        $ui.MoreCard.Height = & $s $moreH
        $y += $moreH
    }

    $y += 10
    $ui.Inputs.Height = & $s $y
    $ui.Button.Top = & $s $y
    $y += 38 + 10
    $ui.StatusBar.Top = & $s $y
    $ui.StatusBar.Width = $ui.Form.ClientSize.Width
    $ui.Form.ClientSize = New-Object System.Drawing.Size($ui.Form.ClientSize.Width, (& $s ($y + 28)))
    $ui.Form.ResumeLayout()
}

function Update-PosTimer {
    $ui = $script:Ui
    $on = (-not $script:Closing) -and (-not $script:Running) -and $ui.Fields['PositionMode'].SelectedIndex -ne 0 -and $ui.Form.WindowState -ne 'Minimized'
    if ($ui.PosTimer.Enabled -eq $on) { return }
    $ui.PosTimer.Enabled = $on
    if ($on) { $ui.StatusBar.PollCursor() } else { $ui.StatusBar.ClearRight() }
}

function Set-GridPoints($points) {
    $grid = $script:Ui.Grid
    if ($null -eq $grid) {
        $script:PendingPoints = if ($null -ne $points) { $points } else { New-Object MelPoint[] 0 }
        return
    }
    $was = $script:Loading
    $script:Loading = $true
    $grid.Rows.Clear()
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    foreach ($p in $points) {
        $d = if ($p.DelayMs -gt 0) { $p.DelayMs.ToString($inv) } else { '' }
        [void]$grid.Rows.Add($p.X.ToString($inv), $p.Y.ToString($inv), $d)
    }
    $script:Loading = $was
}

function Read-GridPoints {
    $grid = $script:Ui.Grid
    if ($null -eq $grid) {
        if ($null -ne $script:PendingPoints -and $script:PendingPoints.Length -gt 0) {
            $copy = New-Object MelPoint[] $script:PendingPoints.Length
            for ($i = 0; $i -lt $script:PendingPoints.Length; $i++) {
                $p = New-Object MelPoint
                $p.X = $script:PendingPoints[$i].X
                $p.Y = $script:PendingPoints[$i].Y
                $p.DelayMs = $script:PendingPoints[$i].DelayMs
                $copy[$i] = $p
            }
            return ,$copy
        }
        return ,(New-Object MelPoint[] 0)
    }
    if ($grid.Rows.Count -eq 0) { return ,(New-Object MelPoint[] 0) }
    $mode = $script:Ui.Fields['PositionMode'].SelectedIndex
    $old = $script:Current.Points
    $list = New-Object System.Collections.ArrayList
    $names = 'X', 'Y', 'Delay'
    foreach ($row in $grid.Rows) {
        $vals = @(0, 0, 0)
        foreach ($i in 0..2) {
            $cell = $row.Cells[$i]
            if ($cell.HasStyle -and $cell.Style.BackColor -ne [System.Drawing.Color]::Empty) {
                $cell.Style.BackColor = [System.Drawing.Color]::Empty
            }
            if ($cell.ErrorText) { $cell.ErrorText = '' }
            # Accept the Unicode minus sign that some cultures use.
            $text = "$($cell.Value)".Trim().Replace([char]0x2212, '-')
            if ($i -eq 2 -and $text -eq '') { continue }
            $v = 0
            if ([int]::TryParse($text, [System.Globalization.NumberStyles]::Integer, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$v)) {
                $vals[$i] = $v
                continue
            }
            $used = ($mode -eq 2) -or ($mode -eq 1 -and $i -lt 2)
            if ($used) {
                $cell.Style.BackColor = [MelPalette]::Bad
                $cell.ErrorText = 'Enter a whole number.'
                $script:ParseErrors += "Points: row $($row.Index + 1) $($names[$i]): enter a whole number"
            }
            if ($row.Index -lt $old.Length) {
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
    Clear-Notice
    $script:Loading = $true
    try { & $Action } finally { $script:Loading = $false }
    Update-Validation
}

function Move-GridRow($step) {
    Ensure-MelGrid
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
    Ensure-MelGrid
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
    if ($null -eq $script:Ui.Grid) { $script:PendingPoints = New-Object MelPoint[] 0; Update-Validation; return }
    [void]$script:Ui.Grid.EndEdit()
    Invoke-GridEdit { $script:Ui.Grid.Rows.Clear() }
}

function Add-GridRow {
    Ensure-MelGrid
    [void]$script:Ui.Grid.EndEdit()
    Invoke-GridEdit {
        $idx = $script:Ui.Grid.Rows.Add('0', '0', '')
        $script:Ui.Grid.CurrentCell = $script:Ui.Grid.Rows[$idx].Cells[0]
    }
}

function Add-RecordedPoint {
    if ($script:Running -or $script:Engine.IsRunning) { return }
    $mode = $script:Ui.Fields['PositionMode'].SelectedIndex
    if ($mode -eq 0) { return }
    Ensure-MelGrid
    $grid = $script:Ui.Grid
    [void]$grid.EndEdit()
    $script:ParseErrors = @()
    $pts = Read-GridPoints
    if ($script:ParseErrors.Count -gt 0) { Set-StatusState (Format-MelError $script:ParseErrors[0]) 'Error'; return }
    Clear-Notice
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
        if ($c -isnot [MelFieldBox]) { continue }
        $msg = [string]$script:Bad[$f.N]
        if ($script:Shown[$f.N] -ceq $msg) { continue }
        $script:Shown[$f.N] = $msg
        $c.HasError = [bool]$msg
        $c.SyncColors()
        $tip = if ($msg) { "$msg`n$($script:FieldTips[$f.N])" } else { $script:FieldTips[$f.N] }
        $script:Ui.Tips.SetToolTip($c, $tip)
        $script:Ui.Tips.SetToolTip($c.Input, $tip)
    }
}

function Merge-MelValidSettings {
    param($Base, $Candidate, $BadFields, [int[]]$BadPointDelays)
    $list = New-Object System.Collections.ArrayList
    $oldPts = if ($null -ne $Base.Points) { $Base.Points } else { @() }
    $candPts = if ($null -ne $Candidate.Points) { $Candidate.Points } else { @() }
    for ($i = 0; $i -lt $candPts.Length; $i++) {
        $p = New-Object MelPoint
        $p.X = $candPts[$i].X
        $p.Y = $candPts[$i].Y
        if ($null -ne $BadPointDelays -and ($BadPointDelays -contains $i)) {
            $p.DelayMs = if ($i -lt $oldPts.Length) { $oldPts[$i].DelayMs } else { 0 }
        } else {
            $p.DelayMs = $candPts[$i].DelayMs
        }
        [void]$list.Add($p)
    }
    $sanitizedPts = [MelPoint[]]$list.ToArray([MelPoint])

    $fields = @($script:FormFields | ForEach-Object { $_.N } | Where-Object { -not $BadFields.ContainsKey($_) })

    $tryAll = $Base.Clone()
    foreach ($n in $fields) { $tryAll.$n = $Candidate.$n }
    $tryAll.Points = $sanitizedPts
    if ($tryAll.Validate().Length -eq 0) { return $tryAll }

    $merged = $Base.Clone()
    foreach ($n in $fields) {
        if ($merged.$n -eq $Candidate.$n) { continue }
        $probe = $merged.Clone()
        $probe.$n = $Candidate.$n
        if ($probe.Validate().Length -eq 0) { $merged = $probe }
    }
    $probe = $merged.Clone()
    $probe.Points = $sanitizedPts
    if ($probe.Validate().Length -eq 0) { $merged = $probe }
    $merged
}

function Read-FormSettings {
    $s = $script:Current.Clone()
    $script:ParseErrors = @()
    $script:Bad = @{}
    foreach ($f in $script:FormFields) {
        $c = $script:Ui.Fields[$f.N]
        if ($c -is [MelSegmented]) {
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
        if ([int]::TryParse($c.Input.Text.Trim(), [System.Globalization.NumberStyles]::Integer, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$v)) {
            $s.($f.N) = $v
        } else {
            Set-FieldBad $f.N 'Enter a whole number.'
            $script:ParseErrors += "$($f.N): enter a whole number"
        }
    }
    $s.Points = Read-GridPoints
    $s
}

function Update-MoreSummary {
    $ui = $script:Ui
    $summary = if ($script:MoreOpen) { '' } else { Format-MoreSummary $script:Current }
    if ($ui.MoreBtn.SecondaryText -ne $summary) {
        $ui.MoreBtn.SecondaryText = $summary
        $ui.MoreBtn.Invalidate()
    }
    $hint = 'Press {0} to record' -f (Get-KeyName $script:Current.RecordKey)
    if ($ui.RecordHint.Text -ne $hint) { $ui.RecordHint.Text = $hint }
}

$script:FriendlyNames = @{
    DelayMs = 'Delay'; MinDelayMs = 'Min delay'; MaxDelayMs = 'Max delay'; HoldMs = 'Button hold'
    StartTimerSec = 'Start timer'; DurationSec = 'Duration'; MaxClicks = 'Max clicks'
    GlideMs = 'Glide'; JitterPx = 'Jitter'; StartStopKey = 'Start/Stop key'; RecordKey = 'Record key'
}

function Format-MelError([string]$err) {
    if ($err -match '^([A-Za-z]+): (.*)$' -and $script:FriendlyNames.ContainsKey($Matches[1])) {
        return $script:FriendlyNames[$Matches[1]] + ': ' + $Matches[2]
    }
    $err
}

function Update-Validation {
    Update-Layout
    $s = Read-FormSettings
    $valErrs = @($s.Validate())
    $badPointDelays = @()
    foreach ($e in $valErrs) {
        $name, $msg = $e -split ': ', 2
        $msg = $msg.Substring(0, 1).ToUpper() + $msg.Substring(1) + '.'
        Set-FieldBad $name $msg
        if ($e -match '^Points: point (\d+) delay') {
            $idx = [int]$Matches[1] - 1
            $badPointDelays += $idx
            if ($null -ne $script:Ui.Grid -and $idx -lt $script:Ui.Grid.Rows.Count) {
                $cell = $script:Ui.Grid.Rows[$idx].Cells[2]
                $cell.Style.BackColor = [MelPalette]::Bad
                $cell.ErrorText = $msg
            }
        }
    }
    $errs = @($script:ParseErrors) + $valErrs
    $needsMore = $false
    foreach ($mf in $script:MoreFieldNames) { if ($script:Bad.ContainsKey($mf)) { $needsMore = $true; break } }
    if ($needsMore -and -not $script:MoreOpen) {
        $script:MoreOpen = $true
        Update-Layout
    }
    Sync-FieldErrors
    $script:Valid = $errs.Count -eq 0
    $rate = if ($script:Valid) {
        $r = Format-Rate $s
        if ($s.RandomDelay) { $r } else { $r -replace '^Rate:\s*', '' }
    } else { '' }
    if ($script:Ui.Rate.Text -ne $rate) { $script:Ui.Rate.Text = $rate }
    if ($script:Valid) {
        $script:Current = $s
    } else {
        $script:Current = Merge-MelValidSettings -Base $script:Current -Candidate $s -BadFields $script:Bad -BadPointDelays $badPointDelays
    }
    $script:Errors = $errs
    Update-MoreSummary
    if (-not $script:Running) {
        $script:Ui.Button.Enabled = $script:Valid
        $info = (@($script:Notice, $script:HotkeyNote) | Where-Object { $_ }) -join ' '
        $statusText = if ($errs.Count -gt 0) { Format-MelError $errs[0] } elseif ($info) { $info } else { 'Ready' }
        $kind = if ($errs.Count -gt 0 -or $script:HotkeyNote -or ($script:Notice -and $script:NoticeKind -eq 'Error')) { 'Error' } else { 'Ready' }
        Set-StatusState $statusText $kind
    }
    Set-RunButtonText
    Update-PosTimer
}

function Set-RunButtonText {
    $b = $script:Ui.Button
    $text = '{0} ({1})' -f $(if ($script:Running) { 'Stop' } else { 'Start' }), (Get-KeyName $script:Current.StartStopKey)
    $sig = '{0}|{1}|{2}' -f $text, $script:Running, $b.Enabled
    if ($sig -eq $script:RunBtnSig) { return }
    $script:RunBtnSig = $sig
    if ($b.Text -ne $text) { $b.Text = $text }
    if ($script:Running) {
        $b.FillColor = [MelPalette]::StopFill
        $b.HoverFillColor = [MelPalette]::StopHover
        $b.PressFillColor = [MelPalette]::StopPress
    } else {
        $b.FillColor = [MelPalette]::StartFill
        $b.HoverFillColor = [MelPalette]::StartHover
        $b.PressFillColor = [MelPalette]::StartPress
    }
    $b.DisabledFillColor = [MelPalette]::StartDisabled
    $b.TextColor = [System.Drawing.Color]::White
    $b.DisabledTextColor = [MelPalette]::Disabled
    $b.HasBorder = $false
    $b.Invalidate()
}

function Clear-Notice {
    $script:Notice = ''
    $script:NoticeKind = 'Ready'
}

function Set-Notice($text, $kind = 'Ready') {
    $script:Notice = [string]$text
    $script:NoticeKind = if ($text) { $kind } else { 'Ready' }
}

function Add-Notice($text, $kind = 'Ready') {
    if (-not $text) { return }
    $script:Notice = (@($script:Notice, $text) | Where-Object { $_ }) -join ' '
    if ($kind -eq 'Error') { $script:NoticeKind = 'Error' }
}

function Update-HotkeyNote {
    $notes = @()
    if ($script:KeyFailed['StartStopKey']) {
        $notes += (Get-KeyName $script:Current.StartStopKey) + ' is used by another app. Use the Start button.'
    }
    if ($script:KeyFailed['RecordKey']) {
        $notes += (Get-KeyName $script:Current.RecordKey) + ' is used by another app. Pick another record key or type coordinates in the list.'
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
        foreach ($w in $want) { $script:KeyFailed[$w.N] = -not [bool]$hk.Bind($w.Id, $w.Old) }
        return $false
    }
    foreach ($w in $want) { $script:KeyFailed[$w.N] = $false }
    $true
}

function Select-Hotkey($name) {
    $other = if ($name -eq 'StartStopKey') { 'RecordKey' } else { 'StartStopKey' }
    $combo = $script:Ui.Keys[$name]
    $vk = $script:HotkeyVks[$combo.SelectedIndex]
    Clear-Notice
    $err = $null
    if ($vk -eq $script:Current.$other) {
        $err = 'Start/Stop and Record keys must differ.'
    } else {
        $pair = @{ StartStopKey = $script:Current.StartStopKey; RecordKey = $script:Current.RecordKey }
        $pair[$name] = $vk
        if (-not (Set-HotkeyPair $pair.StartStopKey $pair.RecordKey)) { $err = 'Key is in use by another app.' }
    }
    if ($err) {
        Set-Notice $err 'Error'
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
    if ($script:HotkeyNote) { $script:MoreOpen = $true }
    $script:Loading = $true
    foreach ($n in 'StartStopKey', 'RecordKey') {
        $script:Ui.Keys[$n].SelectedIndex = [array]::IndexOf($script:HotkeyVks, [int]$s.$n)
    }
    foreach ($f in $script:FormFields) {
        $c = $script:Ui.Fields[$f.N]
        $v = $s.($f.N)
        if ($c -is [MelSegmented]) { $c.SelectedIndex = [int]$v }
        elseif ($c -is [System.Windows.Forms.CheckBox]) { $c.Checked = [bool]$v }
        else { $c.Input.Text = $v.ToString() }
    }
    Set-GridPoints $s.Points
    $script:Loading = $false
    Update-Validation
}

function Set-Running($on) {
    $script:Running = $on
    if ($on -and $script:Ui.ProfileMenu.Visible) { $script:Ui.ProfileMenu.Close() }
    $script:Ui.Inputs.Enabled = -not $on
    $script:Ui.Timer.Enabled = $on
    $script:Ui.Button.Enabled = $on -or $script:Valid
    Set-RunButtonText
    Update-PosTimer
}

function Sync-Current {
    if ($null -ne $script:Ui.Grid) { [void]$script:Ui.Grid.EndEdit() }
    Update-Validation
}

function Save-ProfileStore {
    try {
        Write-MelProfileStore -Path $script:ProfilePath -Store $script:Store
    } catch {
        Add-Notice ('Could not save profiles: ' + $_.Exception.Message) 'Error'
    }
}

function Update-ProfileBar {
    $combo = $script:Ui.Profile
    $was = $script:Loading
    $script:Loading = $true
    $combo.Items.Clear()
    foreach ($k in $script:Store.Profiles.get_Keys()) { [void]$combo.Items.Add($k) }
    $combo.SelectedIndex = $combo.FindStringExact($script:ActiveProfile)
    $combo.Invalidate()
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
    $d.SuspendLayout()
    $d.Text = $title
    $d.Font = $script:Ui.Form.Font
    $d.BackColor = [MelPalette]::Back
    $d.ForeColor = [MelPalette]::Fore
    $d.FormBorderStyle = 'FixedDialog'
    $d.StartPosition = 'CenterParent'
    $d.MaximizeBox = $false
    $d.MinimizeBox = $false
    $d.ShowInTaskbar = $false
    $d.AutoScaleDimensions = New-Object System.Drawing.SizeF(96, 96)
    $d.AutoScaleMode = 'Dpi'
    $d.ClientSize = New-Object System.Drawing.Size(320, 96)
    $box = New-Object MelFieldBox
    $box.BackColor = [MelPalette]::Back
    $box.Location = New-Object System.Drawing.Point(14, 14)
    $box.Size = New-Object System.Drawing.Size(292, 30)
    $box.Input.MaxLength = $script:MelProfileNameMax
    $box.Input.Text = $initial
    $ok = New-Object MelPillButton
    $ok.Text = 'OK'
    $ok.DialogResult = 'OK'
    $ok.FillColor = [MelPalette]::StartFill
    $ok.HoverFillColor = [MelPalette]::StartHover
    $ok.PressFillColor = [MelPalette]::StartPress
    $ok.TextColor = [System.Drawing.Color]::White
    $ok.HasBorder = $false
    $ok.Location = New-Object System.Drawing.Point(150, 56)
    $ok.Size = New-Object System.Drawing.Size(75, 28)
    $cancel = New-Object MelPillButton
    $cancel.Text = 'Cancel'
    $cancel.DialogResult = 'Cancel'
    $cancel.Location = New-Object System.Drawing.Point(231, 56)
    $cancel.Size = New-Object System.Drawing.Size(75, 28)
    $d.Controls.AddRange(@($box, $ok, $cancel))
    $d.AcceptButton = $ok
    $d.CancelButton = $cancel
    $d.Tag = $box.Input
    $d.Add_Shown({
        [MelDark]::SetTitleBar($this.Handle, $true)
        [void]$this.Tag.Focus()
        $this.Tag.SelectAll()
    })
    $d.ResumeLayout($false)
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
    Clear-Notice
    Sync-Current
    Copy-CurrentToProfile $script:ActiveProfile
    Save-ProfileStore
    if (-not $script:Notice) { Set-Notice "Saved profile '$script:ActiveProfile'." }
    Update-Validation
}

function Invoke-ProfileSwitch($name) {
    if ($name -ieq $script:ActiveProfile) { return }
    Clear-Notice
    Sync-Current
    Copy-CurrentToProfile $script:ActiveProfile
    Set-ActiveProfile $name
    Save-ProfileStore
    Write-FormSettings $script:Store.Profiles[$name]
}

function Invoke-ProfileSaveAs {
    $name = Read-ProfileName 'Save profile as' ''
    if ($null -eq $name) { return }
    Clear-Notice
    Sync-Current
    $err = Add-MelProfile -Store $script:Store -Name $name -Settings $script:Current
    if ($err) {
        Set-Notice $err 'Error'
    } else {
        Set-ActiveProfile (Find-MelProfileKey $script:Store $name.Trim())
        Save-ProfileStore
        if (-not $script:Notice) { Set-Notice "Saved profile '$script:ActiveProfile'." }
    }
    Update-Validation
}

function Invoke-ProfileRename {
    $name = Read-ProfileName 'Rename profile' $script:ActiveProfile
    if ($null -eq $name) { return }
    Clear-Notice
    Sync-Current
    $err = Rename-MelProfile -Store $script:Store -Old $script:ActiveProfile -New $name
    if ($err) {
        Set-Notice $err 'Error'
    } else {
        $key = Find-MelProfileKey $script:Store $name.Trim()
        Copy-CurrentToProfile $key
        Set-ActiveProfile $key
        Save-ProfileStore
        if (-not $script:Notice) { Set-Notice "Renamed to '$script:ActiveProfile'." }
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
    Clear-Notice
    $err = Remove-MelProfile -Store $script:Store -Name $gone
    if ($err) {
        Set-Notice $err 'Error'
        Update-Validation
        return
    }
    Set-ActiveProfile $script:Store.LastProfile
    Save-ProfileStore
    $saveErr = $script:Notice
    $saveKind = $script:NoticeKind
    Clear-Notice
    Write-FormSettings $script:Store.Profiles[$script:ActiveProfile]
    Set-Notice "Deleted profile '$gone'."
    if ($saveErr) { Add-Notice $saveErr $saveKind }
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
        $script:Ui.StatusBar.UpdateRunning(($e.StateCode -eq 1), $e.CountdownRemainingSec, $e.ClickCount, $e.ElapsedMs, $script:Current.PositionMode, $script:Current.Points.Length)
        return
    }
    $dot = [char]0x00B7
    Set-Running $false
    $clickWord = if ($e.ClickCount -eq 1) { 'click' } else { 'clicks' }
    $statusText = "Stopped: {0}  $dot  {1} {2}  $dot  {3}" -f $e.StopReason, $e.ClickCount, $clickWord, (Format-Elapsed $e.ElapsedMs)
    $kind = if ($e.StopReason -like 'error:*') { 'Error' } else { 'Stopped' }
    Set-StatusState $statusText $kind
}

function Toggle-Run {
    $e = $script:Engine
    if ($e.IsRunning) {
        $e.Stop()
        if ($e.Join(50) -and -not $e.IsRunning) { Update-Status }
        return
    }
    # The run ended on its own, but the status timer has not caught up yet. Catch up, then start.
    if ($script:Running) { Update-Status }
    if ($null -ne $script:Ui.Grid) { [void]$script:Ui.Grid.EndEdit() }
    Update-Validation
    if (-not $script:Valid) { Set-StatusState (Format-MelError $script:Errors[0]) 'Error'; return }
    $screens = [System.Windows.Forms.Screen]::AllScreens
    if ($screens.Length -gt 0) {
        $rects = New-Object 'int[]' ($screens.Length * 4)
        for ($i = 0; $i -lt $screens.Length; $i++) {
            $b = $screens[$i].Bounds
            $rects[$i * 4] = $b.X; $rects[$i * 4 + 1] = $b.Y
            $rects[$i * 4 + 2] = $b.Width; $rects[$i * 4 + 3] = $b.Height
        }
        $errs = $script:Current.ValidateForStart($rects)
    } else {
        $vs = [System.Windows.Forms.SystemInformation]::VirtualScreen
        $errs = $script:Current.ValidateForStart($vs.X, $vs.Y, $vs.Width, $vs.Height)
    }
    if ($errs.Length -gt 0) { Set-StatusState (Format-MelError $errs[0]) 'Error'; return }
    $script:Ui.StatusBar.BeginRunTracking($script:Current.PositionMode, $script:Current.Points.Length)
    $e.Start($script:Current)
    Set-Running $true
    Update-Status
}

function New-MelForm {
    $form = New-Object System.Windows.Forms.Form
    $form.SuspendLayout()
    $form.Text = 'MelAutoClicker'
    $formFont = New-Object System.Drawing.Font('Segoe UI', 9)
    $form.Font = $formFont
    $form.BackColor = [MelPalette]::Back
    $form.ForeColor = [MelPalette]::Fore
    $form.FormBorderStyle = 'FixedSingle'
    $form.MaximizeBox = $false
    $form.AutoScaleDimensions = New-Object System.Drawing.SizeF(96, 96)
    $form.AutoScaleMode = 'Dpi'
    $icoPath = if ($PSScriptRoot) { Join-Path $PSScriptRoot 'MelAutoClicker.ico' } else { '' }
    $script:AppIcon = if ($icoPath -and (Test-Path -LiteralPath $icoPath -PathType Leaf)) {
        try { New-Object System.Drawing.Icon($icoPath) } catch { [MelGfx]::CreateAppIcon() }
    } else {
        [MelGfx]::CreateAppIcon()
    }
    $form.Icon = $script:AppIcon

    $tips = New-Object System.Windows.Forms.ToolTip
    $tips.AutoPopDelay = 15000

    $inputs = New-Object System.Windows.Forms.Panel
    $inputs.BackColor = [MelPalette]::Back
    $inputs.ForeColor = [MelPalette]::Fore
    $inputs.Location = New-Object System.Drawing.Point(0, 0)
    $inputs.Size = New-Object System.Drawing.Size(460, 340)
    $form.Controls.Add($inputs)

    $change = { if (-not $script:Loading) { Clear-Notice; Update-Validation } }
    $script:OnFieldChange = $change

    $mkLabel = {
        param($parent, $text, $x, $y, $w, $h = 20, [switch]$Muted, [string]$Align = 'MiddleLeft')
        $l = New-Object System.Windows.Forms.Label
        $l.Text = $text
        $l.AutoSize = $false
        $l.TextAlign = $Align
        $l.BackColor = $parent.BackColor
        $l.ForeColor = if ($Muted) { [MelPalette]::Muted } else { [MelPalette]::Fore }
        $l.Location = New-Object System.Drawing.Point($x, $y)
        $l.Size = New-Object System.Drawing.Size($w, $h)
        $parent.Controls.Add($l)
        $l
    }

    $mkField = {
        param($parent, $name, $x, $y, $w, $h, $unit)
        $box = New-Object MelFieldBox
        $box.Location = New-Object System.Drawing.Point($x, $y)
        $box.Size = New-Object System.Drawing.Size($w, $h)
        $box.Unit = $unit
        $box.Input.Add_TextChanged($change)
        $parent.Controls.Add($box)
        $tips.SetToolTip($box, $script:FieldTips[$name])
        $tips.SetToolTip($box.Input, $script:FieldTips[$name])
        $box
    }

    $mkSeg = {
        param($parent, $name, $items, $x, $y, $w, $h)
        $seg = New-Object MelSegmented
        $seg.Items = [string[]]$items
        $seg.Location = New-Object System.Drawing.Point($x, $y)
        $seg.Size = New-Object System.Drawing.Size($w, $h)
        $seg.Add_SelectedIndexChanged($change)
        $parent.Controls.Add($seg)
        $tips.SetToolTip($seg, $script:FieldTips[$name])
        $seg
    }

    # --- Top Bar ---
    $profileBox = New-Object MelSelect
    $profileBox.Location = New-Object System.Drawing.Point(14, 12)
    $profileBox.Size = New-Object System.Drawing.Size(184, 26)
    $profileBox.Add_SelectedIndexChanged({
        if (-not $script:Loading -and $script:Ui.Profile.SelectedIndex -ge 0) { Invoke-ProfileSwitch ([string]$script:Ui.Profile.SelectedItem) }
    })
    $tips.SetToolTip($profileBox, 'Switch saved settings profile.')
    $inputs.Controls.Add($profileBox)

    $saveBtn = New-Object MelPillButton
    $saveBtn.Text = 'Save'
    $saveBtn.Location = New-Object System.Drawing.Point(204, 12)
    $saveBtn.Size = New-Object System.Drawing.Size(54, 26)
    $saveBtn.Add_Click({ Invoke-ProfileSave })
    $tips.SetToolTip($saveBtn, 'Save changes to the current profile.')
    $inputs.Controls.Add($saveBtn)

    $profileMenu = New-Object System.Windows.Forms.ContextMenuStrip
    $profileMenu.ShowImageMargin = $false
    $profileMenu.Renderer = New-Object System.Windows.Forms.ToolStripProfessionalRenderer (New-Object MelMenuColors ([MelPalette]::Surface), ([MelPalette]::Border), ([MelPalette]::BtnHover))
    $profileMenu.BackColor = [MelPalette]::Surface
    $profileMenu.ForeColor = [MelPalette]::Fore
    $miSaveAs = New-Object System.Windows.Forms.ToolStripMenuItem 'Save As...'
    $miSaveAs.ForeColor = [MelPalette]::Fore
    $miSaveAs.Add_Click({ Invoke-ProfileSaveAs })
    $miRename = New-Object System.Windows.Forms.ToolStripMenuItem 'Rename...'
    $miRename.ForeColor = [MelPalette]::Fore
    $miRename.Add_Click({ Invoke-ProfileRename })
    $miDelete = New-Object System.Windows.Forms.ToolStripMenuItem 'Delete'
    $miDelete.ForeColor = [MelPalette]::Fore
    $miDelete.Add_Click({ Invoke-ProfileDelete })
    [void]$profileMenu.Items.AddRange(@($miSaveAs, $miRename, (New-Object System.Windows.Forms.ToolStripSeparator), $miDelete))

    $menuBtn = New-Object MelPillButton
    $menuBtn.Text = [string][char]0x2026
    $menuBtn.Location = New-Object System.Drawing.Point(262, 12)
    $menuBtn.Size = New-Object System.Drawing.Size(34, 26)
    $menuBtn.Add_Click({ $script:Ui.ProfileMenu.Show($this, 0, $this.Height + 2) })
    $tips.SetToolTip($menuBtn, 'Save As, Rename, or Delete profile.')
    $inputs.Controls.Add($menuBtn)

    $topBtn = New-Object MelPillButton
    $topBtn.Text = 'On top'
    $topBtn.Location = New-Object System.Drawing.Point(382, 12)
    $topBtn.Size = New-Object System.Drawing.Size(64, 26)
    $topBtn.Add_Click({
        $on = -not [bool]$script:Store.AlwaysOnTop
        $script:Store.AlwaysOnTop = $on
        $script:Ui.Form.TopMost = $on
        Set-TogglePillStyle $script:Ui.Top $on
    })
    $tips.SetToolTip($topBtn, 'Keep this window above other windows.')
    $inputs.Controls.Add($topBtn)

    $fields = @{}

    # --- Card 1: Click & Timing ---
    $clickCard = New-Object MelCardPanel
    $clickCard.Location = New-Object System.Drawing.Point(14, 48)
    $clickCard.Size = New-Object System.Drawing.Size(432, 154)
    $inputs.Controls.Add($clickCard)

    $lBtn = & $mkLabel $clickCard 'Button' 14 16 92 20
    $tips.SetToolTip($lBtn, $script:FieldTips['Button'])
    $fields['Button'] = & $mkSeg $clickCard 'Button' @('Left', 'Right', 'Middle') 112 12 306 28

    $lType = & $mkLabel $clickCard 'Click' 14 50 92 20
    $tips.SetToolTip($lType, $script:FieldTips['IsDouble'])
    $fields['IsDouble'] = & $mkSeg $clickCard 'IsDouble' @('Single', 'Double') 112 46 306 28

    $lTime = & $mkLabel $clickCard 'Timing' 14 84 92 20
    $tips.SetToolTip($lTime, $script:FieldTips['RandomDelay'])
    $fields['RandomDelay'] = & $mkSeg $clickCard 'RandomDelay' @('Fixed', 'Random') 112 80 306 28

    $delayLabel = & $mkLabel $clickCard 'Delay' 14 118 92 20
    $tips.SetToolTip($delayLabel, $script:FieldTips['DelayMs'])
    $fields['DelayMs'] = & $mkField $clickCard 'DelayMs' 112 114 136 28 'ms'

    $rangeLabel = & $mkLabel $clickCard 'Range' 14 118 92 20
    $tips.SetToolTip($rangeLabel, $script:FieldTips['MinDelayMs'])
    $fields['MinDelayMs'] = & $mkField $clickCard 'MinDelayMs' 112 114 140 28 'ms'
    $rangeDash = & $mkLabel $clickCard 'to' 254 118 22 20 -Muted -Align 'MiddleCenter'
    $fields['MaxDelayMs'] = & $mkField $clickCard 'MaxDelayMs' 278 114 140 28 'ms'

    $rate = & $mkLabel $clickCard '' 254 119 164 20 -Muted -Align 'MiddleRight'

    # --- Card 2: Target ---
    $targetCard = New-Object MelCardPanel
    $targetCard.Location = New-Object System.Drawing.Point(14, 210)
    $targetCard.Size = New-Object System.Drawing.Size(432, 74)
    $inputs.Controls.Add($targetCard)

    $lPos = & $mkLabel $targetCard 'Target' 14 16 92 20
    $tips.SetToolTip($lPos, $script:FieldTips['PositionMode'])
    $fields['PositionMode'] = & $mkSeg $targetCard 'PositionMode' @('Cursor', 'Fixed point', 'Sequence') 112 12 306 28

    $cursorHint = & $mkLabel $targetCard 'Clicks wherever your mouse pointer is.' 112 46 306 18 -Muted

    $pointControls = @()
    $recordHint = & $mkLabel $targetCard 'Press F7 to record' 14 51 152 18 -Muted
    $pointControls += $recordHint

    $bx = 172
    $ptDefs = @(
        @{ T = 'Add';    W = 44; A = { Add-GridRow } },
        @{ T = 'Remove'; W = 60; A = { Remove-GridRow } },
        @{ T = 'Up';     W = 34; A = { Move-GridRow -1 } },
        @{ T = 'Down';   W = 46; A = { Move-GridRow 1 } },
        @{ T = 'Clear';  W = 46; A = { Clear-GridRows } }
    )
    foreach ($d in $ptDefs) {
        $b = New-Object MelPillButton
        $b.Text = $d.T
        $b.CornerRadius = 5
        $b.Location = New-Object System.Drawing.Point($bx, 48)
        $b.Size = New-Object System.Drawing.Size($d.W, 24)
        $b.Add_Click($d.A)
        $targetCard.Controls.Add($b)
        $pointControls += $b
        $bx += $d.W + 4
    }

    $moveLabel = & $mkLabel $targetCard 'Move' 14 168 92 20
    $tips.SetToolTip($moveLabel, $script:FieldTips['Movement'])
    $pointControls += $moveLabel
    $fields['Movement'] = & $mkSeg $targetCard 'Movement' @('Jump', 'Glide') 112 164 176 28
    $pointControls += $fields['Movement']
    $fields['GlideMs'] = & $mkField $targetCard 'GlideMs' 296 164 122 28 'ms'

    # --- Collapsible More options ---
    $moreBtn = New-Object MelPillButton
    $moreBtn.FillColor = [MelPalette]::Surface
    $moreBtn.Text = ([char]0x25B8 + '  More options')
    $moreBtn.TextAlignLeft = $true
    $moreBtn.CornerRadius = 7
    $moreBtn.Location = New-Object System.Drawing.Point(14, 292)
    $moreBtn.Size = New-Object System.Drawing.Size(432, 30)
    $moreBtn.Add_Click({
        $script:MoreOpen = -not [bool]$script:MoreOpen
        Update-Layout
        Update-MoreSummary
    })
    $tips.SetToolTip($moreBtn, 'Start timer, limits, hold time, jitter, cursor safety, and hotkeys.')
    $inputs.Controls.Add($moreBtn)

    $moreCard = New-Object MelCardPanel
    $moreCard.Location = New-Object System.Drawing.Point(14, 328)
    $moreCard.Size = New-Object System.Drawing.Size(432, 120)
    $moreCard.Visible = $false
    $inputs.Controls.Add($moreCard)

    $lStart = & $mkLabel $moreCard 'Start timer' 14 16 88 20
    $tips.SetToolTip($lStart, $script:FieldTips['StartTimerSec'])
    $fields['StartTimerSec'] = & $mkField $moreCard 'StartTimerSec' 104 12 100 28 's'

    $lHold = & $mkLabel $moreCard 'Button hold' 224 16 88 20
    $tips.SetToolTip($lHold, $script:FieldTips['HoldMs'])
    $fields['HoldMs'] = & $mkField $moreCard 'HoldMs' 314 12 104 28 'ms'

    $lDur = & $mkLabel $moreCard 'Duration' 14 50 88 20
    $tips.SetToolTip($lDur, $script:FieldTips['DurationSec'])
    $fields['DurationSec'] = & $mkField $moreCard 'DurationSec' 104 46 100 28 's'

    $lMax = & $mkLabel $moreCard 'Max clicks' 224 50 88 20
    $tips.SetToolTip($lMax, $script:FieldTips['MaxClicks'])
    $fields['MaxClicks'] = & $mkField $moreCard 'MaxClicks' 314 46 104 28 ''

    $morePointControls = @()
    $jitterLabel = & $mkLabel $moreCard 'Jitter' 14 84 88 20
    $tips.SetToolTip($jitterLabel, $script:FieldTips['JitterPx'])
    $fields['JitterPx'] = & $mkField $moreCard 'JitterPx' 104 80 100 28 'px'
    $morePointControls += @($jitterLabel, $fields['JitterPx'])

    $stopMove = New-Object MelCheckBox
    $stopMove.Text = 'Stop on mouse move'
    $stopMove.Location = New-Object System.Drawing.Point(224, 83)
    $stopMove.Size = New-Object System.Drawing.Size(194, 22)
    $stopMove.Add_CheckedChanged($change)
    $tips.SetToolTip($stopMove, $script:FieldTips['StopOnManualMove'])
    $moreCard.Controls.Add($stopMove)
    $fields['StopOnManualMove'] = $stopMove
    $morePointControls += $stopMove

    $restoreCur = New-Object MelCheckBox
    $restoreCur.Text = 'Restore cursor after each click'
    $restoreCur.Location = New-Object System.Drawing.Point(14, 113)
    $restoreCur.Size = New-Object System.Drawing.Size(390, 22)
    $restoreCur.Add_CheckedChanged($change)
    $tips.SetToolTip($restoreCur, $script:FieldTips['RestoreCursor'])
    $moreCard.Controls.Add($restoreCur)
    $fields['RestoreCursor'] = $restoreCur
    $morePointControls += $restoreCur

    $startKeyLabel = & $mkLabel $moreCard 'Start / Stop' 14 85 88 20
    $recordKeyLabel = & $mkLabel $moreCard 'Record key' 224 85 88 20
    $keyBoxes = @{}
    foreach ($kd in @(@('StartStopKey', 104, 100, 'Starts or stops a run from any app. F1 to F24, except F12.'),
                      @('RecordKey',    314, 104, 'Records the cursor position as a point. F1 to F24, except F12.'))) {
        $c = New-Object MelSelect
        foreach ($vk in $script:HotkeyVks) { [void]$c.Items.Add((Get-KeyName $vk)) }
        $c.Location = New-Object System.Drawing.Point($kd[1], 81)
        $c.Size = New-Object System.Drawing.Size($kd[2], 26)
        $tips.SetToolTip($c, $kd[3])
        $moreCard.Controls.Add($c)
        $keyBoxes[$kd[0]] = $c
    }
    $keyBoxes.StartStopKey.Add_SelectedIndexChanged({ if (-not $script:Loading) { Select-Hotkey 'StartStopKey' } })
    $keyBoxes.RecordKey.Add_SelectedIndexChanged({ if (-not $script:Loading) { Select-Hotkey 'RecordKey' } })

    # --- Primary Start/Stop Button ---
    $button = New-Object MelPillButton
    $button.Text = 'Start'
    $btnFont = New-Object System.Drawing.Font('Segoe UI', 10, [System.Drawing.FontStyle]::Bold)
    $button.Font = $btnFont
    $button.CornerRadius = 8
    $button.HasBorder = $false
    $button.Location = New-Object System.Drawing.Point(14, 332)
    $button.Size = New-Object System.Drawing.Size(432, 38)
    $button.Add_Click({ Toggle-Run })
    $form.Controls.Add($button)

    # --- Custom Status Footer ---
    $statusBar = New-Object MelStatusBar
    $statusBar.Location = New-Object System.Drawing.Point(0, 380)
    $statusBar.Size = New-Object System.Drawing.Size(460, 28)
    $form.Controls.Add($statusBar)

    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 250
    if ($script:Engine) { $statusBar.AttachRunTimer($timer, $script:Engine, [Action]{ Update-Status }) }
    $posTimer = New-Object System.Windows.Forms.Timer
    $posTimer.Interval = 100
    $statusBar.AttachPosTimer($posTimer)

    $form.ClientSize = New-Object System.Drawing.Size(460, 408)
    $form.ResumeLayout($false)

    $script:Ui = @{
        Form = $form; Inputs = $inputs; Fields = $fields; Button = $button; StatusBar = $statusBar; Timer = $timer; Grid = $null
        Profile = $profileBox; ProfileMenu = $profileMenu; Rename = $miRename; Delete = $miDelete
        Keys = $keyBoxes; Top = $topBtn; Tips = $tips; Rate = $rate; PosTimer = $posTimer
        ClickCard = $clickCard; TargetCard = $targetCard; MoreBtn = $moreBtn; MoreCard = $moreCard
        DelayLabel = $delayLabel; RangeLabel = $rangeLabel; RangeDash = $rangeDash
        CursorHint = $cursorHint; RecordHint = $recordHint; PointControls = $pointControls; MorePointControls = $morePointControls
        StartKeyLabel = $startKeyLabel; RecordKeyLabel = $recordKeyLabel
        FormFont = $formFont; ButtonFont = $btnFont
    }
    $script:Running = $false
    $script:Loading = $false
    $script:InDialog = $false
    $script:Closing = $false
    $script:MoreOpen = $false
    $script:PendingPoints = $null
    $script:Shown = @{}
    $script:LayoutSig = $null
    $script:RunBtnSig = $null
    $script:Hotkeys = $null
    $script:HotkeyNote = ''
    Clear-Notice
    $script:KeyFailed = @{ StartStopKey = $false; RecordKey = $false }
    $script:Store = Read-MelProfileStore -Path $script:ProfilePath
    $script:ActiveProfile = $script:Store.LastProfile
    Update-ProfileBar
    if ($script:Store.Notice) { Set-Notice $script:Store.Notice 'Error' }
    if ($script:Store.AlwaysOnTop) {
        $form.TopMost = $true
        Set-TogglePillStyle $topBtn $true
    }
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
        if ($script:HotkeyNote) {
            $script:MoreOpen = $true
            Update-Validation
        }
        [MelDark]::SetTitleBar($script:Ui.Form.Handle, $true)
        [GC]::Collect()
        [GC]::WaitForPendingFinalizers()
        [GC]::Collect()
        [MelNative]::TrimWorkingSet()
    })
    $form.Add_Resize({ Update-PosTimer })
    $form.Add_FormClosing({
        $script:Closing = $true
        $script:Ui.Timer.Stop()
        $script:Ui.PosTimer.Stop()
        if ($script:Hotkeys) { $script:Hotkeys.ReleaseAll(); $script:Hotkeys = $null }
        if ($script:Engine) {
            $script:Engine.Stop()
            [void]$script:Engine.Join(200)
        }
        Save-OnClose
    })
    $form.Add_Disposed({
        if ($script:AppIcon) { $script:AppIcon.Dispose(); $script:AppIcon = $null }
        if ($script:Ui) {
            foreach ($k in 'Timer', 'PosTimer', 'Tips', 'ProfileMenu', 'FormFont', 'ButtonFont') {
                if ($script:Ui[$k]) { $script:Ui[$k].Dispose(); $script:Ui[$k] = $null }
            }
        }
        [MelPalette]::Dispose()
    })
    $form
}

function Add-MelUiType {
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    if ('MelHotkeyWindow' -as [type]) { return }
    $refs = @('System.Windows.Forms', 'System.Drawing')
    if ($PSVersionTable.PSEdition -eq 'Core') {
        $refs += 'System.Windows.Forms.Primitives', 'System.Drawing.Common', 'System.Drawing.Primitives',
            'System.ComponentModel.Primitives', 'System.Runtime', 'System.Threading', 'System.Threading.Thread',
            'System.Collections', 'System.Runtime.InteropServices'
        $seen = @{}
        foreach ($a in [AppDomain]::CurrentDomain.GetAssemblies()) {
            $an = $a.GetName().Name
            if ($an -like 'System.Private.Windows.*' -and $a.Location -and -not $seen.ContainsKey($an)) {
                $seen[$an] = $true
                $refs += $a.Location
            }
        }
        $dirs = @([System.Windows.Forms.Form].Assembly.Location, [System.Drawing.Bitmap].Assembly.Location) |
            Where-Object { $_ } | ForEach-Object { [IO.Path]::GetDirectoryName($_) }
        if ($PSHOME) { $dirs += $PSHOME }
        foreach ($d in ($dirs | Select-Object -Unique)) {
            foreach ($f in (Get-ChildItem -LiteralPath $d -Filter 'System.Private.Windows.*.dll' -File -ErrorAction SilentlyContinue)) {
                $an = [IO.Path]::GetFileNameWithoutExtension($f.Name)
                if (-not $seen.ContainsKey($an)) {
                    $seen[$an] = $true
                    $refs += $f.FullName
                }
            }
        }
    }
    if ('MelNative' -as [type]) {
        $usings = "using System;`nusing System.Diagnostics;`nusing System.Threading;`nusing System.Runtime.InteropServices;`nusing System.Collections.Generic;`n"
        Add-Type -TypeDefinition ($usings + $script:MelUiSource) -ReferencedAssemblies $refs
    } else {
        Add-Type -TypeDefinition ($script:MelCoreSource + "`n" + $script:MelUiSource) -ReferencedAssemblies $refs
    }
}

try {
    if ($UiCheck) {
        Add-MelUiType
        Write-Host 'UI types compiled.'
        exit 0
    }

    if ($SelfTest -or $DryRun) {
        if (-not ('MelNative' -as [type])) {
            Add-Type -TypeDefinition ($script:MelCoreSource + "`n" + $script:MelTestSource)
        } elseif (-not ('MelFakeInput' -as [type])) {
            $loc = [MelNative].Assembly.Location
            if (-not $loc) { throw 'Run -SelfTest or -DryRun in a new PowerShell session.' }
            $usings = "using System;`nusing System.Diagnostics;`nusing System.Threading;`nusing System.Collections.Generic;`n"
            Add-Type -TypeDefinition ($usings + $script:MelTestSource) -ReferencedAssemblies @($loc)
        }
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
        $alreadyRunning = $false
        $script:Mutex = $null
        try {
            $script:Mutex = [System.Threading.Mutex]::new($true, 'Local\MelAutoClicker', [ref]$created)
            $alreadyRunning = -not $created
        } catch [System.UnauthorizedAccessException] {
            $alreadyRunning = $true
        }
        if ($alreadyRunning) {
            if ($script:Mutex) { $script:Mutex.Dispose(); $script:Mutex = $null }
            Show-MelBox 'MelAutoClicker is already running.' 'Information'
            exit 0
        }
        try {
            Add-MelUiType
            $script:MelCoreSource = $null
            $script:MelUiSource = $null
            $script:MelTestSource = $null
            [MelNative]::SetDpiAware()
            [System.Windows.Forms.Application]::EnableVisualStyles()
            # This fails if the thread already made a window, e.g. a second run in the same console.
            # The ThreadException handler below then sends UI errors to the fatal path instead.
            try {
                [System.Windows.Forms.Application]::SetUnhandledExceptionMode([System.Windows.Forms.UnhandledExceptionMode]::ThrowException)
            } catch [System.InvalidOperationException] {}
            $script:ProfilePath = Get-MelProfilePath
            $script:Engine = New-Object MelEngine (New-Object MelNative)
            $script:FatalError = $null
            $onThreadException = [System.Threading.ThreadExceptionEventHandler]{
                param($sender, $ea)
                if ($null -eq $script:FatalError) { $script:FatalError = $ea.Exception }
                [System.Windows.Forms.Application]::ExitThread()
            }
            [System.Windows.Forms.Application]::add_ThreadException($onThreadException)
            try {
                [System.Windows.Forms.Application]::Run((New-MelForm))
            } finally {
                [System.Windows.Forms.Application]::remove_ThreadException($onThreadException)
            }
            if ($null -ne $script:FatalError) { throw $script:FatalError }
        } finally {
            if ($script:Mutex) {
                try { $script:Mutex.ReleaseMutex() } catch {}
                $script:Mutex.Dispose()
                $script:Mutex = $null
            }
        }
    }
} catch {
    if ($SelfTest -or $DryRun -or $UiCheck) {
        [Console]::Error.WriteLine($_.Exception.Message)
        exit 1
    }
    $detail = ($_ | Out-String).Trim()
    if ($detail.Length -gt 1500) { $detail = $detail.Substring(0, 1500) + '...' }
    Stop-MelOnFatal
    try { Show-MelBox $detail 'Error' } catch {}
    exit 1
}
