# Signed XPC peer evidence

`run-signed-peer-evidence.sh` compiles the production XPC source with a narrow status-only
test service, signs isolated server/client copies, and registers disposable per-run user
Mach services. It proves the public Foundation contract used by the root helper:

- the listener's OS-enforced requirement rejects a same-team wrong identifier before its
  delegate runs;
- it rejects an ad-hoc wrong signer before delegate dispatch;
- its exact Team Identifier clause rejects an otherwise valid Apple-signed client before
  delegate dispatch;
- the accepted client's PID, EUID, EGID, and audit-session ID come from the kernel-populated
  `NSXPCConnection` properties and match the launched process;
- the accepted client receives only the typed status reply bound to its request identifier.

Run it on a Mac with an unlocked Apple code-signing identity:

```sh
Tests/XPCIntegration/run-signed-peer-evidence.sh SIGNING_IDENTITY
```

The identity may be a SHA-1 identity hash or another unambiguous value accepted by
`codesign --sign`. The script removes its LaunchAgents and temporary files on exit.

The current development Mac has Apple Development and Developer ID Application identities
for the same Team Identifier. The wrong-team case therefore inverts the exact predicate:
the listener requires a deliberately different team and rejects the valid signed client,
which isolates the team clause. Testing a real caller signed by another Apple team requires
an additional Apple-issued team credential.
