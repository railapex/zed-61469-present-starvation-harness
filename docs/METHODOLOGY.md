# Methodology

## The question

Zed issue #61469 looked like a held-key freeze, but the application continued
to process key callbacks and render new scenes. The missing operation was frame
delivery. On Windows, GPUI's vsync worker invalidates a window with
`RDW_INVALIDATE`; Windows synthesizes `WM_PAINT` only when higher-priority
message classes stop winning selection.

The harness therefore tests queue classes directly. It does not use visible
motion or render counts as a proxy for presentation.

## Fixture contract

The Rust fixture owns one GPUI window and one controller thread. It:

- keeps frame demand active across all phases;
- emits JSONL events on one `Instant` clock;
- records exact phase start, stop, and low-priority timer-drain boundaries;
- uses `SendInput` for true keyboard and mouse input-class work;
- uses `MOUSEEVENTF_MOVE_NOCOALESCE` for the 1 kHz mouse phases;
- uses a separate saturated `WM_NULL` producer for posted-class pressure;
- uses a sent GPUI key-dispatch message in the key-plus-posted phase so key
  progress is observable while the posted FIFO stays saturated;
- records requested, accepted, dispatched, failed, render, animation, and
  present-attempt counters;
- restores input state and closes itself.

Posted `WM_MOUSEMOVE` is intentionally not used: that would test the posted
queue again rather than hardware/injected input ordering.

## Six phases

| Phase | Queue shape | Question |
|---|---|---|
| control | no pressure | What is the local display cadence? |
| key input | `QS_INPUT` at 60 Hz | Does pure keyboard input fail? |
| key + posted | sent key dispatch plus posted FIFO pressure | Can paint progress while application/key work continues? |
| mouse input | `QS_INPUT` at 1 kHz, no coalescing | Does pure high-rate mouse input fail? |
| mouse + posted | input plus posted FIFO pressure | Can both paint and hardware input progress? |
| posted only | posted FIFO pressure, no input hook | Is the repair general or input-callback-specific? |

Pure key and pure mouse input were healthy on frozen main in this environment.
The combined posted phases make the priority failure deterministic.

## Rows and rotation

Each evidence commit changes only the fixture from its production revision.
The staging script requires:

- clean worktrees;
- declared production/evidence ancestry;
- no evidence merge commits;
- the same fixture Git blob in every row;
- isolated Cargo targets and disabled incremental compilation;
- matching staged EXE/PDB CodeView identities;
- recorded source, toolchain, command, size, and SHA-256 provenance.

The matrix rotates row order between repetitions. This reduces warm-cache,
thermal, driver, and background-load bias without pretending those sources of
variance disappear.

## Oracles

### GPUI profiler

`FrameTimingCollector` records `FrameEvent::Present` after message delivery
reaches `Window::present`. It shares the fixture's monotonic clock, which makes
phase attribution deterministic. It can still record an attempted platform
draw when the Windows backend later skips or swallows an error. The matrix
therefore calls it a platform-present attempt, never a successful DXGI present.

### PresentMon/ETW

PresentMon supplies the external DXGI verdict. The final submission run used
file-mode ETW with zero lost buffers/events and generated PresentMon data
offline. Those traces are private because ETW is system-wide evidence, not a
safe public test artifact.

## Integrity gates

A cell is excluded unless all applicable gates pass. They cover:

- exact row, source, fixture, executable, PDB, and presentation-tool identity;
- one target PID, one GPUI HWND, one session, and one window identity;
- foreground ownership before and during input phases;
- exact event cardinality and half-open phase boundaries;
- monotonic and finite presentation timestamps;
- all injected-input requests accounted for;
- at most one queued setup mouse move crossing the phase boundary;
- post requested/accepted/quota/other-failure accounting;
- UI-thread timer drain after every producer stops;
- input restoration, normal exit, and absence of target/capture processes.

Integrity is separate from behavior. Broken rows are expected to fail outcome
gates; they must still pass provenance, accounting, and cleanup.

## Outcome gates

The declared candidate must retain presentation relative to its own control:

- present rate at least 75% of control;
- mean interval no more than 1.5 control periods;
- p99 no more than the larger of three periods or 50 ms;
- maximum interval no more than the larger of six periods or 100 ms.

Input phases require all `SendInput` calls accepted, at least 99.5% of accepted
input dispatched, and at least 800 Hz dispatch for the 1 kHz mouse workload.
Posted phases require sustained accepted pressure with exact failure
accounting. Cross-row checks bound control CPU overhead and compare the
candidate with frozen main where the baseline performs the same real work.

Synthetic posted-message acceptance is reported but is not treated as user
workload throughput when frozen main skips the presentation and input work the
candidate performs.

## Why Candidate I won

Paint-only fairness restored roughly 144 Hz platform-present attempts but
delivered 0 Hz mouse input under the combined mouse-plus-posted phase. One
input per millisecond reached only 738 Hz. The final policy selects one paint
and at most four input messages once per millisecond, then returns to the normal
`GetMessageW` path.

The final matched ETW row sustained 143.957 presents/s and 999.948 mouse
dispatches/s under posted pressure, with an 8.131 ms maximum present gap. It
was the only row to pass all integrity, presentation, and input gates.

## Limits

- The guarantee applies only while GPUI's outer message loop regains control
  and each dispatched handler terminates.
- Foreign modal or nested pumps can retain the original priority problem.
- `TranslateMessage` may post `WM_CHAR` behind an existing posted backlog.
- The four-input batch is measured at 1 kHz. An 8 kHz requested challenge
  saturated the end-to-end input path around 2.5–3.0 kHz, so the evidence does
  not support a higher-rate claim.
- Device-loss recovery is separate. A combined rehearsal proves coexistence,
  not shared causation.
