#![cfg(target_os = "windows")]

use std::{
    env,
    fs::{File, OpenOptions},
    io::Write,
    path::PathBuf,
    process,
    sync::{
        Arc, Mutex, OnceLock,
        atomic::{AtomicBool, AtomicI32, AtomicIsize, AtomicU64, Ordering},
    },
    thread,
    time::{Duration, Instant},
};

use gpui::{
    App, Bounds, Context, FocusHandle, KeyDownEvent, MouseMoveEvent, Render, TitlebarOptions,
    Window, WindowBounds, WindowOptions, div,
    prelude::*,
    profiler::{self, FrameEvent, FrameTimingCollector},
    px, rgb, size,
};
use gpui_platform::application;
use serde_json::json;

const CONTROL_DURATION: Duration = Duration::from_secs(2);
const WORKLOAD_DURATION: Duration = Duration::from_secs(4);
const KEY_INTERVAL: Duration = Duration::from_nanos(16_666_667);
const MOUSE_INTERVAL: Duration = Duration::from_millis(1);
const POST_BATCH: usize = 512;
const DRAIN_TIMEOUT: Duration = Duration::from_secs(5);
const SETUP_TIMEOUT: Duration = Duration::from_secs(60);

const WM_NULL: u32 = 0x0000;
const WM_CLOSE: u32 = 0x0010;
const WM_USER: u32 = 0x0400;
const WM_GPUI_KEYDOWN: u32 = WM_USER + 8;
const VK_A: i32 = 0x41;
const A_SCAN_CODE: u16 = 0x1e;
const INPUT_MOUSE: u32 = 0;
const INPUT_KEYBOARD: u32 = 1;
const KEYEVENTF_KEYUP: u32 = 0x0002;
const KEYEVENTF_SCANCODE: u32 = 0x0008;
const MOUSEEVENTF_MOVE: u32 = 0x0001;
const MOUSEEVENTF_MOVE_NOCOALESCE: u32 = 0x2000;
const DRAIN_TIMER_ID: usize = 0x61469;
const ERROR_NOT_ENOUGH_QUOTA: u32 = 1816;
const LSFW_LOCK: u32 = 1;
const LSFW_UNLOCK: u32 = 2;

