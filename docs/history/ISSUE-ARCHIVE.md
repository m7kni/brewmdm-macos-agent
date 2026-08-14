# GitHub issue archive — `brewmdm/macos-agent`

66 issues, archived 2026-08-14 when this repository moved from GitHub Issues to
Backlog.md. Each file is the issue body plus every comment, verbatim and unedited.

**Nothing loads this.** It is not indexed in the backlog and no agent instruction points at it.
It exists so that a judgement made once during condensation — that some passage was not worth
carrying forward — stays recoverable. The curated form is the board: closed work is condensed
into aggregated `Done` tasks, and work that was still open became ordinary tasks. Read those
first; come here only when you need the original wording.

Commit messages across this repository cite these numbers. `#NNN` resolves to
`docs/history/issues/NNNN.md`.


> ## Review this directory before any public release
>
> These files are **verbatim** issue bodies and comments, deliberately unedited so that a judgement
> made once during condensation stays recoverable. That means they contain operational detail the
> curated board does not: internal host aliases, tailnet host names, private LAN addresses, and
> machine names — including hosts that are not part of this system at all.
>
> Every BrewMDM repository is private until a project-wide public-release gate. **This directory is a
> blocker for that gate**, not an afterthought: scrub it or drop it as a deliberate step, and do not
> assume the PII sweep that covers `backlog/` also covered this. It does not — `backlog/` is written
> for readers and is swept; this is written for recovery and is not.

