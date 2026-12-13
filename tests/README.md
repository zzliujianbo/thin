# Offline test workflow

Use `python3 -B tests/run.py <group>` from the repository root. The runner defaults to Debug and `-j1`, gives test children a 32 MiB stack, drops DAC-bypass capabilities when run as root, and records logs, timing and source identities under `.zig-cache/workflow/`. Use `--optimize ReleaseSmall` and `-j` as needed. `preflight` checks source syntax and formatting without executing product tests.

- `unit` and `unit-full` both run the same complete, unfiltered unit artifact.
- Linux-only `unit-sharded` reuses the existing six compiled owner artifacts (fast/ui/app/core/integration/daemon), with entry-local standard Run steps. Before any shard executes, a metadata-only guard queries the full compiled unit artifact and all six shard artifacts, requiring disjoint shard sets whose union equals full after excluding the exact root bookkeeping cases. The guard never runs full unit cases or needs fixture servers; unknown, missing, extra or duplicate cases fail. A cold sharded invocation therefore also compiles the full unit artifact for inventory; warm invocations can reuse all compiled artifacts but still query metadata and actually execute the shards. Individual owner entries, including fast, do not depend on this guard or full compilation. For controlled unit-only process parallelism use `python3 -B tests/run.py unit-sharded -j2`; this is not a claim that sharding is always faster. The unfiltered unit and release full gates are unchanged. On macOS use the existing `fast`/`unit-full` entries; the sharded and owner-daemon entries explicitly fail only when selected. Other owner groups have no cross-platform acceptance claim.
- `fast` selects the explicitly designated pure-computation files. `unit-ui`, `unit-app`, `unit-core`, `unit-integration`, and `unit-daemon` select individual layout owner groups. Each uses a generated root importing only selected owners, splitting the compilation dependency graph rather than merely filtering tests. Fast does not link native shims. These are not full coverage gates.
- `focus --filter 'distinctive named test'` filters the complete unit tree; an empty filter or a filter matching no product test fails. `render` runs the existing rendering selection.
- `app` runs the existing application acceptance fixture, not the unit-app group. `interaction`, `communication`, and `streaming` remain targeted fixture suites. `full` runs the complete offline gate, including project Memory tests in the unit suite and separate HTTP and PTY fixtures.

### Disk usage and cleanup

Run these commands from the project root. Omit `--dry-run` to perform the cleanup.

```sh
python3 -B tests/run.py cache-status
python3 -B tests/run.py clean --dry-run
python3 -B tests/run.py clean-all --dry-run
```

| Location under `.zig-cache/` | Automatic policy |
| --- | --- |
| `test-builds/` | Before a Zig test and after the child exits, usage above 4 GiB triggers removal of whole idle generations, oldest first, targeting 2 GiB. A warm current generation of at most 4 GiB survives. An oversized current generation can be retired immediately after use. |
| `workflow/` | Keep the latest 10 completed runs, including logs, summaries and optional stream reports. Remove older runs first if the files exceed 200 MiB. Always keep the newest completed run. |
| `test-failures/` | The subscription fixture removes its temporary workspace on success. After a failure it prints the private evidence path and keeps the latest three failed workspaces. |

`clean` also removes retired build generations below the threshold. `clean-all` removes all eligible idle test generations, completed logs, reports and marked failure workspaces. Save any needed evidence first. Neither command launches a build. Active runners share a lock, and cleanup needs exclusive access. Unrecognized or mounted directories, open files and inconclusive process checks are retained. Install `lsof` and `pgrep` for build cleanup. These are soft limits, so leave space for the running build.

Direct `zig build` calls and explicit `ZIG_LOCAL_CACHE_DIR` overrides bypass managed build rotation. Preflight only maintains run records. The runner leaves ordinary build outputs, the global Zig cache, arbitrary paths in `/tmp` and manually saved reports alone. Run `python3 -B tests/run.py subscription` to check the subscription fixture in isolation.

The build composes external test fragments into stable local-cache `generated-tests/<canonical-project-path-hash>/<variant>/src` trees according to `tests/layout.json`. The all, driver and individual group variants are isolated. The namespace hashes only the canonical project path, not source content, so separate checkouts sharing a local cache do not overwrite each other's trees and unrelated edits do not relocate generated inputs. Existing cache trees need no migration. Composition runs before each dependent compilation and only changes output files whose bytes differ, allowing ordinary compiled-artifact reuse. Test runs themselves are not cached: a warm invocation still executes test cases. The product executable, `check`, and exported presentation module use production `src` directly and do not depend on Python or composition.

### Locating and adding tests

The paths in [layout.json](layout.json) determine which owner receives each test. Within an owner, fragments are composed in manifest order and share its declarations. Place a new case in the matching topic file. Register a new file once with the same owner and container as its neighbors. The group commands and case names stay the same when moving a test between fragments of one owner.

