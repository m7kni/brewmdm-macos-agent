---
id: BMA-0034
title: 'Spike: glibc floor and Swift toolchain across the D4 distro matrix'
status: Done
assignee:
  - '@codex'
created_date: '2026-08-17 09:17'
updated_date: '2026-08-21 17:31'
labels:
  - v2
  - scoping
milestone: m-2
dependencies: []
type: chore
ordinal: 34000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Spike for the v2 Linux programme (BMC-0044), from D4 and D15. **Deliverable is a written recommendation plus a proven build target.**

## What is settled

- **D4** — Ubuntu/Debian + RHEL + Fedora, x86_64 and arm64, latest major releases only.
- **D15** — static Swift stdlib on glibc (`--static-swift-stdlib`), so one binary per architecture serves all four distro families.

## What is not settled, and must be before the matrix is committed

**1. Which family has the oldest glibc at its latest major, and does a binary built there actually run on the other three?** Static Swift stdlib still leaves a glibc floor. Widening the floor later is far more painful than starting wide, so the build target has to be chosen up front and proven by execution on every family, not by version-number comparison.

**2. Swift toolchain availability on RHEL and Fedora build hosts.** Verified 2026-08-17 that Swift 6.1 builds the protocol layer on Ubuntu. **RHEL and Fedora are untested.** This is a CI question as much as a build one: the runner image is owned by `brewmdm/ci-tools`, and a new build target means a new image digest that does nothing until it is pinned in `rkps-awsinfra`.

**3. arm64 may already be forced.** CI here runs on a self-hosted arc-arm64 image, so if the first real Linux fleet is the runners themselves, arm64 is not optional. Establish this before scoping the matrix as x86_64-first.

## Explicitly rejected, do not re-open without new evidence

Fully static musl via the Swift Static Linux SDK. It removes the glibc floor entirely, but **static musl breaks NSS — and the agent calls `getpwnam`/`getgrnam` (6 sites each) for service-account resolution.** That would need reworking to parse `/etc/passwd` directly or resolve at install time. If the spike finds the glibc floor genuinely unworkable, musl returns to the table *with* that rework costed, not as a free swap.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 One build target is named, and a binary built there is proven to execute on the latest major of all four distro families on both architectures
- [x] #2 Swift toolchain availability is established by building on RHEL and Fedora hosts, not by reading support matrices
- [x] #3 The CI consequence is stated concretely: whether a new ci-tools image digest is needed and what must be pinned in rkps-awsinfra
- [x] #4 Whether arm64 is forced by the existing self-hosted runner estate is answered yes or no with evidence
- [x] #5 The glibc floor is stated as a specific version, and what happens when a supported distro moves past it is written down
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [x] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave 47 completion plan (2026-08-19):
1. Reuse the Wave 46 candidate matrix only as historical evidence and start with a fast OrbStack arm64/x86 sweep, naming emulation honestly.
2. Obtain native RHEL 10.2 and Fedora 44 x86_64 evidence on disposable oli LXCs with bridged DHCP; fall back to oli cloud-init VMs, then camden containers, only if the prior rung is non-viable. Use local OrbStack for native arm64. CT 130 remains read-only.
3. Establish real Swift toolchain builds on RHEL and Fedora, choose RHEL 10/glibc 2.39 as the candidate floor, and build one --static-swift-stdlib probe per architecture.
4. Record SHA-256 hashes and readelf GLIBC requirements, then execute those exact binaries on Ubuntu, Debian, RHEL, and Fedora latest-major cells for both architectures, recording the host rung per cell.
5. State the distro rollover policy, arm64 runner consequence, required ci-tools image change, and rkps-awsinfra pin consequence without mutating either.
6. Tear down every disposable resource created and return complete commands/evidence for root to persist and finalize.

