# Review the macOS endpoint

## What this is

This Swift agent handles enrollment, inventory reporting, policy enforcement and signed updates on Apple Silicon Macs. Its daemon, typed XPC services, root helper, mutation executor and companion have distinct authority.

## What must stay true

- Keep the daemon non-root and the companion read-only. Keep the root helper restricted to device identity custody and signing. Route read-only commands through the daemon, and keep authorized mutations in their dedicated executor. Preserve the typed XPC interfaces and their caller identity checks.
- Keep device keys in their established System Keychain custody and ephemeral credentials in memory. Review enrollment, diagnostics and transport changes for disclosure of credentials or customer data.
- Preserve pinned trust and signature verification on the endpoint. Admit updates only after checking the signed manifest, version floor and matching artifact. Keep rollback authorization explicit. Preserve atomic writes of policy trust and rejection of rollback or equivocation.

## Where to look hardest

- Read device identity, XPC, daemon and installer changes together when a service boundary or launchd identity moves. A new caller or helper method must preserve the authority of its process.
- In the policy, containment and update targets, trace verified inputs through mutation and reporting. Check the fixed install/uninstall command boundary, signed update manifests and behavior when a receipt or network request fails.
- When dependencies change, match the immutable core and protocol pins across `Package.swift`, `Package.resolved`, policy and CI. Check the compiled revision and the use of any changed protocol field in each affected path.

## What CI already reports

The gate checks SwiftLint, workflow syntax, policy mutations, package structure and native tests. Focus review on changes to custody, authority or input behavior those checks may miss.

## How changes are verified

`just check` is the native macOS gate. It includes policy and installer tests, Swift tests, a release build, build-variant verification and structural package checks. The `ci-success` aggregate reports the required CI result. Production signing and notarisation are part of the separate owner-run release workflow.