| Area | Cases and shared helpers |
| --- | --- |
| TUI | [Topic files](unit/ui/tui/) use [UI fixtures](support/ui/tui.zig). Input, menus, tool display, frame geometry, history and delivery acknowledgements have separate files. |
| Client and host | [Daemon client](unit/daemon/client/), [session](unit/app/session/) and [session host](unit/app/session_host/) group cases by lifecycle, command, protocol and recovery behavior. |
| Runtime and tools | [Runtime units](unit/core/runtime/), [runtime integration](integration/tests/runtime/) and [tool units](unit/tools/tools/) retain their separate owners. |
| Terminal acceptance | [Application driver](roots/tests/app_pty_test.zig) dispatches scenarios. [PTY driver](roots/tests/pty_driver.zig) owns the process and terminal helpers. The other `pty_*.zig` modules cover approvals, queues, tool previews, settings and screen checks. |
| Daemon acceptance | [daemon_mock.py](product/daemon_mock.py) runs the scenarios and streaming comparison. [daemon_fixture.py](product/daemon_fixture.py) supplies the PTY, loopback model and isolated workspace. |

### Running timing checks

Keep PTY/communication and full timing gates at the default `-j1`, running them separately rather than concurrently with shards or other timing gates. `-j1` alone does not guarantee mutual exclusion of Run steps. On Linux, the `full` entry runs its own daemon latency fixture only after every other original full prerequisite completes (including tooling, unit, HTTP, the no-TCP listener check, probes, viewport and queued fixtures). A failed prerequisite prevents that final daemon fixture from running. The `communication` entry similarly runs its own daemon fixture after subscription and the no-TCP listener check complete, without depending on the rest of full. Each entry runs daemon once; direct `test-daemon` remains independent, and non-Linux full retains its existing direct dependencies without a daemon gate. These are entry-local dependency fences, not a global lock or a guarantee for explicitly combined targets. On a shared machine the 30 ms P95 is an experience target, not a functional pass condition. `STREAM_LATENCY` reports foreground and daemon separately (`target_met`, 1,600 samples, 2 ms send cadence). Pre-finish visibility, ordered and complete content, bounded backlog, request count and clean exit are still required. Historical failures remain recorded; a slow measurement alone does not identify its cause.

For streaming changes, prebuild both revisions with the same Zig version and optimization, stop other builds you control, then run `python3 -B tests/product/daemon_mock.py --compare-stream /path/to/old/thin /path/to/new/thin` on Linux. Each mode runs A/B/B/A once, on owned loopback and PTYs. Keep all four P95s and the two adjacent B-minus-A differences: consistently slower warrants investigation; mixed results are inconclusive. Do not retry until green or treat the two pairs as statistical proof.

On a reference host with scheduled Docker workloads, check once immediately before starting. Skip without running the fixture if any container is running or the check fails; do not stop containers or wait for an idle slot. For example, in the shell on that host:

```sh
if ids=$(docker ps -q) && [ -z "$ids" ]; then
    python3 -B tests/product/daemon_mock.py --compare-stream "$OLD_THIN" "$NEW_THIN"
else
    echo 'SKIP: Docker is busy or its status is unavailable'
fi
```

This is a reference run only, not an acceptance condition or a guarantee that the host stays idle. The executables are copied to a private temporary directory before timing; `TMPDIR` must allow execution.

## Linux stream diagnostics

Run `python3 -B tests/run.py diagnose-stream` separately from other build and timing jobs. It prints the managed private report path. To keep a report outside automatic retention, use `zig build diagnose-stream -j1 -- .zig-cache/stream-run.json` with a new file name. The diagnostic build never installs the probe. The normal executable and the standard gates do not collect stage or scheduler samples. This fixture measures behavior under the current host load. Keep the separate idle-host rules above for revision comparisons.

Each mode sends 1,600 synthetic sequence markers on owned loopback and retains the regular ordering, request count, bounded backlog and clean exit checks. The probe saves only numeric times in a private temporary directory after each process finishes. The optional report contains relative nanosecond offsets in `columns_ns` order, per-stage summaries and host counters. Each row in `chunks` is one sequence position. Missing or reversed timestamps fail the diagnostic.

| Timestamp | Event |
| --- | --- |
| sent | Fixture starts sending an SSE marker |
| parsed | Chat decoder is about to emit the text delta |
| owner | Session owner pops the bridge item |
| queued | Worker queues the event page for the watch socket |
| received | Client decodes the watch event |
| applied | TUI appends the text to the draft |
| draw / ready | Start and end of the first covering frame's draw |
| write | First successful terminal write for that frame, timed at syscall entry |
| batch_read | Last nonempty PTY read before the observation |
| observed | Regular screen oracle sees sequence coverage |

