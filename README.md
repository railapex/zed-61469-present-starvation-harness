# Zed #61469 Windows presentation-starvation harness

This repository contains the source-only laboratory used to reproduce and
measure [Zed issue #61469](https://github.com/zed-industries/zed/issues/61469).
It is deliberately separate from the proposed Zed patch: the upstream PR keeps
one small manual reproducer, while this lab carries the six-phase fixture,
multi-revision build staging, randomized matrix runner, provenance checks, and
strict outcome gates.

## What it tests

The failure is a Win32 message-class scheduling problem. GPUI can render while
Windows delays synthesized `WM_PAINT`; sustained posted traffic can also delay
hardware input. The fixture separates those queue shapes instead of treating
“held key” or “high-polling mouse” as the root cause.

Each run executes:

1. unloaded control animation;
2. 60 Hz keyboard input through `SendInput`;
3. 60 Hz GPUI key dispatch with a saturated `WM_NULL` posted queue;
4. 1 kHz uncoalesced mouse input through `SendInput`;
5. 1 kHz uncoalesced mouse input plus the posted flood;
6. posted flood with animation demand and no input progress hook.

The matrix rotates row order across repetitions. Every row uses the same
canonical fixture blob, isolated Cargo target, exact executable/PDB pair, and
the same display and phase timing.

## Why two presentation oracles exist

The repeated matrix uses GPUI's feature-gated `FrameEvent::Present` collector.
That is a deterministic message-delivery oracle: it proves execution reached
`Window::present`, but not that DXGI accepted a present.

PresentMon/ETW is the external check for actual swap-chain presentation. The
submission evidence used four matched zero-loss ETLs, kept private because ETW
can contain system-wide paths, process names, registry data, and memory
fragments. This repository contains no ETL, executable, PDB, raw log, privacy
dump, or machine inventory.

See [docs/METHODOLOGY.md](docs/METHODOLOGY.md) for the design and gates, and
[evidence/reference-results.json](evidence/reference-results.json) for the
source-only reference summary.

## Safety

Run this only on an unlocked, otherwise idle Windows desktop. The fixture
temporarily becomes the foreground window and injects keyboard and mouse input.
The row runner:

- accepts only `present_starvation.exe`;
- hashes the fixture, matching PDB, and PresentMon before launch;
- refuses an ambiguous pre-existing fixture or PresentMon process;
- records the original cursor/key state;
- restores owned input after a forced cleanup;
- validates exact PID, session, HWND, foreground ownership, exit, and cleanup.

Do not point the scripts at a real Zed or other application binary.

## Requirements

- Windows 11 with an unlocked interactive desktop
- PowerShell 7 (`pwsh`)
- Git and the Rust toolchain required by Zed
- a Zed checkout capable of building `gpui` examples
- PresentMon placed at `<kit>/presentmon.exe` for the matrix runner
- LLVM `llvm-readobj` and `llvm-pdbutil` available through the selected Rust
  toolchain for EXE/PDB identity checks

The harness was measured against frozen Zed base
`399258feeaf90ad8a3a208c99221ee87b6452f38`. The source rows are published as
immutable commits in the `railapex/zed` fork:

| Row | Role | Production | Evidence fixture |
|---|---|---|---|
| A | frozen main | `399258feeaf90ad8a3a208c99221ee87b6452f38` | `45639df2f4518a9926dac81ea52b8b1c20a58c09` |
| C | narrow key repair | `ae0e587ebb3326ca23b9825641c88ce577568e68` | `874f65d9979e61b48d70d4dc355f2c76b089c7bd` |
| D | rebased PR #61632 | `6c4e4bce69b7b4f4aedcd0dcec8eb731a155114a` | `686c441ea87a3ec9b3b0ad9ccade649612a5f7df` |
| I | bounded paint/input fairness | `0aca89dc1dd26c1d832d9bd4c6b2f8c3a409374b` | `1cb10a5cbfcf5130a8166875eecd569b4d4a4ee1` |

After measurement and human review, Row I's production change was squashed and
rebased without changing `crates/gpui_windows/src/platform.rs`. The current
[review branch](https://github.com/zed-industries/zed/compare/main...railapex:review/61469-general)
is `cf61a7492e940583b9d5b4af4841c0936fa76cfc`; its platform blob remains
`18eef35b622e2158707f6d6d709750c65c3fe630`. The table retains the measured
pre-squash commit so every recorded row stays bound to its original provenance.

The evidence commits share fixture Git blob
`113198e3c4d65fe7bf9e6f03d4f8fd5d8e3305eb` and source SHA-256
`f5a0efa9f8970a1e5af5152b1c14b461e7f85389a14fbebcea206d79eb899730`.

## Run the repeated matrix

Create one clean Zed worktree for each evidence commit, then stage four
byte-identical builds:

```powershell
pwsh -File scripts/Stage-Zed61469FourRowKit.ps1 `
  -AWorktree D:/work/zed-a `
  -AProductionSha 399258feeaf90ad8a3a208c99221ee87b6452f38 `
  -CWorktree D:/work/zed-c `
  -CProductionSha ae0e587ebb3326ca23b9825641c88ce577568e68 `
  -DWorktree D:/work/zed-d `
  -DProductionSha 6c4e4bce69b7b4f4aedcd0dcec8eb731a155114a `
  -CandidateWorktree D:/work/zed-i `
  -CandidateProductionSha 0aca89dc1dd26c1d832d9bd4c6b2f8c3a409374b `
  -CandidateName I `
  -OutputRoot D:/tmp/zed-61469-kit `
  -BuildRoot D:/tmp/zed-61469-build
```

Place a pinned `presentmon.exe` in `D:/tmp/zed-61469-kit`, then run the matrix
from the interactive desktop:

```powershell
pwsh -File scripts/Invoke-Zed61469Matrix.ps1 `
  -KitRoot D:/tmp/zed-61469-kit `
  -ArtifactRoot D:/tmp/zed-61469-matrix `
  -Repetitions 3
```

Use `-Smoke` first to run only the declared candidate once. The full matrix
returns nonzero when any required integrity or outcome gate fails.

## Repository checks

```powershell
pwsh -File scripts/Test-Harness.ps1
```

The check parses every PowerShell file, verifies the measured fixture hash,
checks the public package for private-environment markers, and confirms the
three public entry points expose their required parameters.

## Scope

This lab tests the outer GPUI Windows message loop. It does not claim coverage
for foreign modal/nested loops, a handler that never returns, device-loss
recovery, or input rates above the measured 1 kHz workload.

The exact ETW capture/finalization tooling is not published here. It contains
privacy policy specific to the capture machine and is not needed to reproduce
the deterministic matrix.

## License

As with Zed, this harness is dual-licensed under Apache 2.0 and GPL 3.0.
