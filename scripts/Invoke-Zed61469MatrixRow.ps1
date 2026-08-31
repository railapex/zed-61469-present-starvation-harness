[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string] $BinaryPath,

    [Parameter(Mandatory)]
    [ValidatePattern('^[A-Za-z][A-Za-z0-9_-]{0,15}$')]
    [string] $Row,

    [Parameter(Mandatory)]
    [ValidatePattern('^[0-9a-fA-F]{40}$')]
    [string] $ProductionSha,

    [Parameter(Mandatory)]
    [ValidatePattern('^[0-9a-fA-F]{40}$')]
    [string] $EvidenceSha,

    [Parameter(Mandatory)]
    [ValidatePattern('^[0-9a-fA-F]{64}$')]
    [string] $ExpectedBinarySha256,

    [Parameter(Mandatory)]
    [string] $PresentMonPath,

    [Parameter(Mandatory)]
    [ValidatePattern('^[0-9a-fA-F]{64}$')]
    [string] $ExpectedPresentMonSha256,

    [Parameter(Mandatory)]
    [string] $ArtifactRoot,

    [switch] $ProfilerOracle,

    [switch] $MousePostedPhase,

    [ValidateSet(1, 8)]
    [int] $MouseRateKhz = 1,

    [switch] $StrictCandidate
)

$ErrorActionPreference = 'Stop'

if ($PSVersionTable.PSVersion.Major -lt 7) {
    throw 'Run this script with pwsh 7 or later, not Windows PowerShell.'
}
if (-not [Environment]::UserInteractive) {
    throw 'The matrix fixture must run in an interactive Windows session.'
}
$Row = $Row.ToUpperInvariant()
$mousePhaseName = "mouse_input_${MouseRateKhz}khz_no_coalesce"
$mouseFloodPhaseName = "${mousePhaseName}_posted_flood"
$minimumMouseRateHz = if ($MouseRateKhz -eq 1) { 800.0 } else { 6400.0 }

$resolvedBinary = (Resolve-Path -LiteralPath $BinaryPath -ErrorAction Stop).Path
$binaryName = [IO.Path]::GetFileName($resolvedBinary)
if ($binaryName -ine 'present_starvation.exe') {
    throw "Refusing unexpected fixture executable: $resolvedBinary"
}
$actualBinarySha256 = (Get-FileHash -LiteralPath $resolvedBinary -Algorithm SHA256).Hash.ToLowerInvariant()
if ($actualBinarySha256 -ine $ExpectedBinarySha256) {
    throw "Fixture SHA-256 mismatch: expected $ExpectedBinarySha256, got $actualBinarySha256"
}
$pdbPath = [IO.Path]::ChangeExtension($resolvedBinary, '.pdb')
if (-not (Test-Path -LiteralPath $pdbPath -PathType Leaf)) {
    throw "Matching staged PDB is missing: $pdbPath"
}
if (Test-Path -LiteralPath $ArtifactRoot) {
    throw "Artifact root already exists: $ArtifactRoot"
}

$existingPresentMon = @(Get-Process -Name 'PresentMon' -ErrorAction SilentlyContinue)
if ($existingPresentMon.Count -ne 0) {
    $presentMonProcessIds = $existingPresentMon | ForEach-Object Id
    throw "PresentMon is already running (PID $($presentMonProcessIds -join ', ')); refusing an ambiguous capture."
}

$resolvedPresentMon = (Resolve-Path -LiteralPath $PresentMonPath -ErrorAction Stop).Path
if ([IO.Path]::GetFileName($resolvedPresentMon) -ine 'presentmon.exe') {
    throw "Refusing unexpected PresentMon executable: $resolvedPresentMon"
}
$actualPresentMonSha256 = (Get-FileHash -LiteralPath $resolvedPresentMon -Algorithm SHA256).Hash.ToLowerInvariant()
if ($actualPresentMonSha256 -ine $ExpectedPresentMonSha256) {
    throw "PresentMon SHA-256 mismatch: expected $ExpectedPresentMonSha256, got $actualPresentMonSha256"
}
New-Item -ItemType Directory -Path $ArtifactRoot -Force | Out-Null
$resolvedArtifactRoot = (Resolve-Path -LiteralPath $ArtifactRoot).Path
$eventLogPath = Join-Path $resolvedArtifactRoot 'harness-events.jsonl'
$startSignalPath = Join-Path $resolvedArtifactRoot 'workload-start.signal'
$presentMonCsvPath = Join-Path $resolvedArtifactRoot 'presentmon.csv'
$presentMonStdoutPath = Join-Path $resolvedArtifactRoot 'presentmon.stdout.log'
$presentMonStderrPath = Join-Path $resolvedArtifactRoot 'presentmon.stderr.log'
$fixtureStdoutPath = Join-Path $resolvedArtifactRoot 'fixture.stdout.log'
$fixtureStderrPath = Join-Path $resolvedArtifactRoot 'fixture.stderr.log'
$manifestPath = Join-Path $resolvedArtifactRoot 'manifest.json'