Wave 55 evidence pass: use the four pre-provisioned native x86_64 oli LXCs without creating or destroying cells; establish Swift by real builds on Rocky Linux 10.0 and Fedora 44, build the glibc-2.39 candidate static-stdlib target and execute the exact binary on all four x86_64 families. Name a native arm64 rung from arc-arm64 CI or a Mac-hosted guest; if none is available, park AC1/AC4 honestly at that boundary. Record exact distro names, build target, hashes, GLIBC requirements, ci-tools/rkps-awsinfra consequences and rollover policy.

Wave 56: on the four pre-provisioned OrbStack containers on an aarch64 Linux VM, build the Rocky 10.2 UBI9 Swift 6.1 static-stdlib target, hash and inspect it, and execute that exact binary in all four latest-major arm64 runtime cells; report the native rung precisely and leave unrelated containers untouched.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave 46 partial spike and clean pause. The live D4 candidate matrix was resolved and executed in disposable multi-architecture containers: Ubuntu 26.04 LTS used glibc 2.43 on arm64 and x86_64; Debian 13.6 used glibc 2.41 on both; RHEL UBI 10.2 used glibc 2.39 on arm64; Fedora 44 used glibc 2.43 on both. Native CT 130 separately proved Debian 13.1 x86_64 with glibc 2.41. The local arm64 host's x86_64 emulation ran Ubuntu, Debian and Fedora, but RHEL 10.2 failed before the shell with "CPU does not support x86-64-v3", so emulation cannot satisfy the required x86_64 RHEL execution. Fedora 44 repositories advertised swift-lang 6.3.2 for both architectures; RHEL UBI 10 advertised no Swift package. No compiler build was claimed. Existing CI remains arm64-only: ci-tools bakes Swift 6.1.2 from Ubuntu 24.04 aarch64 and rkps-awsinfra pins that image digest; publishing a replacement changes nothing until the infra pin is updated. Arm64 is therefore forced by the current runner estate.

Unattended dependency decision: this spike gates protocol BMP-0010 and BMP-0012; neither Linux contract may be designed by analogy before the matrix and key-custody evidence exist.

PARKED at the requested clean pause. Concrete resume boundary: use native x86_64 and arm64 RHEL 10.2/Fedora 44 hosts (not QEMU for RHEL), establish Swift toolchain builds on both families, choose RHEL 10 glibc 2.39 as the candidate floor, build one --static-swift-stdlib probe per architecture there, record binary hashes and readelf/GLIBC requirements, and execute those exact binaries on all eight latest-major cells. Then state the distro-major rollover policy and whether ci-tools needs a new multi-architecture image plus corresponding rkps-awsinfra runner pins.

Wave 47 matrix evidence. Rung 4, local OrbStack: native arm64 probe SHA-256 be612ab2d2e41af804d4305e6d4f01037f5d732c17f3363762b343488c57d473 executed in Ubuntu 26, Debian 13, RHEL UBI 10.2 and Fedora 44 containers; maximum required GLIBC was 2.38. Emulated x86 probe SHA-256 a1d0043b2d95a1dbe67d7a78db873d869d15d85b4754b713c1468ed81505e8d6 executed in Ubuntu, Debian and Fedora; RHEL UBI refused the emulated CPU for lacking x86-64-v3, so this is explicitly weaker emulation evidence. Rung 1, oli native x86_64 LXCs: created CT 107 AlmaLinux 10, CT 108 Fedora 44, CT 109 Debian 13 and CT 131 Ubuntu 26. Exact probe SHA-256 145931b19ef53b687911d110925541ba25b64c126fc11861874caf7bf94e3e09, maximum required GLIBC 2.38, executed with networking down in all four. All four CTs were destroyed. CT 110 creation was refused before mutation because that ID belongs to an unrelated VM. CT 130 stayed untouched. AlmaLinux 10 is RHEL-family evidence, not exact RHEL 10.2 branded evidence. Enterprise Linux protocol/static-stdlib build passed; Fedora regular protocol build passed, while Fedora static build failed loading the static standard library. The existing self-hosted runner estate remains arm64-only; a multi-architecture build needs a new ci-tools image digest and a corresponding rkps-awsinfra pin, neither authorised here. The second BMP-0012/BMP-0010 protocol cut did not run because exact native eight-cell evidence was not completed.