#[repr(C)]
#[derive(Clone, Copy, Default, Eq, PartialEq)]
struct NativePoint {
    x: i32,
    y: i32,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
struct NativeRectangle {
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
struct FileTime {
    low_date_time: u32,
    high_date_time: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
struct MouseInput {
    delta_x: i32,
    delta_y: i32,
    mouse_data: u32,
    flags: u32,
    time: u32,
    extra_info: usize,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
struct KeyboardInput {
    virtual_key: u16,
    scan_code: u16,
    flags: u32,
    time: u32,
    extra_info: usize,
}

#[repr(C)]
#[derive(Clone, Copy)]
union InputData {
    mouse: MouseInput,
    keyboard: KeyboardInput,
}

#[repr(C)]
#[derive(Clone, Copy)]
struct NativeInput {
    input_type: u32,
    data: InputData,
}

#[link(name = "user32")]
unsafe extern "system" {
    fn FindWindowW(class_name: *const u16, window_name: *const u16) -> isize;
    fn ClientToScreen(window: isize, point: *mut NativePoint) -> i32;
    fn GetAsyncKeyState(virtual_key: i32) -> i16;
    fn GetClientRect(window: isize, rectangle: *mut NativeRectangle) -> i32;
    fn GetCursorPos(point: *mut NativePoint) -> i32;
    fn GetForegroundWindow() -> isize;
    fn GetWindowThreadProcessId(window: isize, process_id: *mut u32) -> u32;
    fn KillTimer(window: isize, timer_id: usize) -> i32;
    fn LockSetForegroundWindow(lock_code: u32) -> i32;
    fn PostMessageW(window: isize, message: u32, wparam: usize, lparam: isize) -> i32;
    fn SendInput(input_count: u32, inputs: *const NativeInput, input_size: i32) -> u32;
    fn SendMessageW(window: isize, message: u32, wparam: usize, lparam: isize) -> isize;
    fn SetCursorPos(x: i32, y: i32) -> i32;
    fn SetForegroundWindow(window: isize) -> i32;
    fn SetTimer(
        window: isize,
        timer_id: usize,
        interval_ms: u32,
        callback: Option<unsafe extern "system" fn(isize, u32, usize, u32)>,
    ) -> usize;
    fn WindowFromPoint(point: NativePoint) -> isize;
}

#[link(name = "kernel32")]
unsafe extern "system" {
    fn GetCurrentProcess() -> isize;
    fn GetLastError() -> u32;
    fn GetProcessTimes(
        process: isize,
        creation_time: *mut FileTime,
        exit_time: *mut FileTime,
        kernel_time: *mut FileTime,
        user_time: *mut FileTime,
    ) -> i32;
    fn QueryPerformanceCounter(performance_count: *mut i64) -> i32;
    fn QueryPerformanceFrequency(frequency: *mut i64) -> i32;
    fn SetLastError(error_code: u32);
}

static STARTED: OnceLock<Instant> = OnceLock::new();
static WINDOW_HANDLE: AtomicIsize = AtomicIsize::new(0);
static DRAIN_ARMED: AtomicBool = AtomicBool::new(false);
static DRAINED: AtomicU64 = AtomicU64::new(0);
static DRAIN_TIMER_FAILED: AtomicBool = AtomicBool::new(false);

type EventLog = Arc<Mutex<File>>;

struct ForegroundLock;

impl ForegroundLock {
    fn acquire() -> Option<Self> {
        (unsafe { LockSetForegroundWindow(LSFW_LOCK) } != 0).then_some(Self)
    }
}

impl Drop for ForegroundLock {
    fn drop(&mut self) {
        unsafe {
            LockSetForegroundWindow(LSFW_UNLOCK);
        }
    }
}

#[derive(Clone, Copy)]
enum Phase {
    Control = 0,
    KeyInput = 1,
    KeyDispatchWithPostedFlood = 2,
    MouseInput = 3,
    MouseInputWithPostedFlood = 4,
    PostedOnly = 5,
}

impl Phase {
    fn name(self) -> &'static str {
        match self {
            Self::Control => "control",
            Self::KeyInput => "key_input_60hz",
            Self::KeyDispatchWithPostedFlood => "key_dispatch_60hz_posted_flood",
            Self::MouseInput => "mouse_input_1khz_no_coalesce",
            Self::MouseInputWithPostedFlood => "mouse_input_1khz_no_coalesce_posted_flood",
            Self::PostedOnly => "posted_only",
        }
    }
}

#[derive(Default)]
struct Counters {
    keys: AtomicU64,
    mouse_moves: AtomicU64,
    renders: AtomicU64,
    animation_requests: AtomicU64,
    phase: AtomicU64,
}

#[derive(Clone, Copy, Default)]
struct WorkloadStats {
    requested: u64,
    accepted: u64,
    failed: u64,
    missed: u64,
    post_requested: u64,
    post_accepted: u64,
    post_failed: u64,
    post_quota_failures: u64,
}

#[derive(Default)]
struct AtomicPostStats {
    requested: AtomicU64,
    accepted: AtomicU64,
    failed: AtomicU64,
    quota_failures: AtomicU64,
}

impl AtomicPostStats {
    fn snapshot(&self) -> WorkloadStats {
        WorkloadStats {
            post_requested: self.requested.load(Ordering::Acquire),
            post_accepted: self.accepted.load(Ordering::Acquire),
            post_failed: self.failed.load(Ordering::Acquire),
            post_quota_failures: self.quota_failures.load(Ordering::Acquire),
            ..WorkloadStats::default()
        }
    }
}

fn file_time_value(value: FileTime) -> u64 {
    (u64::from(value.high_date_time) << 32) | u64::from(value.low_date_time)
}

fn process_times() -> Option<[u64; 4]> {
    let mut creation = FileTime::default();
    let mut exit = FileTime::default();
    let mut kernel = FileTime::default();
    let mut user = FileTime::default();
    let succeeded = unsafe {
        GetProcessTimes(
            GetCurrentProcess(),
            &mut creation,
            &mut exit,
            &mut kernel,
            &mut user,
        )
    } != 0;
    succeeded.then(|| {
        [
            file_time_value(creation),
            file_time_value(exit),
            file_time_value(kernel),
            file_time_value(user),
        ]
    })
}

fn performance_counter() -> Option<(i64, i64)> {
    let mut ticks = 0i64;
    let mut frequency = 0i64;
    let counter_succeeded = unsafe { QueryPerformanceCounter(&mut ticks) } != 0;
    let frequency_succeeded = unsafe { QueryPerformanceFrequency(&mut frequency) } != 0;
    (counter_succeeded && frequency_succeeded).then_some((ticks, frequency))
}

fn cursor_position() -> Option<NativePoint> {
    let mut point = NativePoint::default();
    (unsafe { GetCursorPos(&mut point) } != 0).then_some(point)
}

fn foreground_snapshot() -> (isize, u32) {
    let window = unsafe { GetForegroundWindow() };
    let mut process_id = 0;
    unsafe { GetWindowThreadProcessId(window, &mut process_id) };
    (window, process_id)
}

fn elapsed_microseconds(started: Instant) -> u64 {
    started.elapsed().as_micros().min(u128::from(u64::MAX)) as u64
}

fn write_boundary(
    log: &EventLog,
    failure_code: &AtomicI32,
    kind: &'static str,
    phase: Option<Phase>,
    phase_started: Option<Instant>,
    counters: &Counters,
    workload: WorkloadStats,
) {
    let elapsed_us = STARTED.get().map(|started| elapsed_microseconds(*started));
    let phase_elapsed_us = phase_started.map(elapsed_microseconds);
    let (qpc_ticks, qpc_frequency) = performance_counter()
        .map(|(ticks, frequency)| (Some(ticks), Some(frequency)))
        .unwrap_or((None, None));
    let (foreground_window, foreground_process_id) = foreground_snapshot();
    let cursor = cursor_position();
    let times = process_times();
    let record = json!({
        "kind": kind,
        "phase": phase.map(Phase::name),
        "elapsed_us": elapsed_us,
        "phase_elapsed_us": phase_elapsed_us,
        "qpc_ticks": qpc_ticks,
        "qpc_frequency": qpc_frequency,
        "key_count": counters.keys.load(Ordering::Acquire),
        "mouse_move_count": counters.mouse_moves.load(Ordering::Acquire),
        "render_count": counters.renders.load(Ordering::Acquire),
        "animation_request_count": counters.animation_requests.load(Ordering::Acquire),
        "requested": workload.requested,
        "accepted": workload.accepted,
        "failed": workload.failed,
        "missed": workload.missed,
        "post_requested": workload.post_requested,
        "post_accepted": workload.post_accepted,
        "post_failed": workload.post_failed,
        "post_quota_failures": workload.post_quota_failures,
        "failure_code": failure_code.load(Ordering::Acquire),
        "foreground_hwnd": foreground_window,
        "foreground_pid": foreground_process_id,
        "cursor": cursor.map(|point| json!({"x": point.x, "y": point.y})),
        "process_times_100ns": times.map(|values| json!({
            "creation": values[0],
            "exit": values[1],
            "kernel": values[2],
            "user": values[3],
        })),
    });

    match log.lock() {
        Ok(mut writer) => {
            if let Err(error) = writeln!(writer, "{record}") {
                eprintln!("failed to write event log: {error}");
                failure_code.store(2, Ordering::Release);
            }
        }
        Err(error) => {
            eprintln!("event log mutex poisoned: {error}");
            failure_code.store(2, Ordering::Release);
        }
    }
}

fn write_present_samples(
    log: &EventLog,
    failure_code: &AtomicI32,
    phase: Phase,
    phase_started: Instant,
    phase_stopped: Instant,
    collector: &mut FrameTimingCollector,
    expected_window_id: &mut Option<u64>,
) {
    let Some(fixture_started) = STARTED.get().copied() else {
        eprintln!("fixture start time is unavailable while collecting presents");
        failure_code.store(2, Ordering::Release);
        return;
    };
    let mut present_start_elapsed_us = Vec::new();
    let mut present_end_elapsed_us = Vec::new();
    let mut previous_present_start = None;
    for event in collector.collect_unseen() {
        let FrameEvent::Present(timing) = event else {
            continue;
        };
        if timing.present_start < phase_started || timing.present_start >= phase_stopped {
            continue;
        }
        if timing.present_end < timing.present_start {
            eprintln!("GPUI profiler recorded a present ending before it started");
            failure_code.store(2, Ordering::Release);
            return;
        }
        if previous_present_start.is_some_and(|previous| timing.present_start <= previous) {
            eprintln!("GPUI profiler present timestamps are not strictly increasing");
            failure_code.store(2, Ordering::Release);
            return;
        }
        previous_present_start = Some(timing.present_start);
        let window_id = timing.window_id.as_u64();
        if let Some(expected) = *expected_window_id {
            if window_id != expected {
                eprintln!("GPUI profiler recorded multiple windows: {expected} and {window_id}");
                failure_code.store(2, Ordering::Release);
                return;
            }
        } else {
            *expected_window_id = Some(window_id);
        }
        present_start_elapsed_us.push(
            timing
                .present_start
                .saturating_duration_since(fixture_started)
                .as_micros()
                .min(u128::from(u64::MAX)) as u64,
        );
        present_end_elapsed_us.push(
            timing
                .present_end
                .saturating_duration_since(fixture_started)
                .as_micros()
                .min(u128::from(u64::MAX)) as u64,
        );
    }
    let timestamps_strictly_increasing = present_start_elapsed_us
        .windows(2)
        .all(|pair| pair[0] < pair[1]);
    let record = json!({
        "kind": "present_samples",
        "phase": phase.name(),
        "phase_start_elapsed_us": phase_started
            .saturating_duration_since(fixture_started)
            .as_micros()
            .min(u128::from(u64::MAX)) as u64,
        "phase_stop_elapsed_us": phase_stopped
            .saturating_duration_since(fixture_started)
            .as_micros()
            .min(u128::from(u64::MAX)) as u64,
        "present_count": present_start_elapsed_us.len(),
        "present_start_elapsed_us": present_start_elapsed_us,
        "present_end_elapsed_us": present_end_elapsed_us,
        "window_id": *expected_window_id,
        "timestamps_strictly_increasing": timestamps_strictly_increasing,
        "clock": "std_instant_elapsed_us",
        "oracle": "gpui_window_present_attempt",
        "oracle_limitation": "records GPUI Window::present attempts after message delivery; not proof of DXGI Present success",
        "failure_code": failure_code.load(Ordering::Acquire),
    });

    match log.lock() {
        Ok(mut writer) => {
            if let Err(error) = writeln!(writer, "{record}") {
                eprintln!("failed to write present samples: {error}");
                failure_code.store(2, Ordering::Release);
            }
        }
        Err(error) => {
            eprintln!("event log mutex poisoned while writing present samples: {error}");
            failure_code.store(2, Ordering::Release);
        }
    }
}

fn exact_window(title: &[u16], expected_process_id: u32) -> Option<isize> {
    let window = unsafe { FindWindowW(std::ptr::null(), title.as_ptr()) };
    if window == 0 {
        return None;
    }

    let mut actual_process_id = 0u32;
    let thread_id = unsafe { GetWindowThreadProcessId(window, &mut actual_process_id) };
    (thread_id != 0 && actual_process_id == expected_process_id).then_some(window)
}

fn post_message(window: isize, message: u32, wparam: usize, lparam: isize) -> bool {
    (unsafe { PostMessageW(window, message, wparam, lparam) }) != 0
}

fn post_message_with_error(
    window: isize,
    message: u32,
    wparam: usize,
    lparam: isize,
) -> Result<(), u32> {
    unsafe { SetLastError(0) };
    if unsafe { PostMessageW(window, message, wparam, lparam) } != 0 {
        Ok(())
    } else {
        Err(unsafe { GetLastError() })
    }
}

fn key_lparam(previously_down: bool) -> isize {
    let previous_state = if previously_down { 1u32 << 30 } else { 0 };
    (1 | (u32::from(A_SCAN_CODE) << 16) | previous_state) as i32 as isize
}

fn keyboard_input(key_up: bool) -> NativeInput {
    NativeInput {
        input_type: INPUT_KEYBOARD,
        data: InputData {
            keyboard: KeyboardInput {
                scan_code: A_SCAN_CODE,
                flags: KEYEVENTF_SCANCODE | if key_up { KEYEVENTF_KEYUP } else { 0 },
                ..KeyboardInput::default()
            },
        },
    }
}

fn mouse_input(delta_x: i32) -> NativeInput {
    NativeInput {
        input_type: INPUT_MOUSE,
        data: InputData {
            mouse: MouseInput {
                delta_x,
                flags: MOUSEEVENTF_MOVE | MOUSEEVENTF_MOVE_NOCOALESCE,
                ..MouseInput::default()
            },
        },
    }
}

fn send_native_input(input: &NativeInput) -> bool {
    (unsafe { SendInput(1, input, std::mem::size_of::<NativeInput>() as i32) }) == 1
}

fn run_deadline_paced(
    duration: Duration,
    interval: Duration,
    mut inject: impl FnMut(u64) -> bool,
) -> WorkloadStats {
    let started = Instant::now();
    let slots = (duration.as_nanos() / interval.as_nanos()).min(u128::from(u32::MAX)) as u32;
    let mut stats = WorkloadStats::default();

    for slot in 1..=slots {
        stats.requested += 1;
        let deadline = started + interval * slot;
        let now = Instant::now();
        if now > deadline + interval {
            stats.missed += 1;
            continue;
        }
        if now < deadline {
            thread::sleep(deadline - now);
        }
        if inject(u64::from(slot)) {
            stats.accepted += 1;
        } else {
            stats.failed += 1;
        }
    }

    stats
}

fn start_post_flood(
    window: isize,
) -> std::io::Result<(
    Arc<AtomicBool>,
    Arc<AtomicPostStats>,
    thread::JoinHandle<()>,
)> {
    let running = Arc::new(AtomicBool::new(true));
    let stats = Arc::new(AtomicPostStats::default());
    let running_thread = running.clone();
    let stats_thread = stats.clone();
    let handle = thread::Builder::new()
        .name("gpui-present-post-flood".to_string())
        .spawn(move || {
            while running_thread.load(Ordering::Acquire) {
                let mut accepted_any = false;
                for _ in 0..POST_BATCH {
                    if !running_thread.load(Ordering::Acquire) {
                        break;
                    }
                    stats_thread.requested.fetch_add(1, Ordering::Relaxed);
                    match post_message_with_error(window, WM_NULL, 0, 0) {
                        Ok(()) => {
                            accepted_any = true;
                            stats_thread.accepted.fetch_add(1, Ordering::Relaxed);
                        }
                        Err(ERROR_NOT_ENOUGH_QUOTA) => {
                            stats_thread.quota_failures.fetch_add(1, Ordering::Relaxed);
                        }
                        Err(_) => {
                            stats_thread.failed.fetch_add(1, Ordering::Relaxed);
                        }
                    }
                }
                if !accepted_any {
                    thread::yield_now();
                }
            }
        })?;
    Ok((running, stats, handle))
}

fn stop_post_flood(
    running: Arc<AtomicBool>,
    stats: Arc<AtomicPostStats>,
    handle: thread::JoinHandle<()>,
    failure_code: &AtomicI32,
) -> WorkloadStats {
    running.store(false, Ordering::Release);
    if handle.join().is_err() {
        eprintln!("posted-message producer panicked");
        failure_code.store(3, Ordering::Release);
    }
    stats.snapshot()
}

unsafe extern "system" fn drain_timer_callback(
    window: isize,
    _message: u32,
    timer_id: usize,
    _time: u32,
) {
    if unsafe { KillTimer(window, timer_id) } == 0 {
        DRAIN_TIMER_FAILED.store(true, Ordering::Release);
    }
    DRAINED.fetch_add(1, Ordering::AcqRel);
}

fn wait_for_drain(window: isize, failure_code: &AtomicI32) -> bool {
    let previous_drains = DRAINED.load(Ordering::Acquire);
    DRAIN_TIMER_FAILED.store(false, Ordering::Release);
    DRAIN_ARMED.store(true, Ordering::Release);
    unsafe {
        SendMessageW(window, WM_GPUI_KEYDOWN, VK_A as usize, key_lparam(false));
    }

    if DRAIN_ARMED.swap(false, Ordering::AcqRel) {
        eprintln!("drain sentinel was not dispatched to the GPUI key listener");
        failure_code.store(4, Ordering::Release);
        return false;
    }

    let deadline = Instant::now() + DRAIN_TIMEOUT;
    while DRAINED.load(Ordering::Acquire) == previous_drains && Instant::now() < deadline {
        thread::sleep(Duration::from_millis(2));
    }

    if DRAINED.load(Ordering::Acquire) == previous_drains {
        eprintln!("message-queue drain timed out");
        failure_code.store(4, Ordering::Release);
        return false;
    }
    if DRAIN_TIMER_FAILED.load(Ordering::Acquire) {
        eprintln!("message-queue drain timer failed");
        failure_code.store(4, Ordering::Release);
        return false;
    }
    true
}

fn foreground_matches(window: isize, expected_process_id: u32) -> bool {
    let foreground = unsafe { GetForegroundWindow() };
    let mut foreground_process_id = 0;
    unsafe { GetWindowThreadProcessId(foreground, &mut foreground_process_id) };
    foreground == window && foreground_process_id == expected_process_id
}

fn ensure_foreground(window: isize, expected_process_id: u32) -> bool {
    if foreground_matches(window, expected_process_id) {
        return true;
    }
    unsafe {
        SetForegroundWindow(window);
    }
    let deadline = Instant::now() + Duration::from_secs(2);
    while Instant::now() < deadline {
        if foreground_matches(window, expected_process_id) {
            return true;
        }
        thread::sleep(Duration::from_millis(25));
    }
    false
}

fn wait_for_setup(
    title: &[u16],
    expected_process_id: u32,
    start_signal: Option<&PathBuf>,
) -> Option<isize> {
    let deadline = Instant::now() + SETUP_TIMEOUT;
    let window = loop {
        if let Some(window) = exact_window(title, expected_process_id) {
            break window;
        }
        if Instant::now() >= deadline {
            return None;
        }
        thread::sleep(Duration::from_millis(10));
    };

    if let Some(start_signal) = start_signal {
        while !start_signal.is_file() {
            if Instant::now() >= deadline {
                return None;
            }
            thread::sleep(Duration::from_millis(25));
        }
    }

    while !foreground_matches(window, expected_process_id) {
        if Instant::now() >= deadline {
            return None;
        }
        thread::sleep(Duration::from_millis(25));
    }
    Some(window)
}

fn merge_post_stats(stats: &mut WorkloadStats, posts: WorkloadStats) {
    stats.post_requested = posts.post_requested;
    stats.post_accepted = posts.post_accepted;
    stats.post_failed = posts.post_failed;
    stats.post_quota_failures = posts.post_quota_failures;
}

fn release_key(stats: &mut WorkloadStats, failure_code: &AtomicI32) {
    stats.requested += 1;
    if send_native_input(&keyboard_input(true)) {
        stats.accepted += 1;
    } else {
        stats.failed += 1;
        failure_code.store(5, Ordering::Release);
    }
}

fn run_key_input(failure_code: &AtomicI32) -> WorkloadStats {
    let mut stats = run_deadline_paced(WORKLOAD_DURATION, KEY_INTERVAL, |_| {
        send_native_input(&keyboard_input(false))
    });
    release_key(&mut stats, failure_code);
    stats
}

fn run_key_dispatch_with_posted_flood(window: isize, failure_code: &AtomicI32) -> WorkloadStats {
    let Ok((running, post_stats, flood)) = start_post_flood(window) else {
        eprintln!("failed to spawn posted-message producer");
        failure_code.store(3, Ordering::Release);
        return WorkloadStats {
            failed: 1,
            ..WorkloadStats::default()
        };
    };
    let mut stats = run_deadline_paced(WORKLOAD_DURATION, KEY_INTERVAL, |slot| {
        unsafe {
            SendMessageW(
                window,
                WM_GPUI_KEYDOWN,
                VK_A as usize,
                key_lparam(slot != 1),
            );
        }
        true
    });
    let posts = stop_post_flood(running, post_stats, flood, failure_code);
    merge_post_stats(&mut stats, posts);
    stats
}

fn run_mouse_input() -> WorkloadStats {
    run_deadline_paced(WORKLOAD_DURATION, MOUSE_INTERVAL, |slot| {
        let delta_x = if slot % 2 == 1 { 8 } else { -8 };
        send_native_input(&mouse_input(delta_x))
    })
}

fn run_mouse_input_with_posted_flood(window: isize, failure_code: &AtomicI32) -> WorkloadStats {
    let Ok((running, post_stats, flood)) = start_post_flood(window) else {
        eprintln!("failed to spawn posted-message producer");
        failure_code.store(3, Ordering::Release);
        return WorkloadStats {
            failed: 1,
            ..WorkloadStats::default()
        };
    };
    let mut stats = run_mouse_input();
    let posts = stop_post_flood(running, post_stats, flood, failure_code);
    merge_post_stats(&mut stats, posts);
    stats
}

fn run_posted_only(window: isize, failure_code: &AtomicI32) -> WorkloadStats {
    let Ok((running, post_stats, flood)) = start_post_flood(window) else {
        eprintln!("failed to spawn posted-message producer");
        failure_code.store(3, Ordering::Release);
        return WorkloadStats {
            failed: 1,
            ..WorkloadStats::default()
        };
    };
    thread::sleep(WORKLOAD_DURATION);
    stop_post_flood(running, post_stats, flood, failure_code)
}

fn center_cursor_in_window(window: isize) -> Option<NativePoint> {
    let mut rectangle = NativeRectangle::default();
    if unsafe { GetClientRect(window, &mut rectangle) } == 0 {
        return None;
    }
    let mut center = NativePoint {
        x: rectangle.left + (rectangle.right - rectangle.left) / 2,
        y: rectangle.top + (rectangle.bottom - rectangle.top) / 2,
    };
    if unsafe { ClientToScreen(window, &mut center) } == 0 {
        return None;
    }
    if unsafe { SetCursorPos(center.x, center.y) } == 0 {
        return None;
    }
    (cursor_position() == Some(center) && unsafe { WindowFromPoint(center) } == window)
        .then_some(center)
}

fn restore_input_state(
    saved_cursor: Option<NativePoint>,
    native_key_injected: bool,
    failure_code: &AtomicI32,
) -> bool {
    let key_up_succeeded = !native_key_injected || send_native_input(&keyboard_input(true));
    if native_key_injected {
        thread::sleep(Duration::from_millis(20));
    }
    let key_released = !native_key_injected || (unsafe { GetAsyncKeyState(VK_A) } & i16::MIN) == 0;
    let cursor_restored = saved_cursor.is_none_or(|point| {
        (unsafe { SetCursorPos(point.x, point.y) }) != 0 && cursor_position() == Some(point)
    });
    let restored = key_up_succeeded && key_released && cursor_restored;
    if !restored {
        eprintln!(
            "input cleanup failed: key_up={key_up_succeeded} key_released={key_released} cursor_restored={cursor_restored}"
        );
        failure_code.store(5, Ordering::Release);
    }
    restored
}

fn run_controller(
    title: String,
    counters: Arc<Counters>,
    log: EventLog,
    failure_code: Arc<AtomicI32>,
    start_signal: Option<PathBuf>,
    mut present_collector: FrameTimingCollector,
) {
    let expected_process_id = process::id();
    let wide_title: Vec<u16> = title.encode_utf16().chain(std::iter::once(0)).collect();
    let mut expected_window_id = None;
    let Some(window) = wait_for_setup(&wide_title, expected_process_id, start_signal.as_ref())
    else {
        eprintln!("could not find the focused fixture window before the setup deadline");
        failure_code.store(6, Ordering::Release);
        if let Some(window) = exact_window(&wide_title, expected_process_id) {
            post_message(window, WM_CLOSE, 0, 0);
        }
        return;
    };
    WINDOW_HANDLE.store(window, Ordering::Release);
    let Some(_foreground_lock) = ForegroundLock::acquire() else {
        eprintln!("could not lock the fixture foreground window");
        failure_code.store(7, Ordering::Release);
        post_message(window, WM_CLOSE, 0, 0);
        return;
    };
    write_boundary(
        &log,
        &failure_code,
        "start_signal_verified",
        None,
        None,
        &counters,
        WorkloadStats::default(),
    );

    let saved_cursor = cursor_position();
    if saved_cursor.is_none() {
        eprintln!("could not record the cursor position before the fixture");
        failure_code.store(7, Ordering::Release);
    }
    if (unsafe { GetAsyncKeyState(VK_A) } & i16::MIN) != 0 {
        eprintln!("physical A key is down; refusing to start the fixture");
        failure_code.store(7, Ordering::Release);
    }

    let control_started = Instant::now();
    counters
        .phase
        .store(Phase::Control as u64, Ordering::Release);
    write_boundary(
        &log,
        &failure_code,
        "control_start",
        Some(Phase::Control),
        Some(control_started),
        &counters,
        WorkloadStats::default(),
    );
    thread::sleep(CONTROL_DURATION);
    let control_stopped = Instant::now();
    write_boundary(
        &log,
        &failure_code,
        "control_stop",
        Some(Phase::Control),
        Some(control_started),
        &counters,
        WorkloadStats::default(),
    );
    wait_for_drain(window, &failure_code);
    write_present_samples(
        &log,
        &failure_code,
        Phase::Control,
        control_started,
        control_stopped,
        &mut present_collector,
        &mut expected_window_id,
    );

    let phases = [
        Phase::KeyInput,
        Phase::KeyDispatchWithPostedFlood,
        Phase::MouseInput,
        Phase::MouseInputWithPostedFlood,
        Phase::PostedOnly,
    ];
    let mut native_key_injected = false;
    for phase in phases {
        if failure_code.load(Ordering::Acquire) != 0
            || !ensure_foreground(window, expected_process_id)
        {
            if failure_code.load(Ordering::Acquire) == 0 {
                eprintln!("fixture lost foreground focus before {}", phase.name());
                failure_code.store(7, Ordering::Release);
            }
            break;
        }

        if matches!(phase, Phase::MouseInput | Phase::MouseInputWithPostedFlood)
            && center_cursor_in_window(window).is_none()
        {
            eprintln!("failed to center and verify the cursor before mouse input");
            failure_code.store(7, Ordering::Release);
            break;
        }

        counters.phase.store(phase as u64, Ordering::Release);
        let phase_started = Instant::now();
        write_boundary(
            &log,
            &failure_code,
            "phase_start",
            Some(phase),
            Some(phase_started),
            &counters,
            WorkloadStats::default(),
        );
        let stats = match phase {
            Phase::Control => WorkloadStats::default(),
            Phase::KeyInput => {
                native_key_injected = true;
                run_key_input(&failure_code)
            }
            Phase::KeyDispatchWithPostedFlood => {
                run_key_dispatch_with_posted_flood(window, &failure_code)
            }
            Phase::MouseInput => run_mouse_input(),
            Phase::MouseInputWithPostedFlood => {
                run_mouse_input_with_posted_flood(window, &failure_code)
            }
            Phase::PostedOnly => run_posted_only(window, &failure_code),
        };
        let phase_stopped = Instant::now();
        write_boundary(
            &log,
            &failure_code,
            "workload_stop",
            Some(phase),
            Some(phase_started),
            &counters,
            stats,
        );

        if !foreground_matches(window, expected_process_id) {
            eprintln!("fixture lost foreground focus during {}", phase.name());
            failure_code.store(7, Ordering::Release);
            break;
        }

        if !wait_for_drain(window, &failure_code) {
            break;
        }
        write_boundary(
            &log,
            &failure_code,
            "phase_drained",
            Some(phase),
            Some(phase_started),
            &counters,
            stats,
        );
        write_present_samples(
            &log,
            &failure_code,
            phase,
            phase_started,
            phase_stopped,
            &mut present_collector,
            &mut expected_window_id,
        );
    }

    let restored = restore_input_state(saved_cursor, native_key_injected, &failure_code);
    write_boundary(
        &log,
        &failure_code,
        "cleanup_restored",
        None,
        None,
        &counters,
        WorkloadStats {
            accepted: u64::from(restored),
            failed: u64::from(!restored),
            ..WorkloadStats::default()
        },
    );
    if !post_message(window, WM_CLOSE, 0, 0) {
        eprintln!("failed to close the fixture window");
        failure_code.store(8, Ordering::Release);
        unsafe {
            SendMessageW(window, WM_CLOSE, 0, 0);
        }
    }
}

struct PresentStarvation {
    focus_handle: FocusHandle,
    counters: Arc<Counters>,
}

impl PresentStarvation {
    fn new(
        window: &mut Window,
        cx: &mut Context<Self>,
        counters: Arc<Counters>,
        log: &EventLog,
        failure_code: &AtomicI32,
    ) -> Self {
        let focus_handle = cx.focus_handle();
        window.focus(&focus_handle, cx);
        write_boundary(
            log,
            failure_code,
            "view_ready",
            None,
            None,
            &counters,
            WorkloadStats::default(),
        );
        Self {
            focus_handle,
            counters,
        }
    }

