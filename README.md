[![CI](https://github.com/ahmadassaf/project-shelf/actions/workflows/ci.yml/badge.svg)](https://github.com/ahmadassaf/project-shelf/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
![macOS 14+](https://img.shields.io/badge/macOS-14%2B-lightgrey.svg)

# Project Shelf

Project Shelf is a native macOS library for the repositories and archives in your Projects folder. Open the app to scan `~/Projects`, or use **Projects folder** in the sidebar to choose another directory.

It answers the questions a large Projects folder raises: where is that repository, which GitHub stars are not cloned yet, which checkouts are behind their remote, and what is each folder for. It is written in SwiftUI with no third-party dependencies and calls `git` and the GitHub CLI for everything that touches a repository.

## Using the library

- **All projects** includes Git checkouts, linked worktrees and ordinary project folders. Search names, paths, GitHub identities, tags and descriptions. Collections follow the folders on disk.
- **Sync stars** in Starred or Missing stars refreshes your GitHub catalog, scans the folder, and syncs each eligible existing checkout once. It fetches the remote even when the last scan showed the branch was current. A star counts as local when its GitHub identity matches an indexed checkout or its expected destination contains a Git checkout. This includes folders holding your own fork. The inspector identifies the local repository when its origin differs from the star.
- **Review & clone…** in Missing stars lets you select which absent repositories to download. Each successful clone leaves the list immediately. If a checkout appears between review and transfer, Project Shelf syncs it and lists it separately in **View results…**. A regular file, a symlink or a folder without a checkout still blocks cloning. **Stop** lets the current transfer finish.
- **Upstream updates** shows branches behind their cached references. The top of the list shows progress for an upstream check, a branch update or a star sync, even when you started it in another view. Up to four repository names appear at once. Each checkout updates in the list as it finishes. Open the results to see each outcome and the reason for any skip or failure. Failed updates are counted separately from ready branches. Use **Retry** after resolving an error, or select **Keep local only** in the inspector to exclude that checkout from syncs. **Enable sync** in All projects restores it. **Stop** finishes the active repositories and marks the remaining ones as skipped.
- **Finder details → Fill on clone and sync** starts enabled. It adds one colored category to untagged GitHub checkouts, using built-in rules (DevX, Command Line, Node.js Modules, Web Applications, LLM/RAG, AI/ML/DS, Browser Extensions, Semantic Web/Knowledge Management) and fills empty Finder comments from GitHub descriptions. It preserves existing fields and skips local-only projects, archives and linked checkouts. Scanning and checking upstreams only read Finder details.
- **Finder details → Fill missing details…** looks up the visible checkouts on GitHub and fills the same empty fields without syncing Git. Filter the list first to narrow the selection. macOS may ask for permission to control Finder.
- **Edit details** keeps your notes and tags in Project Shelf. Only **Apply details to Finder** replaces a folder’s tags and comment with the displayed values.
- **Show in Finder** reveals a local folder. **Open on GitHub** opens its repository page.

## Sync behavior

Project Shelf prefers `main` in every collection and uses `master` when the remote has no `main`. Clicking a sync button starts the fast-forward using the checkout’s configured remote. You can keep working on a feature branch while its primary branch updates. A checked-out primary branch can also advance when Git can preserve your staged and unstaged changes. Project Shelf reports the reason when an update would overwrite work, discard commits or move a branch checked out in another worktree. Beamery, Archive and Archives collections, and linked checkouts, are browse-only for Git actions.

GitHub catalogs use the GitHub CLI account signed in to `github.com`. Sync respects the catalog’s exclusions and archived stars. Personal and starred clones go directly under the selected Projects folder. Organization clones go under `Mav9` or `g-udi`.

The library is local. Annotations and the last successful GitHub catalogs live in `~/Library/Application Support/Project Shelf/Library.json`. The last inventory is cached for quick startup and refreshed when the app opens. A failed catalog request preserves the previous successful result and date.

## Folder conventions

Project Shelf was built around one Projects folder and keeps its conventions:

- Collections follow the top-level folders on disk.
- The **Personal** catalog is your GitHub account; **Starred** is your stars; **Mav9** and **Gaudi** are the `Mav9-Technologies` and `g-udi` organizations. Organization clones go into `Mav9/` and `g-udi/`.
- Beamery, Archive and Archives folders are treated as read-only archives.

To adapt it to other organizations, change the catalog sources in `Sources/ProjectShelf/GitHub.swift` and the archive folder names (`beamery`, `archive`, `archives`) in `Sources/ProjectShelf/LocalEngine.swift` and `Sources/ProjectShelf/GitHub.swift`.

## Install

Requires macOS 14 or newer and the Swift toolchain (Xcode or the Command Line Tools). Git is required for inventory and upstream actions. Install the [GitHub CLI](https://cli.github.com) and run `gh auth login` to use discovery and cloning.

```sh
git clone https://github.com/ahmadassaf/project-shelf.git
cd project-shelf
./build-app.sh
open "dist/Project Shelf.app"
```

`build-app.sh` builds a release binary for the current Mac, generates the icon, signs the bundle ad hoc and replaces `dist/Project Shelf.app` in one step, even while an older build is running. Copy the app to `~/Applications` to keep it.

## Privacy

Everything stays on your Mac. Project Shelf talks to GitHub only through the `gh` CLI you are signed in with, and masks tokens in any command output it shows. Your notes, tags and cached catalogs are stored in `~/Library/Application Support/Project Shelf/Library.json`.

## Development

```sh
swift test              # Git, discovery, clone-safety and Finder metadata tests
swift build -c release
```

Tests create temporary Git repositories and never touch your Projects folder or GitHub. CI runs the same commands on macOS. To check that no work blocks Swift's shared thread pool, run `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 swift test --filter UpstreamProgressTests` locally.

## License

[MIT](LICENSE)