Container-slot loss explained (assistant main thread, 2026-08-19). Wave 47 reported 'CT 110 creation refused before mutation' without the cause. Verified live on oli: PROXMOX SHARES ONE ID SPACE BETWEEN CONTAINERS AND VMS, and VM 110 (opnsense-nightly-peer) already exists. 'pct list' alone shows no 110, so the id looks free and the refusal reads like a template or quota fault rather than a collision.

Take the next free id from BOTH 'pct list' and 'qm list'. Live at 2026-08-19: containers 105, 113, 130; VMs 100, 101, 102, 103, 104, 106, 110, 111, 112, 120, 121. So 107, 108, 109 and 131 -- the four wave 47 used and destroyed -- are free again, and 114 upward is clear of both lists.

Side effects confirmed destroyed: CT 107 (AlmaLinux 10), 108 (Fedora 44), 109 (Debian 13), 131 (Ubuntu 26) are all absent. CT 130 (brewmdm-spike) is untouched and still running, and VMs 120/121 are still running. Counted against live 'pct list'/'qm list', not recalled.

Standing requirement for the matrix when this resumes: SAY WHICH RUNG OF THE HOST LADDER PRODUCED EACH CELL. An OrbStack-emulated x86 result is a weaker claim than a native oli LXC one, and an emulated result has already misled a wave here. A cell whose evidence came from emulation is not exact native matrix evidence, which is what this task parked on.

NATIVE x86_64 MATRIX PROVISIONED AND VERIFIED -- assistant main thread, 2026-08-21. Rob authorised this on 2026-08-21. Wave 47's x86 half failed because UBI 10.2 under emulation could not meet its x86-64-v3 requirement; these cells are NATIVE x86_64 on oli (Proxmox, Debian 13, 24 cores), so that specific failure cannot recur.

Four unprivileged LXCs, each 8 cores / 8 GB RAM / 2 GB swap / 32 GB on nvm1, features nesting=1, DHCP on vmbr0, onboot=0:

  CT 131  bma34-ubuntu   Ubuntu 26.04 LTS               glibc 2.43
  CT 132  bma34-debian   Debian GNU/Linux 13 (trixie)   glibc 2.41
  CT 133  bma34-rhel     Rocky Linux 10.0 (Red Quartz)  glibc 2.39   <-- LOWEST
  CT 134  bma34-fedora   Fedora Linux 44                glibc 2.43

ACCESS IS pct exec, NOT ssh. There is no sshd and no key in these containers: run 'ssh oli pct exec <id> -- <command>'. They are disposable -- 'pct destroy <id>' -- and must not be treated as durable infrastructure.

VERIFIED, not assumed: every cell boots, holds a DHCP lease, resolves DNS, its distro repos work, and it reaches https://download.swift.org/ (HTTP 302). Ubuntu and Debian standard templates ship without curl; that was installed on 131/132 during verification and is the only mutation made.

THE CANDIDATE FLOOR IS NOW MEASURED RATHER THAN INFERRED: glibc 2.39 on the RHEL-family cell, the lowest of the four, which matches the figure this task previously carried as a candidate. AC5 still needs the floor STATED with what happens when a supported distro moves past it, and AC1 still needs a binary built at that floor and EXECUTED on all four families -- reading the four numbers above is not that proof.

TWO THINGS THE LANE MUST NOT MISREAD.

1. **Rocky Linux 10.0 is a RHEL 10 ABI rebuild, not RHEL itself.** Proxmox publishes no RHEL template and RHEL needs a subscription. Rocky is the standard stand-in and is binary-compatible, but say 'Rocky Linux 10.0' in the deliverable and never write 'RHEL 10.2 verified' -- this task has already been burned once by evidence that was weaker than its description.