    fn on_key_down(&mut self, _: &KeyDownEvent, _: &mut Window, cx: &mut Context<Self>) {
        if DRAIN_ARMED.swap(false, Ordering::AcqRel) {
            let window = WINDOW_HANDLE.load(Ordering::Acquire);
            let timer = unsafe { SetTimer(window, DRAIN_TIMER_ID, 1, Some(drain_timer_callback)) };
            if timer == 0 {
                DRAIN_TIMER_FAILED.store(true, Ordering::Release);
                DRAINED.fetch_add(1, Ordering::AcqRel);
            }
            return;
        }

        self.counters.keys.fetch_add(1, Ordering::AcqRel);
        cx.notify();
    }

    fn on_mouse_move(&mut self, _: &MouseMoveEvent, _: &mut Window, cx: &mut Context<Self>) {
        self.counters.mouse_moves.fetch_add(1, Ordering::AcqRel);
        cx.notify();
    }
}

impl Render for PresentStarvation {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let render_count = self.counters.renders.fetch_add(1, Ordering::AcqRel) + 1;
        self.counters
            .animation_requests
            .fetch_add(1, Ordering::AcqRel);
        window.request_animation_frame();

        let key_count = self.counters.keys.load(Ordering::Acquire);
        let mouse_move_count = self.counters.mouse_moves.load(Ordering::Acquire);
        let phase = self.counters.phase.load(Ordering::Acquire);
        let phase_name = match phase {
            0 => Phase::Control.name(),
            1 => Phase::KeyInput.name(),
            2 => Phase::KeyDispatchWithPostedFlood.name(),
            3 => Phase::MouseInput.name(),
            4 => Phase::MouseInputWithPostedFlood.name(),
            5 => Phase::PostedOnly.name(),
            _ => "setup",
        };
        let background = if render_count.is_multiple_of(2) {
            rgb(0x173b57)
        } else {
            rgb(0x8a2d2d)
        };

