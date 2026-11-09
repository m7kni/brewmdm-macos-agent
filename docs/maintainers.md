# Maintainer notes: tracking

Work is tracked in this repository's GitHub issues and the m7kni organisation Project (number 2).
The board history before the move is frozen under `.github/tracker/history/`; `backlog/` is never
the queue.

- `just tracker --help` lists the tracker commands and `just issue BMA-0001` prints the issue a
  legacy board id became. Only the root, or the interactive main thread, writes issues and the
  Project, always through `just tracker`.
- `ci-success` is the one required check. It covers the seven Swift and policy jobs, `zizmor`,
  `ac-evidence` and `backlog-freeze`. Four of those jobs run on the `macos-pool` runners and one
  release job on `brewmdm-signing`, so nothing merges while the pool is offline.
- A pull request body edit re-runs the whole workflow, the macOS jobs included, because the
  evidence check reads the body live. Edit a body once it is final.
- Each dispatch of `release-package.yml` is appended by hand to the ledger in
  `docs/endpoint-update-release.md`; that append is now a pull request like any other change.
- The Renovate Dependency Dashboard (#70) stays open. Never queue, tick, close or edit it.
- Issues `#1` to `#68` are the earlier GitHub issues archived under `docs/history/issues/`, which
  holds tailnet host names and LAN addresses and stays out of the published docs.