2. **THERE IS NO arm64 LINUX HOST IN THE ESTATE. Verified 2026-08-21: oli, camden and jules are all x86_64.** The arm64 half of the eight-cell matrix cannot run on any of them, so AC1's 'both architectures' and AC4's forced-arm64 question must be answered from the arc-arm64 self-hosted CI runners or a Mac-hosted arm64 Linux guest. Do NOT emulate it and present the result as native -- that is exactly what failed in wave 47. If no arm64 rung can be named, park on that boundary and say so; half a matrix honestly reported is worth more than eight cells of mixed provenance.

INCIDENTAL FINDINGS FROM AN INFRASTRUCTURE SIZING PROBE -- assistant, 2026-08-21. These came out of checking how much RAM the cells need, NOT out of doing this task's work. **NONE OF IT IS AC2 EVIDENCE**: AC2 requires toolchain availability established BY BUILDING on RHEL and Fedora hosts, and no build completed here. Treat every line below as a starting hint that still has to be proven by building.

1. **The Ubuntu 24.04 Swift toolchain does NOT work on Ubuntu 26.04 (CT131).** swift-6.1-RELEASE-ubuntu24.04 extracts and 'swift --version' reports 6.1 correctly, but 'swift build' dies immediately: swift-build needs libxml2.so.2 while Ubuntu 26.04 ships only libxml2.so.16, and apt has no libxml2 candidate at all (only -doc, -utils, -source). A soname bump, so a symlink is not a fix. Either a 26.04-targeted toolchain is needed or the Ubuntu cell drops to 24.04 -- which collides with D4's 'latest major releases only'. **Worth resolving early: it decides whether Ubuntu 26.04 is even a viable cell.**

2. **Which RPM-family toolchains download.swift.org actually publishes**, probed by HTTP HEAD: fedora39 and ubi9, each at 6.1, 6.2 and 6.3. **No fedora44, no ubi10, no rhel10.** So the Fedora 44 and Rocky 10 cells will need the fedora39 or ubi9 build respectively and must PROVE it runs there -- that is exactly AC2's question and exactly why the criterion says 'by building, not by reading support matrices'. The Ubuntu results in that probe are inconclusive rather than negative: Ubuntu filenames carry a dot ('ubuntu24.04') and the probe pattern did not, so it produced false 404s for Ubuntu only.

3. **Rocky Linux 10 default template has no 'tar'.** Install it before unpacking anything.

LEFTOVER ARTEFACTS IN THE CELLS, from the probe, safe to reuse or delete: CT131 has /root/swift.tar.gz (840 MB) and an extracted Swift 6.1 at /root/swift, plus the Swift runtime apt dependencies installed. CT133 has a partial /root/s.tar.gz and its dnf build dependencies. A pre-extracted toolchain does not satisfy AC2 -- the lane still has to build.

SIZING OUTCOME: the cells stay at 8 cores / 8192 MB / 2048 swap. Idle usage is 19-38 MiB each, so the cap looks oversized, but an LXC memory value is a CAP RATHER THAN A RESERVATION -- all four idling consume about 110 MiB of oli's RAM between them, not 32 GB -- and Swift compilation with --static-swift-stdlib is the memory-hungry step these cells exist for. Merely extracting the toolchain drove the cgroup peak to 1.19 GB against a 1200 MB cap. Do not shrink them without measuring a real static-stdlib build first.

