# Before accepting public pull requests

While this repository is private, each job runs on a private runner. Once it is public, the same
expression selects a GitHub-hosted image, as it also does when the value is missing:

`runs-on: ${{ github.event.repository.private && '<private label>' || '<hosted image>' }}`

The private half is removed in the first change after the switch. The release, publication and
service-account workflows start by hand only and keep runner rules of their own.

Workflow labels are not an access control. A pull request can change its own workflow before any
check runs. Keep public contributions closed until you verify these settings:

- Allow the standard GitHub-hosted images used by [CI](workflows/ci.yml), the pinned actions and the
  public shared workflows: Ubuntu x64 (`ubuntu-24.04`) and Apple silicon macOS 27 (`xcode-27`, with
  Xcode 27.3 selected). A waiting Mac job is not a pass.
- Keep private and signing runner access disabled, including repository runners. The private
  documentation hub pulls changes; this repository does not send rebuild requests.
- Require approval for all outside collaborators. Keep fork tokens read-only, with no secrets or
  write access. Check that no deployment identity trusts pull request refs.
- Keep `ci-success` and `pr-metadata-success` required. Require `Trusted workflow lint` from
  [Workflow policy](workflows/workflow-policy.yml) in an active ruleset for `main`, with GitHub
  Actions as the source. Keep actionlint and zizmor enforcing. A required status name alone can be
  copied, so check an outside contributor's workflow diff against the protected base before
  approving a run.
- Use [CODEOWNERS](CODEOWNERS) to request review for changes under `.github/`. Do not require
  code-owner approval while the sole maintainer is the only person with write access.

Verify on a workflow-changing pull request. Check the policy job, the Linux-neutral build, the
installer and packaging checks and both Swift test variants. Confirm the runner environments in the
job logs, and check metadata and the enforced workflow on the same head. Repeat with an approved fork
and confirm that a lint error blocks merging even if the proposed workflow omits the check. Do not
grant private runner access to clear a queue.
