# Maintainer notes: tracking

Work is tracked in this repository's GitHub issues and the m7kni organisation Project (number 2).
The board history before the move (the frozen board documents are in git history before the Phase 1 scrub commit)
is not kept here; `backlog/` is never the queue.

- `just tracker --help` lists the tracker commands and `just issue BMA-0001` prints the issue a
  legacy board id became. Only the root, or the interactive main thread, writes issues and the
  Project, always through `just tracker`.
- The ruleset requires two checks. `ci-success` covers the seven Swift and policy jobs of `ci.yml`
  (workflow lint, policy, Linux-neutral, installer, installer uninstall, packaging and Swift tests);
  three of those jobs run on the `macos-pool` runners while the repository is private, so nothing merges
  while the pool is offline. Once it is public they run on the hosted `xcode-27` image.
  The signing job lives only in `release-package.yml` and is not part of `ci-success`. `pr-metadata-success` covers `ac-evidence`,
  `backlog-freeze` and `pr-metadata` (the shared privacy sweep and zizmor; actionlint runs in `ci.yml`), which live in `.github/workflows/pr-metadata.yml`.
- Neither `pr-metadata.yml` nor `ci.yml` listens for `edited`: a changed pull request title or body
  is checked on the next push, or by re-running `pr-metadata.yml`, because the evidence check
  reads the body live.
- Each dispatch of `release-package.yml` is appended by hand to the ledger in
  `docs/endpoint-update-release.md`; that append is now a pull request like any other change.
- The documentation hub pulls `docs/` from `main` daily at 06:00 UTC. For an earlier refresh, start the
  hub's rebuild by hand. This repository sends no rebuild request.
- The Renovate Dependency Dashboard (#70) stays open. Never queue, tick, close or edit it.
- Issues `#1` to `#68` are the earlier GitHub issues archived (deleted from GitHub before the board move; their text is in git history before the Phase 1 scrub commit).