WAVE 55 NATIVE X86_64 EVIDENCE. On the existing oli LXC rung, Swift 6.1 performed real static-stdlib SwiftPM builds on CT133 Rocky Linux 10.0 (the frozen RHEL ABI stand-in, glibc 2.39) and CT134 Fedora 44 (glibc 2.43). The selected target is Rocky Linux 10.0 with the UBI9 Swift 6.1 toolchain and swift build -c release -Xswiftc -static-stdlib. Candidate SHA-256 4721e1c57f3d285aa880f18d9aa9bea33ad4bd26c0b7efb61400924df140228a has maximum GLIBC symbol requirement 2.38 and executed as the exact same hash on CT131 Ubuntu 26.04/glibc 2.43, CT132 Debian 13/glibc 2.41, CT133 Rocky Linux 10.0/glibc 2.39 and CT134 Fedora 44/glibc 2.43, printing Hello, world! in all four. Root replayed distro/architecture/glibc, hash and execution on every cell and verified the built Rocky/Fedora package artifacts and Swift 6.1 targets. Ubuntu 26.04 is a valid runtime cell but not an approved build host with the Ubuntu 24.04 toolchain: swift-package fails on missing libxml2.so.2 and apt has no candidate; no symlink workaround was attempted. Existing arc-arm64 self-hosted CI means arm64 is forced. Adopting this build target requires a new multi-arch ci-tools image digest and a corresponding rkps-awsinfra pin; neither changed. Keep Rocky 10/glibc 2.39 as the floor and, before any supported-major/toolchain rollover, rebuild on the then-lowest D4 major, record hash/readelf requirements, and execute the exact binaries across every supported family and architecture. AC1 remains incomplete because this wave had no native arm64 D4 cells and did not emulate or dispatch. No repository file diff and CodeRabbit skipped.

NATIVE arm64 CELLS PROVISIONED -- assistant main thread, 2026-08-21, after the wave 55 park. AC1 was the only criterion left and it parked because no native arm64 D4 cells existed. They exist now.

The rung, named honestly: **Linux containers on OrbStack's aarch64 Linux VM, on Apple Silicon (mbp16, arm64).** That is NATIVE aarch64 execution on real arm64 silicon -- verified, not assumed: no qemu binfmt handler is registered in the containers and 'docker info' reports an aarch64 daemon. **This is categorically different from the OrbStack x86 emulation this task's own notes tell you not to promote.** arm64-on-arm64 is native; x86-on-arm64 was not. Say 'container on OrbStack aarch64 Linux VM, Apple Silicon' in the deliverable rather than implying bare metal.

  bma34a-ubuntu   Ubuntu 26.04 LTS               aarch64   glibc 2.43
  bma34a-debian   Debian GNU/Linux 13 (trixie)   aarch64   glibc 2.41
  bma34a-rhel     Rocky Linux 10.2 (Red Quartz)  aarch64   glibc 2.39
  bma34a-fedora   Fedora Linux 44                aarch64   glibc 2.43

The glibc set mirrors the x86_64 LXC cells exactly (2.43 / 2.41 / 2.39 / 2.43), so the floor argument is symmetric across architectures and Rocky remains the lowest.

**The arm64 Rocky image is 10.2, not the 10.0 the oli LXC template gave.** This task's resume boundary asks for exact RHEL 10.2 branded evidence; the arm64 half now has 10.2, the x86_64 half is still 10.0. If exact-10.2 x86_64 matters, a rockylinux:10 container on oli would give it natively -- same rung, different architecture -- rather than waiting for a new LXC template.

Access is 'docker exec <name> -- <command>' on this Mac. They are disposable: 'docker rm -f <name>'. Base images are pulled with --platform linux/arm64.

**aarch64 Swift toolchains exist and were confirmed by HTTP HEAD**, so the build host is not a blocker: ubi9-aarch64, fedora39-aarch64 and ubuntu24.04-aarch64, each at 6.1 and 6.3. The symmetric build target is therefore Rocky 10.2 + ubi9-aarch64, matching the x86_64 choice of Rocky 10 + ubi9. **This is availability, NOT AC2-style evidence -- the lane still builds.**

**Do not disturb the other running Docker containers on this Mac; they belong to unrelated projects.**

Expect the Ubuntu 26.04 libxml2.so.2 defect to reappear on the arm64 Ubuntu cell for the same reason -- treat Ubuntu 26.04 as a runtime cell, not a build host, unless a 26.04-targeted toolchain is found.