if (-not ('Zed61469Matrix.NativeWindow' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;

namespace Zed61469Matrix {
    public static class NativeWindow {
        public delegate bool EnumWindowsCallback(IntPtr window, IntPtr parameter);

        [StructLayout(LayoutKind.Sequential)]
        private struct Point {
            public int X;
            public int Y;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct KeyboardInput {
            public ushort VirtualKey;
            public ushort ScanCode;
            public uint Flags;
            public uint Time;
            public UIntPtr ExtraInfo;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct MouseInput {
            public int X;
            public int Y;
            public uint MouseData;
            public uint Flags;
            public uint Time;
            public UIntPtr ExtraInfo;
        }

        [StructLayout(LayoutKind.Explicit)]
        private struct InputUnion {
            [FieldOffset(0)] public KeyboardInput Keyboard;
            [FieldOffset(0)] public MouseInput Mouse;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct Input {
            public uint Type;
            public InputUnion Union;
        }

        [DllImport("user32.dll")]
        private static extern bool EnumWindows(EnumWindowsCallback callback, IntPtr parameter);

        [DllImport("user32.dll")]
        private static extern IntPtr GetForegroundWindow();

        [DllImport("user32.dll")]
        private static extern uint GetWindowThreadProcessId(IntPtr window, out uint processId);

        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        private static extern int GetClassName(IntPtr window, StringBuilder className, int maximumCount);

        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        private static extern int GetWindowText(IntPtr window, StringBuilder title, int maximumCount);

        [DllImport("user32.dll")]
        private static extern bool SetForegroundWindow(IntPtr window);

        [DllImport("user32.dll", SetLastError = true)]
        private static extern bool GetCursorPos(out Point point);

        [DllImport("user32.dll", SetLastError = true)]
        private static extern bool SetCursorPos(int x, int y);

        [DllImport("user32.dll")]
        private static extern short GetAsyncKeyState(int virtualKey);

        [DllImport("user32.dll", SetLastError = true)]
        private static extern uint SendInput(uint count, Input[] inputs, int size);

        public static IntPtr FindGpuiWindow(uint targetProcessId) {
            IntPtr result = IntPtr.Zero;
            EnumWindows((window, parameter) => {
                uint processId;
                GetWindowThreadProcessId(window, out processId);
                if (processId != targetProcessId) {
                    return true;
                }

                var className = new StringBuilder(256);
                GetClassName(window, className, className.Capacity);
                if (className.ToString() != "Zed::Window") {
                    return true;
                }

                result = window;
                return false;
            }, IntPtr.Zero);
            return result;
        }

        public static uint ForegroundProcessId() {
            uint processId;
            GetWindowThreadProcessId(GetForegroundWindow(), out processId);
            return processId;
        }

        public static bool IsForeground(IntPtr window) {
            return window != IntPtr.Zero && GetForegroundWindow() == window;
        }

        public static string ReadTitle(IntPtr window) {
            var title = new StringBuilder(1024);
            GetWindowText(window, title, title.Capacity);
            return title.ToString();
        }

        public static bool RequestForeground(IntPtr window) {
            return SetForegroundWindow(window);
        }

        public static int[] CaptureInputBaseline() {
            Point point;
            if (!GetCursorPos(out point)) {
                throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(), "GetCursorPos failed");
            }
            bool aDown = (GetAsyncKeyState(0x41) & 0x8000) != 0;
            return new int[] { point.X, point.Y, aDown ? 1 : 0 };
        }

        public static int InputStructureSize() {
            return Marshal.SizeOf(typeof(Input));
        }

        public static int[] RestoreInputBaseline(int cursorX, int cursorY) {
            const uint InputKeyboard = 1;
            const uint KeyEventKeyUp = 0x0002;
            var input = new Input {
                Type = InputKeyboard,
                Union = new InputUnion {
                    Keyboard = new KeyboardInput {
                        VirtualKey = 0x41,
                        Flags = KeyEventKeyUp
                    }
                }
            };
            uint sent = SendInput(1, new Input[] { input }, Marshal.SizeOf(typeof(Input)));
            int sendError = sent == 1 ? 0 : Marshal.GetLastWin32Error();
            bool cursorSet = SetCursorPos(cursorX, cursorY);
            int cursorError = cursorSet ? 0 : Marshal.GetLastWin32Error();
            Point current;
            bool cursorRead = GetCursorPos(out current);
            int readError = cursorRead ? 0 : Marshal.GetLastWin32Error();
            bool aIsUp = (GetAsyncKeyState(0x41) & 0x8000) == 0;
            bool cursorExact = cursorRead && current.X == cursorX && current.Y == cursorY;
            bool verified = sent == 1 && cursorSet && cursorExact && aIsUp;
            return new int[] {
                (int)sent, sendError, cursorSet ? 1 : 0, cursorError,
                cursorRead ? 1 : 0, readError, current.X, current.Y,
                aIsUp ? 1 : 0, cursorExact ? 1 : 0, verified ? 1 : 0
            };
        }
    }
}
'@
}
$expectedInputStructureSize = if ([IntPtr]::Size -eq 8) { 40 } else { 28 }
if ([Zed61469Matrix.NativeWindow]::InputStructureSize() -ne $expectedInputStructureSize) {
    throw 'Win32 INPUT layout mismatch; forced-kill input restoration is unsafe.'
}

function Convert-QpcEventToMilliseconds {
    param([Parameter(Mandatory)] $Event)

    if ($null -eq $Event.qpc_ticks -or $null -eq $Event.qpc_frequency) {
        throw "Event '$($Event.kind)' is missing QPC data."
    }
    $frequency = [double] $Event.qpc_frequency
    if ($frequency -le 0) {
        throw "Event '$($Event.kind)' has invalid QPC frequency $frequency."
    }
    ([double] $Event.qpc_ticks * 1000.0) / $frequency
}

function Convert-ElapsedEventToMilliseconds {
    param([Parameter(Mandatory)] $Event)

    if ($null -eq $Event.elapsed_us) {
        throw "Event '$($Event.kind)' is missing elapsed_us."
    }
    [double] $Event.elapsed_us / 1000.0
}

function Get-Percentile {
    param(
        [Parameter(Mandatory)] [double[]] $Values,
        [Parameter(Mandatory)] [ValidateRange(0.0, 1.0)] [double] $Percentile
    )

    if ($Values.Count -eq 0) {
        return $null
    }
    $sorted = @($Values | Sort-Object)
    if ($sorted.Count -eq 1) {
        return [double] $sorted[0]
    }
    $position = $Percentile * ($sorted.Count - 1)
    $lowerIndex = [Math]::Floor($position)
    $upperIndex = [Math]::Ceiling($position)
    if ($lowerIndex -eq $upperIndex) {
        return [double] $sorted[$lowerIndex]
    }
    $weight = $position - $lowerIndex
    ([double] $sorted[$lowerIndex] * (1.0 - $weight)) +
        ([double] $sorted[$upperIndex] * $weight)
}

function Get-EventCountGate {
    param(
        [Parameter(Mandatory)] [object[]] $Events,
        [Parameter(Mandatory)] [string] $Kind,
        [string] $Phase,
        [Parameter(Mandatory)] [Collections.IDictionary] $Gates
    )

    $matching = @($Events | Where-Object {
        $_.kind -eq $Kind -and ([string]::IsNullOrWhiteSpace($Phase) -or $_.phase -eq $Phase)
    })
    $gateName = if ([string]::IsNullOrWhiteSpace($Phase)) {
        "event_count_$Kind"
    } else {
        "event_count_${Kind}_$Phase"
    }
    $Gates[$gateName] = $matching.Count -eq 1
    if ($matching.Count -eq 1) {
        return $matching[0]
    }
    return $null
}

function Get-ProcessInterval {
    param(
        [Parameter(Mandatory)] $StartEvent,
        [Parameter(Mandatory)] $StopEvent,
        [Parameter(Mandatory)] [double] $DurationMilliseconds
    )

    $startTimes = $StartEvent.process_times_100ns
    $stopTimes = $StopEvent.process_times_100ns
    if ($null -eq $startTimes -or $null -eq $stopTimes -or $DurationMilliseconds -le 0) {
        return [ordered]@{
            available = $false
            cpu_milliseconds = $null
            average_logical_cores = $null
        }
    }
    $kernelDelta = [int64] $stopTimes.kernel - [int64] $startTimes.kernel
    $userDelta = [int64] $stopTimes.user - [int64] $startTimes.user
    if ($kernelDelta -lt 0 -or $userDelta -lt 0) {
        return [ordered]@{
            available = $false
            cpu_milliseconds = $null
            average_logical_cores = $null
        }
    }
    $cpuMilliseconds = ($kernelDelta + $userDelta) / 10000.0
    [ordered]@{
        available = $true
        kernel_milliseconds = [Math]::Round($kernelDelta / 10000.0, 3)
        user_milliseconds = [Math]::Round($userDelta / 10000.0, 3)
        cpu_milliseconds = [Math]::Round($cpuMilliseconds, 3)
        average_logical_cores = [Math]::Round($cpuMilliseconds / $DurationMilliseconds, 4)
    }
}

function Get-ForegroundSnapshot {
    param(
        [Parameter(Mandatory)] $Event,
        [Parameter(Mandatory)] [int] $TargetPid,
        [Parameter(Mandatory)] [int64] $TargetHwnd
    )

    $foregroundPid = [int] $Event.foreground_pid
    $foregroundHwnd = [int64] $Event.foreground_hwnd
    [ordered]@{
        hwnd = $foregroundHwnd
        pid = $foregroundPid
        exact_target = $foregroundPid -eq $TargetPid -and $foregroundHwnd -eq $TargetHwnd
    }
}

function Get-PresentTimes {
    param(
        [Parameter(Mandatory)] [string] $CsvPath,
        [Parameter(Mandatory)] [int] $TargetPid
    )

    if (-not (Test-Path -LiteralPath $CsvPath -PathType Leaf)) {
        throw "PresentMon CSV is missing: $CsvPath"
    }
    $rows = @(Import-Csv -LiteralPath $CsvPath)
    if ($rows.Count -eq 0) {
        throw "PresentMon CSV has no rows: $CsvPath"
    }
    $columnNames = @($rows[0].PSObject.Properties.Name)
    $requiredColumns = @(
        'Application', 'ProcessID', 'SwapChainAddress', 'PresentRuntime',
        'PresentMode', 'CPUStartQPCTime'
    )
    $missingColumns = @($requiredColumns | Where-Object { $columnNames -cnotcontains $_ })
    if ($missingColumns.Count -ne 0) {
        throw "PresentMon CSV is missing required columns: $($missingColumns -join ', ')"
    }

    $times = [Collections.Generic.List[double]]::new()
    $applications = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $swapChains = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $runtimes = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $presentModes = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $previousTime = $null
    for ($rowIndex = 0; $rowIndex -lt $rows.Count; $rowIndex++) {
        $row = $rows[$rowIndex]
        $application = [string] $row.Application
        if ($application -ine 'present_starvation.exe' -and $application -ine '<unknown>') {
            throw "PresentMon row $rowIndex has unexpected application '$($row.Application)'."
        }
        $null = $applications.Add($application)
        $parsedPid = 0
        if (
            -not [int]::TryParse(
                [string] $row.ProcessID,
                [Globalization.NumberStyles]::Integer,
                [Globalization.CultureInfo]::InvariantCulture,
                [ref] $parsedPid
            ) -or
            $parsedPid -ne $TargetPid
        ) {
            throw "PresentMon row $rowIndex has invalid or unexpected ProcessID '$($row.ProcessID)'."
        }
        foreach ($field in @('SwapChainAddress', 'PresentRuntime', 'PresentMode')) {
            if ([string]::IsNullOrWhiteSpace([string] $row.$field)) {
                throw "PresentMon row $rowIndex has an empty $field."
            }
        }
        $null = $swapChains.Add([string] $row.SwapChainAddress)
        $null = $runtimes.Add([string] $row.PresentRuntime)
        $null = $presentModes.Add([string] $row.PresentMode)

        $parsedTime = 0.0
        if (
            -not [double]::TryParse(
                [string] $row.CPUStartQPCTime,
                [Globalization.NumberStyles]::Float,
                [Globalization.CultureInfo]::InvariantCulture,
                [ref] $parsedTime
            ) -or
            [double]::IsNaN($parsedTime) -or
            [double]::IsInfinity($parsedTime)
        ) {
            throw "PresentMon row $rowIndex has invalid CPUStartQPCTime '$($row.CPUStartQPCTime)'."
        }
        if ($null -ne $previousTime -and $parsedTime -le [double] $previousTime) {
            throw "PresentMon CPUStartQPCTime is not strictly increasing at row ${rowIndex}: $parsedTime after $previousTime."
        }
        $times.Add($parsedTime)
        $previousTime = $parsedTime
    }
    if ($times.Count -ne $rows.Count) {
        throw "PresentMon parser retained $($times.Count) of $($rows.Count) rows."
    }
    if ($swapChains.Count -ne 1) {
        throw "PresentMon CSV contains $($swapChains.Count) swap chains; expected exactly one: $(@($swapChains) -join ', ')"
    }
    if ($runtimes.Count -ne 1) {
        throw "PresentMon CSV contains $($runtimes.Count) runtimes; expected exactly one: $(@($runtimes) -join ', ')"
    }
    [ordered]@{
        rows = $rows.Count
        parsed_rows = $times.Count
        qpc_column = 'CPUStartQPCTime'
        process_id_column = 'ProcessID'
        applications = @($applications | Sort-Object)
        swap_chain = @($swapChains)[0]
        present_runtime = @($runtimes)[0]
        present_modes = @($presentModes | Sort-Object)
        timestamps_finite = $true
        timestamps_strictly_increasing = $true
        times = [double[]] $times.ToArray()
    }
}

function Get-ProfilerPresentTimes {
    param([Parameter(Mandatory)] [Collections.IDictionary] $SampleEvents)

    $times = [Collections.Generic.List[double]]::new()
    $phaseCounts = [ordered]@{}
    $phaseBounds = [ordered]@{}
    $previousTime = $null
    $expectedWindowId = $null
    $profilerPhases = @(
        'control',
        'key_input_60hz',
        'key_dispatch_60hz_posted_flood',
        $mousePhaseName,
        'posted_only'
    )
    if ($MousePostedPhase) {
        $profilerPhases = @(
            $profilerPhases[0..3]
            $mouseFloodPhaseName
            $profilerPhases[4]
        )
    }
    foreach ($phase in $profilerPhases) {
        $sample = $SampleEvents[$phase]
        if ($null -eq $sample) {
            throw "GPUI profiler samples are missing phase '$phase'."
        }
        if ([string] $sample.phase -cne $phase) {
            throw "GPUI profiler sample phase '$($sample.phase)' does not match '$phase'."
        }
        if ([string] $sample.oracle -cne 'gpui_window_present_attempt') {
            throw "GPUI profiler phase '$phase' has unexpected oracle '$($sample.oracle)'."
        }
        if ([string] $sample.clock -cne 'std_instant_elapsed_us') {
            throw "GPUI profiler phase '$phase' has unexpected clock '$($sample.clock)'."
        }
        $starts = @($sample.present_start_elapsed_us)
        $ends = @($sample.present_end_elapsed_us)
        $declaredCount = [int] $sample.present_count
        if ($declaredCount -lt 0) {
            throw "GPUI profiler phase '$phase' declared a negative present count."
        }
        if ($starts.Count -ne $declaredCount -or $ends.Count -ne $declaredCount) {
            throw "GPUI profiler phase '$phase' declared $declaredCount presents but serialized $($starts.Count) starts and $($ends.Count) ends."
        }
        if (-not [bool] $sample.timestamps_strictly_increasing) {
            throw "GPUI profiler timestamps are not strictly increasing in phase '$phase'."
        }
        $phaseStartUs = [int64] $sample.phase_start_elapsed_us
        $phaseStopUs = [int64] $sample.phase_stop_elapsed_us
        if ($phaseStopUs -le $phaseStartUs) {
            throw "GPUI profiler phase '$phase' has invalid boundaries $phaseStartUs to $phaseStopUs."
        }
        $windowId = [int64] $sample.window_id
        if ($windowId -le 0) {
            throw "GPUI profiler phase '$phase' has invalid window ID '$($sample.window_id)'."
        }
        if ($null -eq $expectedWindowId) {
            $expectedWindowId = $windowId
        } elseif ($windowId -ne $expectedWindowId) {
            throw "GPUI profiler phase '$phase' changed window ID from $expectedWindowId to $windowId."
        }
        for ($index = 0; $index -lt $starts.Count; $index++) {
            $startUs = [int64] $starts[$index]
            $endUs = [int64] $ends[$index]
            if ($startUs -lt $phaseStartUs -or $startUs -ge $phaseStopUs -or $endUs -lt $startUs) {
                throw "GPUI profiler phase '$phase' contains an out-of-bounds timestamp at index $index."
            }
            $timeMs = $startUs / 1000.0
            if ($null -ne $previousTime -and $timeMs -le [double] $previousTime) {
                throw "GPUI profiler timestamps are not globally increasing at phase '$phase' index ${index}: $timeMs after $previousTime."
            }
            $times.Add($timeMs)
            $previousTime = $timeMs
        }
        if ($phase -eq 'control' -and $declaredCount -lt 3) {
            throw "GPUI profiler control phase recorded only $declaredCount present attempts."
        }
        $phaseCounts[$phase] = $declaredCount
        $phaseBounds[$phase] = [ordered]@{
            start_elapsed_ms = [double] $phaseStartUs / 1000.0
            stop_elapsed_ms = [double] $phaseStopUs / 1000.0
        }
    }

    [ordered]@{
        rows = $times.Count
        parsed_rows = $times.Count
        clock = 'fixture_elapsed_microseconds'
        oracle = 'gpui_window_present_attempt'
        oracle_limitation = 'GPUI Window::present platform-draw attempt; not proof of DXGI Present success'
        window_id = $expectedWindowId
        phase_counts = $phaseCounts
        phase_bounds = $phaseBounds
        timestamps_finite = $true
        timestamps_strictly_increasing = $true
        times = [double[]] $times.ToArray()
    }
}

function Get-PresentInterval {
    param(
        [Parameter(Mandatory)] [double[]] $PresentTimes,
        [Parameter(Mandatory)] [double] $StartMilliseconds,
        [Parameter(Mandatory)] [double] $StopMilliseconds,
        [double] $ControlPeriodMilliseconds,
        [string] $Clock = 'qpc_ms'
    )

    $durationMilliseconds = $StopMilliseconds - $StartMilliseconds
    if ($durationMilliseconds -le 0) {
        throw "Invalid interval: $StartMilliseconds to $StopMilliseconds"
    }
    $boundedPresents = @(
        $PresentTimes | Where-Object {
            $_ -ge $StartMilliseconds -and $_ -le $StopMilliseconds
        }
    )
    $gaps = [Collections.Generic.List[double]]::new()
    if ($boundedPresents.Count -eq 0) {
        $boundaryToFirst = $durationMilliseconds
        $lastToBoundary = $durationMilliseconds
        $gaps.Add($durationMilliseconds)
    } else {
        $boundaryToFirst = [double] $boundedPresents[0] - $StartMilliseconds
        $lastToBoundary = $StopMilliseconds - [double] $boundedPresents[-1]
        $gaps.Add($boundaryToFirst)
        for ($index = 1; $index -lt $boundedPresents.Count; $index++) {
            $gaps.Add([double] $boundedPresents[$index] - [double] $boundedPresents[$index - 1])
        }
        $gaps.Add($lastToBoundary)
    }

    $gapArray = [double[]] $gaps.ToArray()
    $meanGap = ($gapArray | Measure-Object -Average).Average
    $overTwoPeriods = if ($ControlPeriodMilliseconds -gt 0) {
        @($gapArray | Where-Object { $_ -gt 2.0 * $ControlPeriodMilliseconds }).Count
    } else {
        $null
    }
    [ordered]@{
        start_ms = [Math]::Round($StartMilliseconds, 6)
        stop_ms = [Math]::Round($StopMilliseconds, 6)
        clock = $Clock
        duration_ms = [Math]::Round($durationMilliseconds, 3)
        present_count = $boundedPresents.Count
        present_rate_hz = [Math]::Round($boundedPresents.Count * 1000.0 / $durationMilliseconds, 3)
        boundary_to_first_ms = [Math]::Round($boundaryToFirst, 3)
        last_to_boundary_ms = [Math]::Round($lastToBoundary, 3)
        gap_count = $gapArray.Count
        mean_gap_ms = [Math]::Round([double] $meanGap, 3)
        p50_gap_ms = [Math]::Round((Get-Percentile -Values $gapArray -Percentile 0.50), 3)
        p95_gap_ms = [Math]::Round((Get-Percentile -Values $gapArray -Percentile 0.95), 3)
        p99_gap_ms = [Math]::Round((Get-Percentile -Values $gapArray -Percentile 0.99), 3)
        max_gap_ms = [Math]::Round([double] ($gapArray | Measure-Object -Maximum).Maximum, 3)
        gaps_over_2t = $overTwoPeriods
        gaps_over_100ms = @($gapArray | Where-Object { $_ -gt 100.0 }).Count
    }
}

function Get-ControlPeriod {
    param(
        [Parameter(Mandatory)] [double[]] $PresentTimes,
        [Parameter(Mandatory)] [double] $StartMilliseconds,
        [Parameter(Mandatory)] [double] $StopMilliseconds
    )

    $controlPresents = @(
        $PresentTimes | Where-Object {
            $_ -ge $StartMilliseconds -and $_ -le $StopMilliseconds
        }
    )
    if ($controlPresents.Count -lt 3) {
        throw "Control interval has only $($controlPresents.Count) presents; cannot derive T."
    }
    $gaps = [Collections.Generic.List[double]]::new()
    for ($index = 1; $index -lt $controlPresents.Count; $index++) {
        $gaps.Add([double] $controlPresents[$index] - [double] $controlPresents[$index - 1])
    }
    Get-Percentile -Values ([double[]] $gaps.ToArray()) -Percentile 0.50
}

function Get-CounterDelta {
    param(
        [Parameter(Mandatory)] $StartEvent,
        [Parameter(Mandatory)] $StopEvent,
        [Parameter(Mandatory)] [string] $Property
    )

    [int64] $StopEvent.$Property - [int64] $StartEvent.$Property
}

function Get-PhaseWorkload {
    param(
        [Parameter(Mandatory)] [string] $Phase,
        [Parameter(Mandatory)] $StartEvent,
        [Parameter(Mandatory)] $StopEvent,
        [Parameter(Mandatory)] [double] $DurationMilliseconds
    )

    $requested = [int64] $StopEvent.requested
    $accepted = [int64] $StopEvent.accepted
    $failed = [int64] $StopEvent.failed
    $missed = [int64] $StopEvent.missed
    $dispatchCounter = if ($Phase -in @('key_input_60hz', 'key_dispatch_60hz_posted_flood')) {
        'key_count'
    } elseif ($Phase -match '^mouse_input_[0-9]+khz_no_coalesce(?:_posted_flood)?$') {
        'mouse_move_count'
    } else {
        $null
    }
    $dispatched = if ($null -ne $dispatchCounter) {
        Get-CounterDelta -StartEvent $StartEvent -StopEvent $StopEvent -Property $dispatchCounter
    } else {
        $null
    }
    $acceptedForDispatch = if ($Phase -eq 'key_input_60hz') {
        [Math]::Max(0, $accepted - 1)
    } else {
        $accepted
    }
    # A cursor-positioning message submitted before phase_start can remain queued
    # until after the counter snapshot. Record that carry-in separately and cap
    # the delivery ratio at the number of inputs owned by this phase.
    $dispatchOverage = if ($null -ne $dispatched -and $acceptedForDispatch -ge 0) {
        [Math]::Max([int64] 0, [int64] ($dispatched - $acceptedForDispatch))
    } else {
        $null
    }
    $dispatchRatio = if ($null -ne $dispatched -and $acceptedForDispatch -gt 0) {
        [double] [Math]::Min([int64] $dispatched, [int64] $acceptedForDispatch) / $acceptedForDispatch
    } else {
        $null
    }
    $seconds = $DurationMilliseconds / 1000.0
    [ordered]@{
        requested = $requested
        accepted = $accepted
        failed = $failed
        missed = $missed
        dispatched = $dispatched
        requested_rate_hz = [Math]::Round($requested / $seconds, 3)
        accepted_rate_hz = [Math]::Round($accepted / $seconds, 3)
        dispatched_rate_hz = if ($null -ne $dispatched) {
            [Math]::Round($dispatched / $seconds, 3)
        } else {
            $null
        }
        dispatch_denominator = if ($null -ne $dispatched) { $acceptedForDispatch } else { $null }
        dispatch_overage = $dispatchOverage
        dispatch_ratio = if ($null -ne $dispatchRatio) { [Math]::Round($dispatchRatio, 6) } else { $null }
        post = [ordered]@{
            requested = [int64] $StopEvent.post_requested
            accepted = [int64] $StopEvent.post_accepted
            quota_failures = [int64] $StopEvent.post_quota_failures
            other_failures = [int64] $StopEvent.post_failed
            accepted_rate_hz = [Math]::Round([int64] $StopEvent.post_accepted / $seconds, 3)
        }
        counter_deltas = [ordered]@{
            keys = Get-CounterDelta -StartEvent $StartEvent -StopEvent $StopEvent -Property 'key_count'
            mouse_moves = Get-CounterDelta -StartEvent $StartEvent -StopEvent $StopEvent -Property 'mouse_move_count'
            renders = Get-CounterDelta -StartEvent $StartEvent -StopEvent $StopEvent -Property 'render_count'
            animation_requests = Get-CounterDelta -StartEvent $StartEvent -StopEvent $StopEvent -Property 'animation_request_count'
        }
    }
}

$foregroundProcessId = [Zed61469Matrix.NativeWindow]::ForegroundProcessId()
if ($foregroundProcessId -eq 0) {
    throw 'No foreground process is available; the runner is not on an interactive desktop.'
}
$runnerSessionId = (Get-Process -Id $PID -ErrorAction Stop).SessionId
$foregroundSessionId = (Get-Process -Id $foregroundProcessId -ErrorAction Stop).SessionId
if ($foregroundSessionId -ne $runnerSessionId) {
    throw "Foreground session $foregroundSessionId does not match runner session $runnerSessionId."
}

$manifest = [ordered]@{
    schema = 'zed-61469-present-matrix-row-v2'
    row = $Row.ToUpperInvariant()
    production_sha = $ProductionSha.ToLowerInvariant()
    evidence_sha = $EvidenceSha.ToLowerInvariant()
    binary = $resolvedBinary
    binary_sha256 = $actualBinarySha256
    expected_binary_sha256 = $ExpectedBinarySha256.ToLowerInvariant()
    pdb = $pdbPath
    pdb_sha256 = (Get-FileHash -LiteralPath $pdbPath -Algorithm SHA256).Hash.ToLowerInvariant()
    artifact_root = $resolvedArtifactRoot
    strict_candidate_requested = [bool] $StrictCandidate
    mouse_rate_khz = $MouseRateKhz
    mouse_phase = $mousePhaseName
    mouse_posted_phase = if ($MousePostedPhase) { $mouseFloodPhaseName } else { $null }
    minimum_mouse_rate_hz = $minimumMouseRateHz
    runner_session_id = $runnerSessionId
    started_utc = (Get-Date).ToUniversalTime().ToString('o')
}

$fixtureProcess = $null
$presentMonProcess = $null
$targetPid = 0
$targetWindow = [IntPtr]::Zero
$sessionName = $null
$runFailure = $null
$inputBaseline = $null
$fixtureForcedKill = $false
$inputRestore = $null
try {
    $inputBaseline = [Zed61469Matrix.NativeWindow]::CaptureInputBaseline()
    $manifest['input_baseline'] = [ordered]@{
        cursor_x = $inputBaseline[0]
        cursor_y = $inputBaseline[1]
        a_key_down = [bool] $inputBaseline[2]
        captured_utc = (Get-Date).ToUniversalTime().ToString('o')
    }
    if ([bool] $inputBaseline[2]) {
        throw 'Refusing to launch while the A key is physically down; forced-cleanup ownership would be ambiguous.'
    }
    $fixtureProcess = Start-Process -FilePath $resolvedBinary -PassThru `
        -RedirectStandardOutput $fixtureStdoutPath `
        -RedirectStandardError $fixtureStderrPath `
        -Environment @{
            GPUI_PRESENT_ETL_START_SIGNAL = $startSignalPath
            GPUI_PRESENT_ETL_LOG = $eventLogPath
        }
    $targetPid = $fixtureProcess.Id
    $manifest['pid'] = $targetPid
    $manifest['process_start_utc'] = $fixtureProcess.StartTime.ToUniversalTime().ToString('o')
    if ($fixtureProcess.SessionId -ne $runnerSessionId) {
        throw "Fixture session $($fixtureProcess.SessionId) does not match interactive runner session $runnerSessionId."
    }

    $windowDeadline = [DateTime]::UtcNow.AddSeconds(10)
    while ([DateTime]::UtcNow -lt $windowDeadline) {
        $fixtureProcess.Refresh()
        if ($fixtureProcess.HasExited) {
            throw "Fixture exited before creating a window with code $($fixtureProcess.ExitCode)."
        }
        $targetWindow = [Zed61469Matrix.NativeWindow]::FindGpuiWindow([uint32] $targetPid)
        if ($targetWindow -ne [IntPtr]::Zero) {
            break
        }
        Start-Sleep -Milliseconds 25
    }
    if ($targetWindow -eq [IntPtr]::Zero) {
        throw "Fixture PID $targetPid did not create a GPUI window."
    }

    $exactProcess = Get-Process -Id $targetPid -ErrorAction Stop
    if ($exactProcess.Path -ine $resolvedBinary) {
        throw "Fixture PID $targetPid executable mismatch: $($exactProcess.Path)"
    }
    $manifest['hwnd'] = $targetWindow.ToInt64()
    $manifest['window_title'] = [Zed61469Matrix.NativeWindow]::ReadTitle($targetWindow)

    [Zed61469Matrix.NativeWindow]::RequestForeground($targetWindow) | Out-Null
    $focusDeadline = [DateTime]::UtcNow.AddSeconds(10)
    while ([DateTime]::UtcNow -lt $focusDeadline) {
        if ([Zed61469Matrix.NativeWindow]::IsForeground($targetWindow)) {
            break
        }
        [Zed61469Matrix.NativeWindow]::RequestForeground($targetWindow) | Out-Null
        Start-Sleep -Milliseconds 50
    }
    if (-not [Zed61469Matrix.NativeWindow]::IsForeground($targetWindow)) {
        throw "Fixture PID $targetPid did not become the foreground window."
    }

    if ($ProfilerOracle) {
        $manifest['presentation_oracle'] = [ordered]@{
            kind = 'gpui-profiler'
            feature = 'profiler'
            event = 'FrameEvent::Present'
            semantic = 'GPUI Window::present platform-draw attempt after message delivery'
            limitation = 'not proof that IDXGISwapChain::Present was called or succeeded'
            clock = 'std_instant_elapsed_us'
        }
    } else {
        $sessionName = "Zed61469-Matrix-$($Row.ToUpperInvariant())-$targetPid"
        $presentMonTimedSeconds = 25
        $presentMonArguments = @(
            '--process_id', "$targetPid",
            '--output_file', ('"{0}"' -f $presentMonCsvPath),
            '--qpc_time_ms',
            '--v2_metrics',
            '--no_track_display',
            '--no_track_input',
            '--no_track_gpu',
            '--set_circular_buffer_size', '65536',
            '--timed', "$presentMonTimedSeconds",
            '--terminate_after_timed',
            '--terminate_on_proc_exit',
            '--no_console_stats',
            '--session_name', $sessionName
        )
        $presentMonProcess = Start-Process -FilePath $resolvedPresentMon `
            -ArgumentList $presentMonArguments `
            -RedirectStandardOutput $presentMonStdoutPath `
            -RedirectStandardError $presentMonStderrPath `
            -WindowStyle Hidden -PassThru
        $exactPresentMonProcess = Get-Process -Id $presentMonProcess.Id -ErrorAction Stop
        if ($exactPresentMonProcess.Path -ine $resolvedPresentMon) {
            throw "PresentMon PID $($presentMonProcess.Id) executable mismatch: $($exactPresentMonProcess.Path)"
        }
        if ($exactPresentMonProcess.SessionId -ne $runnerSessionId) {
            throw "PresentMon session $($exactPresentMonProcess.SessionId) does not match runner session $runnerSessionId."
        }
        $manifest['presentmon'] = [ordered]@{
            executable = $resolvedPresentMon
            sha256 = $actualPresentMonSha256
            file_version = (Get-Item -LiteralPath $resolvedPresentMon).VersionInfo.FileVersion
            pid = $presentMonProcess.Id
            session = $sessionName
            target_pid = $targetPid
            timed_seconds = $presentMonTimedSeconds
            track_display = $false
            track_input = $false
            track_gpu = $false
            circular_buffer_size = 65536
        }
        Start-Sleep -Milliseconds 500
        if ($presentMonProcess.HasExited) {
            throw "PresentMon exited before the workload with code $($presentMonProcess.ExitCode)."
        }
    }
    if (-not [Zed61469Matrix.NativeWindow]::IsForeground($targetWindow)) {
        throw 'Fixture lost foreground focus before the workload start signal.'
    }
    'start' | Set-Content -LiteralPath $startSignalPath

    if (-not $fixtureProcess.WaitForExit(75000)) {
        throw "Fixture PID $targetPid did not self-terminate within 75 seconds."
    }
    $manifest['fixture_exit_code'] = $fixtureProcess.ExitCode
    if ($fixtureProcess.ExitCode -ne 0) {
        throw "Fixture exited with code $($fixtureProcess.ExitCode)."
    }
} catch {
    $runFailure = $_.Exception.Message
    $manifest['run_error'] = $runFailure
} finally {
    if ($null -ne $fixtureProcess -and -not $fixtureProcess.HasExited) {
        $fixtureForcedKill = $true
        $fixtureProcess.Kill($true)
        $fixtureProcess.WaitForExit(5000) | Out-Null
        $manifest['fixture_cleanup'] = 'exact process-tree kill after run error'
    } else {
        $manifest['fixture_cleanup'] = 'self-close'
    }

    if ($null -ne $presentMonProcess) {
        if (-not $presentMonProcess.WaitForExit(20000)) {
            $presentMonProcess.Kill($true)
            $presentMonProcess.WaitForExit(5000) | Out-Null
            $manifest['presentmon_cleanup'] = 'exact process-tree kill after timeout'
        } else {
            $manifest['presentmon_cleanup'] = 'clean exit after target exit or timed fallback'
        }
        $manifest['presentmon_exit_code'] = $presentMonProcess.ExitCode
    } elseif ($ProfilerOracle) {
        $manifest['presentmon_cleanup'] = 'not started; GPUI profiler oracle selected'
    }

    if ($fixtureForcedKill -and $null -ne $inputBaseline) {
        try {
            $restoreValues = [Zed61469Matrix.NativeWindow]::RestoreInputBaseline(
                [int] $inputBaseline[0],
                [int] $inputBaseline[1]
            )
            $inputRestore = [ordered]@{
                attempted = $true
                key_up_inputs_sent = $restoreValues[0]
                key_up_win32_error = $restoreValues[1]
                cursor_set = [bool] $restoreValues[2]
                cursor_set_win32_error = $restoreValues[3]
                cursor_read = [bool] $restoreValues[4]
                cursor_read_win32_error = $restoreValues[5]
                observed_cursor_x = $restoreValues[6]
                observed_cursor_y = $restoreValues[7]
                a_key_up = [bool] $restoreValues[8]
                cursor_exact = [bool] $restoreValues[9]
                verified = [bool] $restoreValues[10]
                restored_utc = (Get-Date).ToUniversalTime().ToString('o')
            }
        } catch {
            $inputRestore = [ordered]@{
                attempted = $true
                verified = $false
                error = $_.Exception.Message
                restored_utc = (Get-Date).ToUniversalTime().ToString('o')
            }
        }
        $manifest['outer_input_restore'] = $inputRestore
    }

    $manifest['cleanup_proof'] = [ordered]@{
        target_pid = $targetPid
        target_process_absent = if ($targetPid -eq 0) {
            $true
        } else {
            $null -eq (Get-Process -Id $targetPid -ErrorAction SilentlyContinue)
        }
        presentmon_pid = if ($null -ne $presentMonProcess) { $presentMonProcess.Id } else { $null }
        presentmon_process_absent = if ($null -eq $presentMonProcess) {
            $true
        } else {
            $null -eq (Get-Process -Id $presentMonProcess.Id -ErrorAction SilentlyContinue)
        }
        fixture_forced_kill = $fixtureForcedKill
        outer_input_restore_verified = -not $fixtureForcedKill -or ($null -ne $inputRestore -and [bool] $inputRestore.verified)
        checked_utc = (Get-Date).ToUniversalTime().ToString('o')
    }
}

$integrityGates = [ordered]@{
    fixture_exit_zero = $manifest.Contains('fixture_exit_code') -and $manifest['fixture_exit_code'] -eq 0
    presentation_oracle_exit_clean = if ($ProfilerOracle) {
        $true
    } else {
        $manifest.Contains('presentmon_exit_code') -and $manifest['presentmon_exit_code'] -eq 0
    }
    target_cleanup = $manifest['cleanup_proof'].target_process_absent
    capture_process_cleanup = $manifest['cleanup_proof'].presentmon_process_absent
    outer_input_restore = $manifest['cleanup_proof'].outer_input_restore_verified
}
if ($ProfilerOracle) {
    $integrityGates['presentation_oracle_selected'] = (
        $manifest.Contains('presentation_oracle') -and
        $manifest['presentation_oracle'].kind -eq 'gpui-profiler'
    )
} else {
    $presentMonStderr = if (Test-Path -LiteralPath $presentMonStderrPath -PathType Leaf) {
        Get-Content -LiteralPath $presentMonStderrPath -Raw
    } else {
        ''
    }
    $lostEventMatch = [regex]::Match(
        $presentMonStderr,
        '(?im)warning:\s+(\d+)\s+ETW events were lost'
    )
    $lostEtwEvents = if ($lostEventMatch.Success) {
        [int64]::Parse($lostEventMatch.Groups[1].Value, [Globalization.CultureInfo]::InvariantCulture)
    } else {
        0L
    }
    $manifest['presentmon']['lost_etw_events'] = $lostEtwEvents
    $integrityGates['presentmon_no_event_loss'] = $lostEtwEvents -eq 0
}

if ($null -eq $runFailure) {
    try {
        if (-not (Test-Path -LiteralPath $eventLogPath -PathType Leaf)) {
            throw "Fixture event log is missing: $eventLogPath"
        }
        $events = @(
            Get-Content -LiteralPath $eventLogPath | ForEach-Object {
                $_ | ConvertFrom-Json
            }
        )
        $manifest['event_rows'] = $events.Count
        $expectedEventRows = if ($MousePostedPhase) {
            if ($ProfilerOracle) { 28 } else { 22 }
        } else {
            if ($ProfilerOracle) { 24 } else { 19 }
        }
        $integrityGates['event_rows_exact'] = $events.Count -eq $expectedEventRows
        $integrityGates['all_event_failure_codes_zero'] = @(
            $events | Where-Object { [int] $_.failure_code -ne 0 }
        ).Count -eq 0

        $singletonKinds = @(
            'process_start',
            'view_ready',
            'start_signal_verified',
            'control_start',
            'control_stop',
            'cleanup_restored',
            'process_stop'
        )
        $singletonEvents = @{}
        foreach ($kind in $singletonKinds) {
            $singletonEvents[$kind] = Get-EventCountGate `
                -Events $events `
                -Kind $kind `
                -Gates $integrityGates
        }

        $phaseNames = @(
            'key_input_60hz',
            'key_dispatch_60hz_posted_flood',
            $mousePhaseName,
            'posted_only'
        )
        if ($MousePostedPhase) {
            $phaseNames = @(
                $phaseNames[0..2]
                $mouseFloodPhaseName
                $phaseNames[3]
            )
        }
        $phaseEvents = @{}
        foreach ($phase in $phaseNames) {
            $phaseEvents[$phase] = [ordered]@{
                start = Get-EventCountGate -Events $events -Kind 'phase_start' -Phase $phase -Gates $integrityGates
                stop = Get-EventCountGate -Events $events -Kind 'workload_stop' -Phase $phase -Gates $integrityGates
                drained = Get-EventCountGate -Events $events -Kind 'phase_drained' -Phase $phase -Gates $integrityGates
            }
        }
        $presentSampleEvents = [ordered]@{}
        if ($ProfilerOracle) {
            foreach ($phase in @('control') + $phaseNames) {
                $presentSampleEvents[$phase] = Get-EventCountGate `
                    -Events $events `
                    -Kind 'present_samples' `
                    -Phase $phase `
                    -Gates $integrityGates
            }
        }

        $allExpectedEventsPresent = @($integrityGates.GetEnumerator() | Where-Object {
            $_.Key -like 'event_count_*' -and -not $_.Value
        }).Count -eq 0
        $integrityGates['all_expected_events_present'] = $allExpectedEventsPresent
        if (-not $allExpectedEventsPresent) {
            throw 'Fixture event cardinality did not match the requested interval contract.'
        }

        $allQpcEvents = @(
            $singletonEvents.control_start,
            $singletonEvents.control_stop
        )
        foreach ($phase in $phaseNames) {
            $allQpcEvents += @(
                $phaseEvents[$phase].start,
                $phaseEvents[$phase].stop,
                $phaseEvents[$phase].drained
            )
        }
        $qpcFrequencies = @($allQpcEvents | ForEach-Object { [int64] $_.qpc_frequency } | Sort-Object -Unique)
        $integrityGates['qpc_boundaries_complete'] = @($allQpcEvents | Where-Object {
            $null -eq $_.qpc_ticks -or $null -eq $_.qpc_frequency
        }).Count -eq 0
        $integrityGates['qpc_frequency_stable'] = $qpcFrequencies.Count -eq 1 -and $qpcFrequencies[0] -gt 0

        if ($ProfilerOracle) {
            $presentData = Get-ProfilerPresentTimes -SampleEvents $presentSampleEvents
            $manifest['presentation_oracle']['sample_count'] = $presentData.rows
            $manifest['presentation_oracle']['parsed_samples'] = $presentData.parsed_rows
            $manifest['presentation_oracle']['phase_counts'] = $presentData.phase_counts
            $manifest['presentation_oracle']['phase_bounds'] = $presentData.phase_bounds
            $manifest['presentation_oracle']['window_id'] = $presentData.window_id
            $manifest['presentation_oracle']['timestamps_finite'] = $presentData.timestamps_finite
            $manifest['presentation_oracle']['timestamps_strictly_increasing'] = $presentData.timestamps_strictly_increasing
            $integrityGates['profiler_all_samples_parsed'] = $presentData.parsed_rows -eq $presentData.rows
            $integrityGates['profiler_timestamps_valid'] = $presentData.timestamps_finite -and $presentData.timestamps_strictly_increasing
        } else {
            $presentData = Get-PresentTimes -CsvPath $presentMonCsvPath -TargetPid $targetPid
            $manifest['presentmon']['csv_rows'] = $presentData.rows
            $manifest['presentmon']['parsed_rows'] = $presentData.parsed_rows
            $manifest['presentmon']['qpc_column'] = $presentData.qpc_column
            $manifest['presentmon']['process_id_column'] = $presentData.process_id_column
            $manifest['presentmon']['applications'] = $presentData.applications
            $manifest['presentmon']['swap_chain'] = $presentData.swap_chain
            $manifest['presentmon']['present_runtime'] = $presentData.present_runtime
            $manifest['presentmon']['present_modes'] = $presentData.present_modes
            $manifest['presentmon']['timestamps_finite'] = $presentData.timestamps_finite
            $manifest['presentmon']['timestamps_strictly_increasing'] = $presentData.timestamps_strictly_increasing
            $integrityGates['presentmon_all_rows_parsed'] = $presentData.parsed_rows -eq $presentData.rows
            $integrityGates['presentmon_single_swap_chain'] = -not [string]::IsNullOrWhiteSpace($presentData.swap_chain)
            $integrityGates['presentmon_timestamps_valid'] = $presentData.timestamps_finite -and $presentData.timestamps_strictly_increasing
        }
        $presentTimes = [double[]] $presentData.times

        $controlEventStartMs = Convert-ElapsedEventToMilliseconds $singletonEvents.control_start
        $controlEventStopMs = Convert-ElapsedEventToMilliseconds $singletonEvents.control_stop
        $controlPresentStartMs = if ($ProfilerOracle) {
            [double] $presentData.phase_bounds.control.start_elapsed_ms
        } else {
            Convert-QpcEventToMilliseconds $singletonEvents.control_start
        }
        $controlPresentStopMs = if ($ProfilerOracle) {
            [double] $presentData.phase_bounds.control.stop_elapsed_ms
        } else {
            Convert-QpcEventToMilliseconds $singletonEvents.control_stop
        }
        $controlDurationMs = $controlEventStopMs - $controlEventStartMs
        $controlPeriodMs = Get-ControlPeriod `
            -PresentTimes $presentTimes `
            -StartMilliseconds $controlPresentStartMs `
            -StopMilliseconds $controlPresentStopMs
        $manifest['control_period_t_ms'] = [Math]::Round($controlPeriodMs, 6)
        $manifest['intervals'] = [ordered]@{}
        $manifest['intervals']['control'] = [ordered]@{
            presentation = Get-PresentInterval `
                -PresentTimes $presentTimes `
                -StartMilliseconds $controlPresentStartMs `
                -StopMilliseconds $controlPresentStopMs `
                -ControlPeriodMilliseconds $controlPeriodMs `
                -Clock $(if ($ProfilerOracle) { 'std_instant_elapsed_us' } else { 'qpc_ms' })
            process = Get-ProcessInterval `
                -StartEvent $singletonEvents.control_start `
                -StopEvent $singletonEvents.control_stop `
                -DurationMilliseconds $controlDurationMs
            foreground = [ordered]@{
                start = Get-ForegroundSnapshot $singletonEvents.control_start $targetPid $targetWindow.ToInt64()
                stop = Get-ForegroundSnapshot $singletonEvents.control_stop $targetPid $targetWindow.ToInt64()
            }
        }
        $integrityGates['control_process_times'] = $manifest['intervals']['control'].process.available
        $integrityGates['control_duration'] = $controlDurationMs -ge 1800.0 -and $controlDurationMs -le 2300.0
        $integrityGates['control_foreground'] = (
            $manifest['intervals']['control'].foreground.start.exact_target -and
            $manifest['intervals']['control'].foreground.stop.exact_target
        )

        foreach ($phase in $phaseNames) {
            $startEvent = $phaseEvents[$phase].start
            $stopEvent = $phaseEvents[$phase].stop
            $drainedEvent = $phaseEvents[$phase].drained
            $eventStartMs = Convert-ElapsedEventToMilliseconds $startEvent
            $eventStopMs = Convert-ElapsedEventToMilliseconds $stopEvent
            $eventDrainedMs = Convert-ElapsedEventToMilliseconds $drainedEvent
            $presentStartMs = if ($ProfilerOracle) {
                [double] $presentData.phase_bounds[$phase].start_elapsed_ms
            } else {
                Convert-QpcEventToMilliseconds $startEvent
            }
            $presentStopMs = if ($ProfilerOracle) {
                [double] $presentData.phase_bounds[$phase].stop_elapsed_ms
            } else {
                Convert-QpcEventToMilliseconds $stopEvent
            }
            $durationMs = $eventStopMs - $eventStartMs
            $drainMs = $eventDrainedMs - $eventStopMs
            $workload = Get-PhaseWorkload `
                -Phase $phase `
                -StartEvent $startEvent `
                -StopEvent $stopEvent `
                -DurationMilliseconds $durationMs
            $foreground = [ordered]@{
                start = Get-ForegroundSnapshot $startEvent $targetPid $targetWindow.ToInt64()
                stop = Get-ForegroundSnapshot $stopEvent $targetPid $targetWindow.ToInt64()
                drained = Get-ForegroundSnapshot $drainedEvent $targetPid $targetWindow.ToInt64()
            }
            $manifest['intervals'][$phase] = [ordered]@{
                presentation = Get-PresentInterval `
                    -PresentTimes $presentTimes `
                    -StartMilliseconds $presentStartMs `
                    -StopMilliseconds $presentStopMs `
                    -ControlPeriodMilliseconds $controlPeriodMs `
                    -Clock $(if ($ProfilerOracle) { 'std_instant_elapsed_us' } else { 'qpc_ms' })
                workload = $workload
                process = Get-ProcessInterval `
                    -StartEvent $startEvent `
                    -StopEvent $stopEvent `
                    -DurationMilliseconds $durationMs
                drain_ms = [Math]::Round($drainMs, 3)
                foreground = $foreground
            }
            $integrityGates["phase_duration_$phase"] = $durationMs -ge 3800.0 -and $durationMs -le 4300.0
            $integrityGates["drain_$phase"] = $drainMs -ge 0.0 -and $drainMs -le 5000.0
            $integrityGates["foreground_$phase"] = (
                $foreground.start.exact_target -and
                $foreground.stop.exact_target -and
                $foreground.drained.exact_target
            )
            $integrityGates["failure_code_$phase"] = (
                [int] $startEvent.failure_code -eq 0 -and
                [int] $stopEvent.failure_code -eq 0 -and
                [int] $drainedEvent.failure_code -eq 0
            )
            $integrityGates["process_times_$phase"] = $manifest['intervals'][$phase].process.available
        }

        $keyInput = $manifest['intervals']['key_input_60hz'].workload
        $keyFlood = $manifest['intervals']['key_dispatch_60hz_posted_flood'].workload
        $mouseInput = $manifest['intervals'][$mousePhaseName].workload
        $postedOnly = $manifest['intervals']['posted_only'].workload
        $integrityGates['key_sendinput_accepted'] = (
            $keyInput.accepted -gt 1 -and
            $keyInput.failed -eq 0 -and
            $keyInput.accepted + $keyInput.missed -eq $keyInput.requested
        )
        $integrityGates['mouse_sendinput_accepted'] = (
            $mouseInput.accepted -gt 0 -and
            $mouseInput.failed -eq 0 -and
            $mouseInput.accepted + $mouseInput.missed -eq $mouseInput.requested
        )
        $integrityGates['key_input_dispatch'] = $keyInput.dispatch_ratio -ge 0.995
        $integrityGates['key_input_achieved_55hz'] = $keyInput.accepted_rate_hz -ge 55.0
        $integrityGates['key_flood_dispatch'] = $keyFlood.dispatch_ratio -ge 0.995
        $integrityGates['key_flood_pacing'] = (
            $keyFlood.failed -eq 0 -and
            $keyFlood.accepted + $keyFlood.missed -eq $keyFlood.requested -and
            $keyFlood.accepted_rate_hz -ge 55.0
        )
        $integrityGates['mouse_dispatch'] = $mouseInput.dispatch_ratio -ge 0.995
        $integrityGates['mouse_dispatch_accounted'] = (
            $mouseInput.dispatched -ge 0 -and
            $mouseInput.dispatch_overage -le 1
        )
        $integrityGates['mouse_achieved_minimum_rate'] = $mouseInput.accepted_rate_hz -ge $minimumMouseRateHz
        $integrityGates['key_flood_post_pressure'] = (
            $keyFlood.post.accepted -ge 10000 -and
            $keyFlood.post.accepted_rate_hz -ge 10000.0 -and
            $keyFlood.post.other_failures -eq 0 -and
            $keyFlood.post.requested -eq (
                $keyFlood.post.accepted +
                $keyFlood.post.quota_failures +
                $keyFlood.post.other_failures
            )
        )
        $integrityGates['posted_only_post_pressure'] = (
            $postedOnly.post.accepted -ge 10000 -and
            $postedOnly.post.accepted_rate_hz -ge 10000.0 -and
            $postedOnly.post.other_failures -eq 0 -and
            $postedOnly.post.requested -eq (
                $postedOnly.post.accepted +
                $postedOnly.post.quota_failures +
                $postedOnly.post.other_failures
            )
        )
        if ($MousePostedPhase) {
            $mouseFlood = $manifest['intervals'][$mouseFloodPhaseName].workload
            $integrityGates['mouse_flood_sendinput_accepted'] = (
                $mouseFlood.accepted -gt 0 -and
                $mouseFlood.failed -eq 0 -and
                $mouseFlood.accepted + $mouseFlood.missed -eq $mouseFlood.requested -and
                $mouseFlood.accepted_rate_hz -ge 800.0
            )
            $integrityGates['mouse_flood_dispatch_accounted'] = (
                $mouseFlood.dispatched -ge 0 -and
                $mouseFlood.dispatch_overage -le 1
            )
            $integrityGates['mouse_flood_post_pressure'] = (
                $mouseFlood.post.accepted -ge 10000 -and
                $mouseFlood.post.accepted_rate_hz -ge 10000.0 -and
                $mouseFlood.post.other_failures -eq 0 -and
                $mouseFlood.post.requested -eq (
                    $mouseFlood.post.accepted +
                    $mouseFlood.post.quota_failures +
                    $mouseFlood.post.other_failures
                )
            )
        }

        $cleanupEvent = $singletonEvents.cleanup_restored
        $cleanupSnapshot = Get-ForegroundSnapshot $cleanupEvent $targetPid $targetWindow.ToInt64()
        $manifest['cleanup_snapshot'] = $cleanupSnapshot
        $integrityGates['input_cleanup_restored'] = (
            [int] $cleanupEvent.accepted -eq 1 -and
            [int] $cleanupEvent.failed -eq 0 -and
            [int] $cleanupEvent.failure_code -eq 0 -and
            $cleanupSnapshot.exact_target
        )
        $integrityGates['start_signal_foreground'] = (
            (Get-ForegroundSnapshot $singletonEvents.start_signal_verified $targetPid $targetWindow.ToInt64()).exact_target
        )
        $integrityGates['process_stop_clean'] = [int] $singletonEvents.process_stop.failure_code -eq 0

        $strictGates = [ordered]@{}
        $controlRate = [double] $manifest['intervals']['control'].presentation.present_rate_hz
        foreach ($phase in $phaseNames) {
            $presentation = $manifest['intervals'][$phase].presentation
            $strictGates["rate_$phase"] = [double] $presentation.present_rate_hz -ge 0.75 * $controlRate
            $strictGates["mean_$phase"] = [double] $presentation.mean_gap_ms -le 1.5 * $controlPeriodMs
            $strictGates["p99_$phase"] = [double] $presentation.p99_gap_ms -le [Math]::Max(3.0 * $controlPeriodMs, 50.0)
            $strictGates["max_$phase"] = [double] $presentation.max_gap_ms -le [Math]::Max(6.0 * $controlPeriodMs, 100.0)
        }
        if ($MousePostedPhase) {
            $mouseFlood = $manifest['intervals'][$mouseFloodPhaseName].workload
            $strictGates['mouse_flood_dispatch'] = $mouseFlood.dispatch_ratio -ge 0.995
            $strictGates['mouse_flood_achieved_minimum_rate'] = $mouseFlood.accepted_rate_hz -ge $minimumMouseRateHz
        }
        $manifest['strict_candidate_gates'] = $strictGates
        $manifest['strict_candidate_passed'] = @($strictGates.GetEnumerator() | Where-Object {
            -not $_.Value
        }).Count -eq 0
        $integrityGates['analysis_complete'] = $true
    } catch {
        $runFailure = $_.Exception.Message
        $manifest['analysis_error'] = $runFailure
        $integrityGates['analysis_complete'] = $false
    }
}

$manifest['integrity_gates'] = $integrityGates
$manifest['integrity_passed'] = @($integrityGates.GetEnumerator() | Where-Object {
    -not $_.Value
}).Count -eq 0
if ($null -eq $runFailure -and -not $manifest['integrity_passed']) {
    $failedIntegrityGates = @(
        $integrityGates.GetEnumerator() |
            Where-Object { -not $_.Value } |
            ForEach-Object Key
    )
    $runFailure = "Integrity gates failed: $($failedIntegrityGates -join ', ')"
    $manifest['analysis_error'] = $runFailure
}
if (
    $null -eq $runFailure -and
    $StrictCandidate -and
    -not $manifest['strict_candidate_passed']
) {
    $failedStrictGates = @(
        $manifest['strict_candidate_gates'].GetEnumerator() |
            Where-Object { -not $_.Value } |
            ForEach-Object Key
    )
    $runFailure = "Strict candidate gates failed: $($failedStrictGates -join ', ')"
    $manifest['analysis_error'] = $runFailure
}

$manifest['finished_utc'] = (Get-Date).ToUniversalTime().ToString('o')
$manifest | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $manifestPath
$manifest | ConvertTo-Json -Depth 12

if ($null -ne $runFailure) {
    throw $runFailure
}