| Issue | Closed | Title |
|---|---|---|
| [#1](issues/0001.md) | 2026-08-02 | Build the bounded native Homebrew inventory collector |
| [#2](issues/0002.md) | 2026-08-03 | Record macOS 26/27 and Workbrew host capability matrix |
| [#3](issues/0003.md) | 2026-08-03 | Implement P-256 device identity and protocol proof conformance |
| [#4](issues/0004.md) | 2026-08-03 | Stage and recover device identity keys for rotation and re-enrollment |
| [#5](issues/0005.md) | 2026-08-03 | Report Homebrew inventory through ephemeral device sessions |
| [#6](issues/0006.md) | 2026-08-03 | Add in-memory interactive device enrollment transport |
| [#7](issues/0007.md) | 2026-08-03 | Implement atomic signed-policy trust and last-known-good state |
| [#8](issues/0008.md) | 2026-08-06 | Native macOS enrollment and status companion |
| [#9](issues/0009.md) | 2026-08-06 | macOS GUI: local signed status companion, not an Owner console |
| [#11](issues/0011.md) | 2026-08-06 | Implement test-root-only endpoint update verifier and stager |
| [#12](issues/0012.md) | 2026-08-08 | preinstall refuses correctly when Homebrew is absent, but exit 65 is unrecoverable from any log |
| [#13](issues/0013.md) | 2026-08-09 | Publish inventory after out-of-band Homebrew changes |
| [#14](issues/0014.md) | 2026-08-09 | Release gate cannot resolve the pinned protocol checkout, and fails with no output |
| [#15](issues/0015.md) | 2026-08-09 | Uninstall is permanently wedged on any endpoint that has actually run, and reports nothing |
| [#16](issues/0016.md) | 2026-08-09 | Expired cached device session wedges operation transport before fallback |
| [#17](issues/0017.md) | 2026-08-09 | Rollback floor and staged slot are writable by the service account — inert today, a root escalation the moment anything applies packages |
| [#18](issues/0018.md) | 2026-08-10 | Apply staged endpoint updates from a root, IPC-less, timer-driven job |
| [#19](issues/0019.md) | 2026-08-09 | Harden staged-update downloads against memory and expiry races |
| [#20](issues/0020.md) | 2026-08-09 | OpenDirectory deletion read-back false-fails once per service record during uninstall |
| [#21](issues/0021.md) | 2026-08-09 | Adversarially test the apply-failure terminal handoff store |
| [#22](issues/0022.md) | migrated | Wave 8 — daemon status seam: the seven approved protocol asks |
| [#23](issues/0023.md) | 2026-08-10 | Preserve main-window destination across status availability changes |
| [#24](issues/0024.md) | 2026-08-10 | Keep nonfinal Installer failures retryable without a terminal receipt |
| [#25](issues/0025.md) | 2026-08-10 | Complete the enrollment screen next-step guidance |
| [#26](issues/0026.md) | 2026-08-10 | Announce operation start and finish without progress motion |
| [#27](issues/0027.md) | 2026-08-10 | Guard copied diagnostics against enrollment and operation identifiers |
| [#28](issues/0028.md) | 2026-08-10 | Fence stale companion refreshes after awaited notifications |
| [#29](issues/0029.md) | 2026-08-10 | Reject unsafe pre-existing apply-attempt locks without mutating them |
| [#30](issues/0030.md) | 2026-08-10 | Reject unsafe pre-existing root apply locks without mutating them |
| [#31](issues/0031.md) | 2026-08-10 | Reject ordering-equivalent but identity-different apply releases |
| [#32](issues/0032.md) | 2026-08-10 | Reject hard-linked durable endpoint-update receipts |
| [#33](issues/0033.md) | 2026-08-10 | Deduplicate request outcomes across overlapping catalogue refreshes |
| [#34](issues/0034.md) | 2026-08-10 | Reject FIFO substitutions without blocking the root apply job |
| [#35](issues/0035.md) | 2026-08-10 | Reject FIFO substitutions without blocking daemon update reads |
| [#36](issues/0036.md) | 2026-08-10 | Reject FIFOs across remaining durable daemon reads |
| [#37](issues/0037.md) | 2026-08-10 | Reject a raced FIFO in Homebrew ownership migration |
| [#38](issues/0038.md) | migrated | Wave 6 — the release pipeline cannot produce a production build |
| [#39](issues/0039.md) | 2026-08-10 | Endpoint-update poll swallows every failure with no diagnostic, and is hiding a live one |
| [#40](issues/0040.md) | 2026-08-10 | Agent-version compatibility window can never match a real agent: every version is a semver prerelease |
| [#42](issues/0042.md) | 2026-08-12 | Central log-level configuration: the control plane sets error/warn/info/debug and endpoints pick it up |
| [#43](issues/0043.md) | migrated | Stream endpoint logs to the control plane: opt-in diagnostics first, audit-capable by design |
| [#44](issues/0044.md) | migrated | Reduce macos-mbp14 CI wall-clock without weakening the pinned CI policy |
| [#45](issues/0045.md) | 2026-08-10 | postinstall fails the whole upgrade on a launchctl bootout/bootstrap race |
| [#46](issues/0046.md) | 2026-08-10 | The endpoint-update poll interval equals the device session idle lifetime, so every poll races its own credential's expiry |
| [#47](issues/0047.md) | 2026-08-10 | Admission rejects on the endpoint a manifest it provably accepts off-endpoint, with identical inputs |
| [#48](issues/0048.md) | 2026-08-10 | The build variant has two independent sources of truth: a compile-time define and a shell variable |
| [#49](issues/0049.md) | 2026-08-13 | Agent observability: state what you are, not just what happened |
| [#50](issues/0050.md) | 2026-08-10 | The apply job's thrown failures produce no terminal outcome at all, so an assignment sits at staged invisibly |
| [#51](issues/0051.md) | 2026-08-11 | Collect formula licence during inventory collection |
| [#52](issues/0052.md) | migrated | Brew command telemetry: record at the containment gate, aggregate within bounds, report |
| [#53](issues/0053.md) | 2026-08-11 | Execute the widened allowlisted brew command vocabulary, re-validated against the compiled allowlist |
| [#54](issues/0054.md) | 2026-08-11 | Apply centrally managed HOMEBREW_* configuration to managed Homebrew invocations |
| [#55](issues/0055.md) | migrated | Design: unified-log persistence for selected diagnostics levels |
| [#56](issues/0056.md) | migrated | Design: custom-attribute script execution |
| [#57](issues/0057.md) | 2026-08-12 | Track Apple developer account signing-identity migration |
| [#58](issues/0058.md) | 2026-08-13 | Signing-identity change orphans the device identity key in the System keychain and permanently blocks enrolment |
| [#59](issues/0059.md) | 2026-08-12 | Inventory publication is reported as failed while it is succeeding, and brewmdm status reports a healthy endpoint as not converging |
| [#60](issues/0060.md) | 2026-08-13 | Empty managed Homebrew configuration removes process safety defaults |
| [#61](issues/0061.md) | migrated | Protected signing is scheduled by a label that now spans two machines, so which host signs a release is arbitrary |
| [#62](issues/0062.md) | migrated | Bootstrap Homebrew from the official installer when the package finds no prefix |
| [#63](issues/0063.md) | 2026-08-13 | Uninstaller and reset runbook leave the device identity key in the System keychain |
| [#64](issues/0064.md) | migrated | Policy acknowledgements are only emitted at daemon start: a revision delivered to a running daemon is never acknowledged |
| [#65](issues/0065.md) | 2026-08-14 | Scheduled containment tests do not prove durable reservation or immediate pre-state refusal |
| [#66](issues/0066.md) | 2026-08-14 | Prove production WebSocket close terminates the Foundation task and session |
| [#67](issues/0067.md) | 2026-08-14 | Product identifiers are hard-coded uk.brewmdm literals; production will use app.brewmdm |
| [#68](issues/0068.md) | 2026-08-14 | Harden installer and packaging harnesses against fail-open substitutes |