`STREAM_STAGES` reports P50, P95, P99 and maximum milliseconds. Percentiles from different stages do not add up. Coverage follows the same ordered source as frame delivery, including wrapped markers and sparse redraws. A write can be partial and a screen check can cover several reads. The last two intervals include PTY transport, batching, observer scheduling and screen processing. They do not measure how fast a real terminal emulator paints.

`STREAM_HOST` groups the approximately 50 ms Linux samples by whether their time interval overlaps a chunk taking more than 30 ms. Each interval counts once. CPU busy time excludes idle and I/O wait. PSI uses the change in the system's `some` stall counter. Each role's wait is the change in its main thread's `schedstat` run-queue wait. Missing counters are null. Values cover the actual sampled intervals, which can straddle the first or last chunk. A slow chunk's largest stage and concurrent host pressure are diagnostic clues. The additional observation work, different load across modes and coarse resource samples prevent causal attribution from a single run.

`over_target` counts late chunks. `slow_intervals` merges overlapping spans from send to observation, so a delayed batch counts once. `slowest` gives the slowest chunk's zero-based index, its longest stage and the indices of the host windows overlapping that stage. Within these windows, compare each role's process CPU time (`*_cpu_ms`) with its main thread's runtime (`*_main_ms`), wait and time slices. A window can include activity outside the stage. A zero slice count alone does not identify why the thread was idle.

For a deployment-style build, use `python3 -B tests/run.py diagnose-stream --optimize ReleaseSmall`. Keep the same observer version for both measurements. The screen fixture processes printable spans by row and caches marker scans of unchanged rows. The full sequence and backlog checks still run.

The report counts distinct first-write times for new text in `content_frames` and distinct screen observations in `visible_updates`. Neither counts all redraws. For each role, `*_cpu_ms` sums user and system CPU across all threads of that process, excluding descendants. `*_slices` counts main-thread scheduling slices, which can include preemptions. Use separate instrumentation to count wakeups. Totals sum intervals with valid endpoints. The frontend and worker together exclude the supervisor and Python observer. Keep observer costs separate.

For a local terminal, an inexpensive body frame keeps its 8 ms deadline during a burst. The frontend can let consecutive text or reasoning deltas share the remaining wait. A new state, command completion or input must still wake it. SSH and expensive redraws keep their slower burst cadence. Compare end-to-end latency, content frames, CPU time and main-thread slices together. Batching can move time from `applied_to_draw` to `received_to_applied` while reducing total latency.

Runner logs may contain test output and should be handled as private diagnostic artifacts. Any cached `run test` node invalidates fresh-run evidence, even alongside positive totals; cached compilation and Node fixture labels are not cached test nodes. Focused and unit selections require positive test-count evidence and reject zero-case run nodes. Sharded runs additionally require fresh positive `run test [group]` evidence for each of fast/ui/app/core/integration/daemon, not just a global sum. Missing or duplicate identities, cached nodes and zero-case nodes fail; different identities may have identical counts. Source hashes cover `build.zig` and recursive `src` and `tests` inputs, not the compiler or system dependencies. They are checked before and after each run. The offline gates never call a real model API; their network fixtures use owned local services.

A successful child normally returns its final text verbatim; even a report starting with `BLOCKED:` is a completed report. To declare missing information or a decision, the child returns exactly one JSON object, e.g. `{"thin_child_blocked":"Which release should I use?","report":"Checked both local manifests."}`. Both fields are required strings, the reason must not be blank, and `report` may be empty. Field order and JSON whitespace do not matter. Fenced examples, extra or duplicate fields, and malformed envelopes remain ordinary report text. The parent receives `status: blocked`, `reason` and the decoded `report` only for a valid declaration on an otherwise successful run; permission blocks, interruption, cancellation and cleanup failures are decided by the host.

The `unit-ui` notice tests distinguish a foreground action from an observation: two actions with the same caption may each produce a record, while polling or redrawing a published event produces none. Restore confirmation is shared by the manage outcome and owner advisory for one view, even if their captions differ. Settings replies carry `settings_notice: null | {id, kind, text}`; `unit-daemon` checks the typed form. These are publication receipts, not terminal frame ACKs or input authority.

For the delegation probe itself, run `python3 -B tests/test_subtasks_arithmetic.py` offline. Only with explicit permission, `python3 -B tests/product/subtasks_arithmetic.py --live /path/to/thin` uses the configured DeepSeek Flash account for up to five inference requests, with an isolated PTY and no automatic retry. It checks both child reports by ID and the final answer. An optional next-input suggestion is answered locally, not billed. This opt-in command is not part of any test gate.