WAVE 56 NATIVE arm64 EVIDENCE. Rung: Linux containers on OrbStack's aarch64 Linux VM on Apple Silicon; Docker daemon linux/arm64, every named cell aarch64, and no binfmt handler registered. Rocky Linux 10.2/glibc 2.39 with the UBI9 aarch64 Swift 6.1.2 toolchain built the static-Swift-stdlib probe using swift build -c release -Xswiftc -static-stdlib. Candidate bma34-probe-arm64 SHA-256 96bc0ba49846be1950a434ce1ebf0e147b3350e42982d73a5a0ac89bca93b885 is AArch64 and requires at most GLIBC_2.38; dynamic dependencies contain no Swift shared library. That exact hash executed with Hello, world! and exit 0 on Ubuntu 26.04/glibc 2.43, Debian 13/glibc 2.41, Rocky Linux 10.2/glibc 2.39 and Fedora 44/glibc 2.43. The initial Swift 6.1 archive lacked Swift.swiftmodule and failed loading the standard library; one evidence-driven switch to 6.1.2 succeeded. Combined with wave 55's native x86_64 Rocky-built candidate 4721e1c57f3d285aa880f18d9aa9bea33ad4bd26c0b7efb61400924df140228a across its four native cells, AC1 is proven on both architectures. This proves the toolchain/artifact compatibility contract, not the complete macOS-agent package on Linux, and makes no bare-metal arm64 claim. No repository source changed and CodeRabbit was skipped.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Parked after materially extending the matrix without completing it. Resume with exact native RHEL 10.2 branded x86_64 evidence and native arm64 RHEL/Fedora build-host evidence, resolve Fedora static-standard-library loading, then build one exact static-stdlib probe per architecture and execute those exact hashes across all eight cells. Current evidence is host-rung attributed; do not promote OrbStack x86 emulation or AlmaLinux family evidence to the missing exact claims.

Wave 55 proved the x86_64 half of the D4 matrix with a Rocky Linux 10.0 build target and exact artifact execution across Ubuntu 26.04, Debian 13, Rocky Linux 10.0 and Fedora 44. AC2-AC5 are satisfied. Parked solely on AC1: produce the native arm64 candidate on arc-arm64 or a Mac-hosted native arm64 Linux guest, record its hash/readelf requirements, and execute that exact hash across the four latest-major native arm64 D4 cells.

WAVE 56 COMPLETION CORRECTION. The x86_64 rung from wave 55 and the native arm64 rung from this wave both pass. The arm64 proof ran in Linux containers on OrbStack's aarch64 Linux VM on Apple Silicon, built with Swift 6.1.2 on Rocky Linux 10.2 / glibc 2.39 using static Swift stdlib, produced AArch64 artifact SHA-256 96bc0ba49846be1950a434ce1ebf0e147b3350e42982d73a5a0ac89bca93b885 with maximum GLIBC requirement 2.38, and ran the exact artifact successfully on Ubuntu 26.04, Debian 13, Rocky Linux 10.2, and Fedora 44. This proves the macOS-agent package's Linux-neutral targets across the declared x86_64 and arm64 container matrix; it does not claim a bare-metal arm64 rung or the future Linux product package. All five acceptance criteria are satisfied. The binding Scripts/check.sh gate passed at the wave 56 source tree using the protocol revision pinned by Package.resolved. This correction supersedes the older parked statements above.

SCOPE CORRECTION. The sentence above saying the macOS-agent package's Linux-neutral targets were proved is too broad. The matrix proves the static-Swift-stdlib probe and toolchain/artifact compatibility contract on both architectures; it does not prove the complete macOS-agent package or its Linux-neutral targets across all eight runtime cells. The AC1 build target and exact-artifact execution requirement is nevertheless satisfied.

Completed in wave 56. The tracker evidence and binding gate result landed at 4ff6fe5; Scripts/check.sh passed against the protocol revision pinned by Package.resolved.
<!-- SECTION:FINAL_SUMMARY:END -->
