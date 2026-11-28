# Linux device-security and identity-custody cell specification

## Status and boundary

**Historical.** This is the August 2026 host and full-VM evidence specification
for the paired BMP-0010 and BMP-0012 protocol cut. It is kept as a record. None
of it is a current gate: not the eight-cell matrix, the ban on
container-backed evidence cells, the per-cell evidence bundle, the separate
signer or the resume condition in section 6.

Current implementers start elsewhere:

- The protocol repository owns the Linux contract. Its Linux custody and
  security-facts batch document is
  [`docs/protocol-batch-2026-11-26-linux-custody-and-security-facts.md`](https://github.com/m7kni/brewmdm-protocol/blob/main/docs/protocol-batch-2026-11-26-linux-custody-and-security-facts.md).
  [Protocol #61](https://github.com/m7kni/brewmdm-protocol/issues/61) (custody)
  and [protocol #60](https://github.com/m7kni/brewmdm-protocol/issues/60)
  (security facts) hold the current acceptance criteria.
- The Linux agent owns the proof:
  [Linux #5](https://github.com/m7kni/brewmdm-linux-agent/issues/5) (observe),
  [Linux #59](https://github.com/m7kni/brewmdm-linux-agent/issues/59)
  (packages and service unit) and
  [Linux #61](https://github.com/m7kni/brewmdm-linux-agent/issues/61)
  (enrol and report inventory).

The rest of this document is the original text.

It does not define a Linux
wire-security vocabulary, a Linux `deviceIdentityCustody` literal, a protocol
revision, a Linux agent implementation, or a provisioning mechanism.

The BMA-0034 container matrix is valid Swift/glibc artifact-compatibility
evidence.  It is not host-security or key-custody evidence.  A container
shares or abstracts the kernel, boot chain, firmware interface, root block
device, LSM state, network-filter state, and service lifecycle that these
assessments need to observe.  No BMA-0034 result may be reused as acceptance
evidence here.

Every cell below MUST be a dedicated host or a full hardware-virtualized VM.
For reproducibility and isolation, provision all eight as full VMs unless a
dedicated host is explicitly recorded instead.  A container, a Kubernetes pod,
an LXC, Docker/OrbStack container, chroot, or an emulated architecture is a
hard reject.  A full VM is acceptable only when the guest owns its own PID 1,
kernel, root filesystem, boot configuration, virtual block devices and
firmware/UEFI presentation.  It may report virtual hardware: the fact being
assessed is the managed Linux endpoint, not its hypervisor host.

This document is an implementation prerequisite, not an authorization to
provision a host, invoke SSH, change an endpoint, create keys, or enrol a
device.

## 1. The fixed eight-cell matrix

The D4/BMA-0034 evidence fixes the following supported runtime cells.  The
RHEL-family rows are intentionally Rocky Linux rows: BMA-0034 established
Rocky as the available ABI-compatible RHEL-family stand-in; it did not prove a
branded RHEL subscription image.  Do not relabel either row as RHEL.

| Cell | Kind required | Distribution and release | Architecture | Measured glibc |
|---|---|---|---|---|
| L1 | host or full VM | Ubuntu 26.04 LTS | x86_64 | 2.43 |
| L2 | host or full VM | Debian GNU/Linux 13 (trixie) | x86_64 | 2.41 |
| L3 | host or full VM | Rocky Linux 10.0 (Red Quartz) | x86_64 | 2.39 |
| L4 | host or full VM | Fedora Linux 44 | x86_64 | 2.43 |
| L5 | host or full VM | Ubuntu 26.04 LTS | aarch64 | 2.43 |
| L6 | host or full VM | Debian GNU/Linux 13 (trixie) | aarch64 | 2.41 |
| L7 | host or full VM | Rocky Linux 10.2 (Red Quartz) | aarch64 | 2.39 |
| L8 | host or full VM | Fedora Linux 44 | aarch64 | 2.43 |

`aarch64` is native ARM execution and `x86_64` is native x86 execution.  A
translation layer, QEMU user-mode, registered binfmt handler, or a claimed
architecture that differs from `uname -m` rejects the cell.  The current
version asymmetry between L3 and L7 is frozen evidence, not permission to
silently substitute either release.  A later D4 rollover must create and
approve a successor matrix; it must not amend a result in place.

Each provisioned cell needs a durable cell manifest with these exact fields:

```text
cell: L1..L8
kind: dedicated-host | full-vm
provider-and-host-rung: <actual machine or hypervisor, not a container runtime>
guest-image: <vendor image name and immutable image/disk digest>
os-release: <verbatim /etc/os-release>
kernel: <verbatim uname -r>
architecture: <verbatim uname -m>
glibc: <verbatim getconf GNU_LIBC_VERSION>
firmware-mode: uefi | non-uefi
provisioned-at: <UTC RFC3339 timestamp>
```

The `provider-and-host-rung` is provenance, not a claim that the hypervisor
host's security state was inspected.  A full-VM manifest must state the
virtualization product and guest firmware mode.  A dedicated-host manifest
must state how the image was installed.  Both forms must state why the cell is
not a container.

## 2. Mechanical cell admission

Capture the following read-only commands and their stdout, stderr and exit
status in `admission/` for every cell before installing an assessment build.
The command paths may differ where distributions place a binary differently;
the captured resolved path is part of the evidence.  Do not use `sudo` to make
a failing agent read look successful.

| Check | Required command/evidence | Accept condition |
|---|---|---|
| OS and architecture | `cat /etc/os-release`; `uname -m`; `uname -r`; `getconf GNU_LIBC_VERSION` | Exact row values and native architecture. |
| Container rejection | `systemd-detect-virt --container`; `cat /proc/1/cgroup`; `cat /proc/1/mountinfo` | `systemd-detect-virt --container` exits non-zero, and the two proc records contain no container runtime evidence. A positive container result rejects the cell even if the other checks look normal. |
| Host/VM provenance | `systemd-detect-virt --vm`; `systemd-detect-virt`; manifest above | A VM records its detected virtualization and guest firmware. A dedicated host records `none` or the host-specific result plus installation provenance. An unexplained result is a reject. |
| Boot and root ownership | `test -d /sys/firmware/efi`; `cat /proc/cmdline`; `findmnt -no SOURCE,FSTYPE,OPTIONS /`; `lsblk --json --output NAME,KNAME,TYPE,PKNAME,FSTYPE,MOUNTPOINTS` | Records a guest-owned root and whether UEFI is available. A container-style root/mount projection rejects the cell. Non-UEFI is evidence of firmware absence, never evidence that Secure Boot is disabled. |
| Service identity | `id brewmdm`; `systemctl show <linux-agent-unit> --property=User,Group,ExecStart,Restart` after the implementation exists | The service principal is named and non-root. Missing service or a root service is not a valid substitute for the production path. |

The provisioning evidence may be collected by its administrator.  Security
collector evidence, however, must be obtained by the shipping `brewmdm`
service principal without an interactive login or `sudo`.  A privileged
administrator comparison can diagnose a permission gap but cannot convert an
`unavailable-to-service-principal` outcome into an enabled, disabled or
compliant result.

## 3. Security-collector assessment contract

No Linux fact is frozen by this document.  The assessment must first establish
which candidates are uniformly truthful and therefore eligible for a future
closed Linux branch.  It must not make a nullable macOS-shaped superset or use
the absence of a Linux source as `false`.

For each candidate surface in every cell, the collector records a JSON
evidence item containing: `cell`, `collector-build-digest`, `service-uid`,
`surface`, `source-paths-or-fixed-command`, `source-bytes-digest`,
`exit-status`, `read-authority`, `observation`, and one of these exact
collection outcomes:

```text
observed-enabled | observed-disabled | unavailable-to-service-principal |
unsupported-on-cell | not-collected-because-source-failed
```

Those are evidence outcomes, not the future protocol vocabulary.  The final
branch may use a smaller vocabulary only after the same semantics are proven
in all eight cells.  `unsupported-on-cell`, an absent package, a missing mount,
a permission denial, or an unrecognised output cannot be rewritten as
`observed-disabled`.

| Candidate surface to assess | Source boundary to capture | Read authority that must be proven | Disqualifying shortcut |
|---|---|---|---|
| UEFI Secure Boot state | The exact `SecureBoot-*` variable read from `/sys/firmware/efi/efivars/`, its variable attributes and raw value; record EFI-directory absence separately. | The non-root shipping service reads it, or reports `unavailable-to-service-principal`. | `mokutil` output alone, a hypervisor setting, or non-UEFI absence reported as disabled. |
| Kernel lockdown / boot-policy state | `/sys/kernel/security/lockdown`, `/proc/cmdline`, and their availability/bytes. | The service reads the files directly; no administrator-only conclusion. | Treating a missing securityfs mount as an unlocked kernel. |
| Mandatory-access-control composition and enforcement | `/sys/kernel/security/lsm`; SELinux `/sys/fs/selinux/enforce` when mounted; AppArmor `/sys/module/apparmor/parameters/enabled` when exposed; record the exact loaded LSM order. | The service reads the exact kernel interfaces. Distribution helper command output may be supplemental only. | Calling a package installed, service started, or configuration file present equivalent to enforcement. |
| Root-filesystem encryption mapping | `findmnt -no SOURCE /`, the complete `lsblk --json` topology, and the relevant `/sys/class/block/<device>/slaves` chain; any fixed `cryptsetup` query must have its binary, arguments, output and authority captured. | The service reads the topology and any selected fixed query. If the selected query is privileged, it is unavailable to the product until the design supplies a narrow, reviewed read boundary. | Seeing any LUKS/data volume and asserting that the root filesystem is protected, or treating a VM virtual disk as a host disk. |
| Effective host network-filter state | Every selected engine's exact fixed read (`nft`, legacy iptables, firewalld, ufw, or another demonstrated engine), its raw output, and the active kernel ruleset where readable. | The service proves the selected query's access. A root-only netlink/ruleset read is unavailable, not a pass. | A running firewall unit, an installed package, or a default configuration file standing in for effective policy. |

The future implementation must use fixed executable paths and fixed arguments
for any command it adopts; it may not take a command, path, interface name or
policy selector from an endpoint response.  It must cap output, redact nothing
into a success, and classify a non-zero exit or malformed bytes as the stated
failure outcome.  The collector must run once immediately after boot and once
after the relevant security service has been restarted, recording both
results.  Cached output from a different boot is invalid evidence.

## 4. Reboot-persistent Linux custody: property before identifier

There is no assigned Linux custody identifier.  The literal must be derived
only after a reviewed implementation proves the following property on all
eight cells.  It is not acceptable to borrow the macOS custody wording,
declare a file/keyring/TPM mechanism from a container experiment, or infer
custody from the D4 toolchain probe.

The candidate implementation must prove that one named non-root service
principal, through its precisely bounded local signer if one is required:

1. owns one P-256 device identity whose private material is never returned to
   the daemon, transport, command line, environment, logs, evidence artefacts
   or control plane;
2. exposes only the X9.63 public point and exact P1363 ECDSA signatures for
   the already closed signing-purpose set; every signature verifies against
   that public point;
3. returns the same public-key digest after a daemon restart and a full guest
   reboot, without an interactive login;
4. uses a durable store with specified owner, group, modes, parent ownership,
   creation semantics, no-follow behaviour, atomic replacement and crash
   recovery; and
5. fails closed on absent, corrupt, substituted or inaccessible custody.  Once
   an endpoint is enrolled, it must never silently generate a replacement key
   or alter the persisted public identity.

The implementation review must name the real mechanism, the signing boundary,
the service peer authentication, and the literal identifier whose semantics
are thereby proven.  Until that review, write the custody result as
`unassigned`; no schema, receipt, claim, database value or endpoint binding
may carry a guessed Linux literal.

The signer is a narrow authority: it may expose public-key and closed-purpose
sign operations only.  It must not execute a caller-selected command, mutate
packages, choose a key path/algorithm/purpose supplied by a caller, or become
a general root helper.  A root-owned setup step is not itself custody evidence;
the final service-to-signer request boundary must authenticate the service and
reject an untrusted local peer.

### Required custody adversarial cases

Run each case on a disposable, not-yet-enrolled instance of every cell.  Keep
the public-key digest, fixed test-message digest, signature verification
result, exit code and fixed public error code; do not retain private-key bytes
or secrets in an artefact.

| Case | Required result |
|---|---|
| Restart service, then reboot guest | Same public-key digest; valid P1363 signature; no interactive login or recovery secret. |
| Replace private-key path with symlink, hard link, FIFO, directory, renamed inode or wrong owner/mode parent | Refuse before key use or replacement. No blocking FIFO read and no key creation. |
| Interrupt initial creation and atomic replacement at each documented crash point | A later start sees either a complete verified original/store state or a fixed fail-closed error; it never accepts partial bytes. |
| Corrupt durable bytes, delete one required component, or deny the service access | Fixed custody-unavailable failure; no new identity on an enrolled-instance fixture. |
| Connect as an unauthorised local peer; ask for arbitrary bytes, a non-enumerated purpose, a path, a command or a package operation | Authentication/validation failure; no signature and no side effect. |
| Inspect service argv/environment, unit definition, journal excerpt and evidence directory | No private-key material, passphrase, recovery data or raw secret is present. |
| Change state after an enrolment fixture has persisted the public-key digest | Enrollment/claim continuation is refused before mutation; a different public key never acquires the old device identity. |

These cases establish only the custody property.  They do not authorize TPM,
remote KMS, escrow, recovery, rotation, a compatibility fallback, or a
macOS-style privilege service.  Secure Enclave is not part of Linux custody.

## 5. Per-cell evidence bundle and acceptance

For each L1-L8 cell, produce a directory named
`linux-security-custody-assessment/<cell>/` with immutable capture files:

```text
manifest.json                    # matrix/provenance fields in section 1
admission/                       # command, stdout, stderr, exit status for section 2
collector-before-restart.json    # service-principal security observations
collector-after-restart.json
collector-after-reboot.json
custody-before-restart.json      # public-key digest, signature verdict, fixed errors only
custody-after-restart.json
custody-after-reboot.json
adversarial/                     # one result per required case
artifact-digests.sha256          # every captured non-secret file
```

The artifact manifest must include the assessor version/build digest and the
UTC collection time.  It must be possible to mechanically reject a bundle if
any command result, service UID, collector build digest, cell metadata,
post-reboot run, custody case, or file digest is missing.  Provisioning is
accepted only if all of these are true:

1. admission proves the exact matrix row and rules out a container/emulated
   cell;
2. every collector surface records source, authority and an allowed evidence
   outcome from the closed list above;
3. a root-only comparison is never substituted for a service-principal read;
4. the custody evidence proves identical public identity across restart/reboot
   and every adversarial case produces its required refusal; and
5. the security reviewer can reproduce the conclusions from this bundle
   without access to a provisioner shell or secret material.

## 6. Weakest-cell rule and resume condition

The supported Linux security vocabulary is the intersection of truthful,
service-readable semantics across L1-L8.  A candidate has a future field only
if all eight cells provide the same defined meaning with the same
enabled/disabled/failure distinction.  A single cell that is container-backed,
emulated, lacks a trustworthy source, returns a differently scoped state,
requires unavailable privilege, or has an unhandled failure removes that
candidate from the union; seven successes do not create a nullable eighth
value or a platform-wide compliance pass.

Linux custody is stricter: every cell must prove the same reviewed custody
property, signing boundary and identifier semantics.  One failing or
unproven cell blocks assigning the Linux custody identifier altogether.  It
cannot be solved by defaulting the macOS value, picking a representative cell,
or generating a fallback identity.

This document originally made the paired protocol cut wait for all eight
accepted bundles and a fresh security review. That condition no longer applies.
The protocol issues named under "Status and boundary" now set when the cut
happens.