        div()
            .id("gpui-present-starvation-root")
            .track_focus(&self.focus_handle)
            .on_key_down(cx.listener(Self::on_key_down))
            .on_mouse_move(cx.listener(Self::on_mouse_move))
            .size_full()
            .flex()
            .flex_col()
            .justify_center()
            .items_center()
            .gap_4()
            .bg(background)
            .text_color(rgb(0xffffff))
            .text_xl()
            .child("GPUI Windows present-starvation fixture")
            .child(format!("phase: {phase_name}"))
            .child(format!("key dispatches: {key_count}"))
            .child(format!("mouse moves: {mouse_move_count}"))
            .child(format!("render calls: {render_count}"))
    }
}

fn main() {
    let process_id = process::id();
    let title = format!("GPUI Present Starvation PID {process_id}");
    let default_log_directory = "D:/tmp/zed-gpui-present-starvation/runtime";
    if let Err(error) = std::fs::create_dir_all(default_log_directory) {
        eprintln!("failed to create runtime log directory: {error}");
        process::exit(1);
    }
    let log_path = env::var_os("GPUI_PRESENT_ETL_LOG").unwrap_or_else(|| {
        format!("{default_log_directory}/gpui-present-starvation-{process_id}.jsonl").into()
    });
    let log_file = match OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(log_path)
    {
        Ok(log_file) => log_file,
        Err(error) => {
            eprintln!("failed to create GPUI present-starvation event log: {error}");
            process::exit(1);
        }
    };
    let log = Arc::new(Mutex::new(log_file));
    let failure_code = Arc::new(AtomicI32::new(0));
    let counters = Arc::new(Counters {
        phase: AtomicU64::new(u64::MAX),
        ..Counters::default()
    });
    if STARTED.set(Instant::now()).is_err() {
        eprintln!("fixture start time was initialized more than once");
        process::exit(1);
    }
    write_boundary(
        &log,
        &failure_code,
        "process_start",
        None,
        None,
        &counters,
        WorkloadStats::default(),
    );

    let quit_probe = env::var_os("GPUI_PRESENT_ETL_QUIT_PROBE").is_some_and(|value| value == "1");
    let quit_probe_release_signal =
        env::var_os("GPUI_PRESENT_ETL_QUIT_PROBE_RELEASE_SIGNAL").map(PathBuf::from);
    let controller = if quit_probe {
        None
    } else {
        profiler::set_trace_enabled(true);
        let present_collector = FrameTimingCollector::new();
        let start_signal = env::var_os("GPUI_PRESENT_ETL_START_SIGNAL").map(PathBuf::from);
        match thread::Builder::new()
            .name("gpui-present-controller".to_string())
            .spawn({
                let counters = counters.clone();
                let log = log.clone();
                let failure_code = failure_code.clone();
                let title = title.clone();
                move || {
                    run_controller(
                        title,
                        counters,
                        log,
                        failure_code,
                        start_signal,
                        present_collector,
                    )
                }
            }) {
            Ok(controller) => Some(controller),
            Err(error) => {
                eprintln!("failed to spawn fixture controller: {error}");
                process::exit(1);
            }
        }
    };

    let app_log = log.clone();
    let app_counters = counters.clone();
    let app_failure_code = failure_code.clone();
    application().run(move |cx: &mut App| {
        let bounds = Bounds::centered(None, size(px(900.0), px(600.0)), cx);
        let view_log = app_log.clone();
        let view_counters = app_counters.clone();
        let view_failure_code = app_failure_code.clone();
        let window_title = title.clone();
        if let Err(error) = cx.open_window(
            WindowOptions {
                window_bounds: Some(WindowBounds::Windowed(bounds)),
                titlebar: Some(TitlebarOptions {
                    title: Some(window_title.into()),
                    ..Default::default()
                }),
                ..Default::default()
            },
            move |window, cx| {
                cx.new(|cx| {
                    PresentStarvation::new(
                        window,
                        cx,
                        view_counters.clone(),
                        &view_log,
                        &view_failure_code,
                    )
                })
            },
        ) {
            eprintln!("failed to open synthetic GPUI window: {error}");
            app_failure_code.store(9, Ordering::Release);
            return;
        }
        cx.activate(true);
        if let Some(release_signal) = quit_probe_release_signal.as_ref() {
            let deadline = Instant::now() + SETUP_TIMEOUT;
            while !release_signal.is_file() {
                if Instant::now() >= deadline {
                    eprintln!("quit-probe release signal was not created before the deadline");
                    app_failure_code.store(10, Ordering::Release);
                    return;
                }
                thread::sleep(Duration::from_millis(1));
            }
        }
    });

    if let Some(controller) = controller {
        if controller.join().is_err() {
            eprintln!("fixture controller panicked");
            failure_code.store(3, Ordering::Release);
        }
        profiler::set_trace_enabled(false);
    }
    write_boundary(
        &log,
        &failure_code,
        "process_stop",
        None,
        None,
        &counters,
        WorkloadStats::default(),
    );
    match log.lock() {
        Ok(mut writer) => {
            if let Err(error) = writer.flush() {
                eprintln!("failed to flush event log: {error}");
                failure_code.store(2, Ordering::Release);
            }
        }
        Err(error) => {
            eprintln!("event log mutex poisoned during flush: {error}");
            failure_code.store(2, Ordering::Release);
        }
    }
    process::exit(failure_code.load(Ordering::Acquire));
}
