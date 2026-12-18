# Changelog

## 1.5 (build 7)

First public release.

- Library of Git checkouts, linked worktrees and project folders under a chosen Projects folder, with search across names, paths, GitHub identities, tags and descriptions.
- GitHub catalogs for your repositories, stars and organizations; missing-star review and cloning with clone-safety checks.
- Upstream checks and fast-forward updates of primary branches that preserve local work, with per-repository results, retry and "Keep local only".
- Finder tags and comments filled from GitHub on clone and sync, or on demand, without overwriting existing details.
- Branch checks and updates run their Git work on a dedicated queue instead of Swift's shared thread pool, so slow fetches can no longer stall the app on Macs with few cores.
