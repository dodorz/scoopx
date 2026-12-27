# scoopx

**`npx` for [Scoop](https://scoop.sh)** — run any Scoop package without permanently installing it.

`scoopx` installs a package into a throwaway, isolated Scoop root, runs the binary you asked for, and cleans up afterwards. Your real Scoop installation is never touched. Installs are cached, so the second run starts instantly.

```
scoopx jq --help
scoopx --from 7zip 7zfm
scoopx mdcat@2.7.0 README.md
```

## Features

- **Run anything on demand** — package name, explicit version, manifest URL, or a local `app.json`.
- **Nothing pollutes your system** — each run gets its own Scoop root under `%LOCALAPPDATA%\scoopx`, and Start Menu shortcuts / environment variables from the throwaway install never reach your real system.
- **Fast repeat runs** — installs are cached by `package/version/arch` hash and reused.
- **Reuses what you already have** — manifests come from your existing buckets, and packages already installed in your real Scoop are copied instead of re-downloaded.
- **Single-bin packages just run** — `scoopx aria2` runs `aria2c` without asking; only ambiguous packages show a picker.
- **GUI programs don't hold the console** — the target's PE subsystem decides: a GUI program is started detached, so the console closes with `scoopx` instead of staying for its whole lifetime, while a console program is run and waited for. `--async` / `--wait` override that.
- **Inspection helpers** — `shortcut`, `binpath`, `listbin` and `hasbin` let you discover binaries and use them from scripts.
- **Cache maintenance** — `cache [list]`, `cache clean`, `cache purge`, `cache verify [--fix]`.
- **In-place upgrades** — `upgrade [pkg...]` moves cached packages to the version their bucket manifest now names, using Scoop's own `scoop update` inside the cache root. No package means every cached package. Upgrades run in parallel (`--jobs N`, default 4) and `--dry-run` shows the plan first; `--clean` also deletes the version it superseded.
- **Safe under failures and concurrency** — a failed install is rolled back (shortcuts, env vars, `PATH` and a cache root it created), and the writes that touch shared state serialise on one lock.
- **Single file** — one `.bat` with embedded PowerShell (plus an optional `scoopx.vbs` for launches without a console window), no dependencies, no install step.

## Requirements

| | |
|---|---|
| OS | Windows 10 / 11 |
| Scoop | installed and working (`scoop` on `PATH`) |
| Shell runtime | PowerShell 5.1 (built in) or PowerShell 7+ (`pwsh`, preferred) |

## Install

### Clone and put it on `PATH` (recommended)

```powershell
git clone https://github.com/dodorz/scoopx.git "$HOME\Tools\scoopx"
$dir = "$HOME\Tools\scoopx"
[Environment]::SetEnvironmentVariable('Path', [Environment]::GetEnvironmentVariable('Path','User') + ";$dir", 'User')
```

Open a new terminal and run `scoopx --help`.

### Single file

```powershell
New-Item -ItemType Directory -Force "$HOME\Tools\bin" | Out-Null
Invoke-WebRequest https://raw.githubusercontent.com/dodorz/scoopx/main/scoopx.bat -OutFile "$HOME\Tools\bin\scoopx.bat"
# optional: windowless entry point for Explorer, Win+R and shortcuts
Invoke-WebRequest https://raw.githubusercontent.com/dodorz/scoopx/main/scoopx.vbs -OutFile "$HOME\Tools\bin\scoopx.vbs"
```

Make sure `%USERPROFILE%\Tools\bin` is on your `PATH`.

> Note: the file must keep the name `scoopx.bat` (or be wrapped by a `.cmd` shim that forwards `%*`).
>
> Keep the file's **CRLF** line endings. `cmd.exe` needs CRLF for batch files, so don't convert it to LF or let an editor "normalize" it. `.gitattributes` disables EOL conversion for `*.bat` / `*.cmd` / `*.vbs` to keep the bytes intact.
>
> `scoopx.vbs` must sit next to `scoopx.bat` (it looks for it in its own folder). It is the
> entry point that avoids the console flash: use it from Explorer, `Win+R` or a shortcut,
> e.g. `wscript.exe "%USERPROFILE%\Tools\bin\scoopx.vbs" mpv`. It cannot show anything a
> program writes to the console, so `help`, `listbin`, `binpath` and `cache list` still
> belong to the `.bat`.

## Usage

```
scoopx <bin> [args...]
scoopx --from <package> <bin|shortcut>[.lnk] [args...]
scoopx shortcut <package> [shortcut[.lnk]] [args...]
scoopx binpath <package> [bin] [--json]
scoopx links [check|fix] [--dry-run] [--json] [--system]
scoopx repair [--json]
scoopx listbin <package> [--json]
scoopx hasbin [--from <package>] [binary]
scoopx cache [list|export|find|purge|verify] [package]
scoopx upgrade [package...] [--jobs N] [--dry-run]
scoopx --version

# windowless entry point (Explorer, Win+R, shortcuts)
wscript.exe scoopx.vbs <bin> [args...]
```

### Commands

| Command | Description |
|---|---|
| `<bin> [args...]` | Run a binary. Resolved from `PATH` first, otherwise from the cache. |
| `--from <pkg> <bin> [args...]` | Install `<pkg>` temporarily and run `<bin>` from it. |
| `--from <pkg> <shortcut>[.lnk]` | Run a manifest shortcut instead of a bin; the `.lnk` extension is optional. |
| `--shortcut <name>` | Force shortcut resolution for a `--from` name that could be either. |
| `shortcut <pkg> [sc[.lnk]] [args...]` | List the shortcuts a package would install, and choose one to run — or run the named one directly. Everything after the shortcut name reaches the program, so `scoopx shortcut mpv mpv movie.mkv` opens the file in the GUI entry point. |
| `binpath <pkg> [bin] [--json]` | Print the absolute path of a bin inside the package (installs into the cache, runs nothing). |
| `links [check\|fix] [--dry-run] [--json] [--system]` | Audit the shortcuts scoopx owns: dead targets, targets pointing into another package's cache root, and links left in the real Start Menu/Desktop. `fix` rewrites/relocates them. |
| `repair [--json]` | Put back the real `Start Menu\Programs\Scoop Apps` folder after a run was killed while it was redirected. Every install repairs this before it starts; the command is for when the Start Menu lost its Scoop entries and no install has run since. |
| `listbin <pkg> [--json]` | List `bin` entries from the package manifest (no install performed). The cached manifest is preferred over the buckets. |
| `hasbin [--from <pkg>] [bin]` | Check whether a binary exists. Prints a result and sets the exit code. |
| `cache [list] [pkg] [--json] [--no-size]` | List cached applications and disk usage (the default view); `--json` for scripts. |
| `cache export [pkg] [--size] [--compress]` | JSON inventory of everything the cache can run: every bin, shortcut and shim with its absolute path, args, and the `env_add_path` / `env_set` the package expects. Read-only, offline, no lock. |
| `cache find <name> [--json]` | Reverse lookup: which cached package provides this bin/shim/shortcut. |
| `cache clean [pkg] [--dry-run]` | Remove the versions `upgrade` superseded inside a root (the `scoop cleanup` of the cache). The root stays; only non-current version directories go. |
| `cache purge` | Remove the whole cache. |
| `cache purge <pkg>` | Remove one package from the cache (matched in the index or on disk). |
| `cache verify [--fix]` | Check cache integrity; `--fix` removes broken roots and re-indexes usable ones. |
| `upgrade [pkg...] [--jobs N] [--dry-run] [--clean]` | Move cached packages to the latest manifest version with Scoop's own `scoop update`, inside the cache root. Without a package every cached package is checked; pinned roots (`pkg@1.2`) are left alone. Up to `--jobs` runs at once (default 4, `0` = one per CPU, `1` = one at a time). `--clean` deletes the version each successful upgrade replaced. |
| `help [command] [action]` | Help for one command, or for one cache action (`help cache verify`). `scoopx <command> --help` does the same. |

The split is by **what a command acts on**: package/run commands (`install`,
`upgrade`, `shortcut`, `binpath`, `listbin`, `hasbin`) are top-level, `cache`
actions maintain the store itself (a package name there is only a filter), and
`links` / `repair` maintain the real menus. That is why `upgrade` is top-level
while `purge` is a `cache` action — see
[docs/scoopx.md](docs/scoopx.md#command-taxonomy).

### Options

| Option | Description |
|---|---|
| `--deps <mode>` | How dependencies are handled: `real` (default), `none`, `scoopx`. See below. |
| `-i`, `--independent` | Tell Scoop not to install dependencies at all (its own `--independent`); `--deps` is ignored. |
| `-k`, `--no-cache` | Do not use the download cache. |
| `-s`, `--skip-hash-check` | Skip hash validation. |
| `-u`, `--no-update-scoop` | Do not update Scoop before installing. |
| `-a`, `--arch <arch>` | Force an architecture (`64bit`, `32bit`, `arm64`). |
| `--isolated` | Do not reuse the system Scoop `apps` / `persist` / download cache. Implies `--deps none` unless `--deps` is given. |
| `--cached-only` | Use the cache or fail: never install, never download, never take the install lock. A bin name is also resolved inside the cache, so `scoopx --cached-only aria2c` works without `--from`. |
| `--version`, `-V` | Print the scoopx version and exit. |
| `--data-dir <path>` | Use another data root instead of `%LOCALAPPDATA%\scoopx` (also settable with `$env:SCOOPX_DATA`). |
| `--silent`, `-q` | Suppress progress output. |
| `--keep` | Keep the cache directory after the run. |
| `--verbose` | Verbose diagnostics. |
| `--async`, `--gui` | Do not wait: `scoopx` exits at once and the console closes with it. Not needed for a GUI program, which is detached by default; forcing it on a console program loses its output. `--gui` is an alias of `--async`. |
| `--wait` | Wait for the program whatever it is, and forward its exit code. |
| `--json` | With `cache` / `binpath` / `links check` / `listbin` / `cache find`: machine-readable output. |
| `--no-size` | With `cache list`: skip the recursive size walk. |
| `--size` | With `cache export`: add a per-root `size` (off by default). |
| `--compress` | With `cache export`: emit a single line. |
| `--fix` | With `cache verify`: delete broken entries; with `links`: rewrite broken links. |
| `--dry-run` | With `links fix` or `upgrade`: show what would change, modify nothing. |
| `--jobs N`, `-j N` | With `upgrade`: how many `scoop update` runs at once (default 4; `0` = one per CPU, capped; `1` = one at a time with per-package isolation). |
| `--system` | With `links`: also scan the real Start Menu and Desktop. |
| `--help`, `-h` | Show help. |

> By default the program's PE subsystem decides: a GUI program is started
> detached, so the console window closes with `scoopx` instead of staying open
> for its whole lifetime, while a console program is waited for as before.
>
> A console wrapper of a GUI program counts as GUI: `mpv`'s manifest exposes
> `mpv.com`, a console image that forwards to the GUI `mpv.exe` and waits
> for it, so `mpv.exe`'s sibling decides. Such a pair is detached when it is
> given a file to open (or nothing at all), which is why `scoopx mpv movie.mkv`
> no longer keeps its console until the film ends; with options only
> (`scoopx mpv --version`) or with stdout redirected into a pipe, the wrapper's
> text is the result, so it is still run and waited for. `--wait` and
> `--async` override either way.
>
> scoopx reads its own options only *before* the binary: `scoopx --wait mpv`,
> not `scoopx mpv --wait` (the latter is handed to mpv). This is the same rule
> that keeps `scoopx jq --help` reaching jq.

### Indexing the cache from another tool

A launcher (DoRun) or a script should not walk `%LOCALAPPDATA%\scoopx\cache`
itself: the layout needs scoopx's own heuristics (helper directories such as
`7zip`/`lessmsi` inside `apps\`, reused-dependency junctions, two shim styles),
and a plain directory scan loses the environment a package expects.

```powershell
# One read-only, offline call. No lock, no install, no index write.
$inventory = scoopx cache export --json | ConvertFrom-Json

foreach ($entry in $inventory.entries) {
    foreach ($point in $entry.entry_points) {
        # $point.label  $point.kind  $point.path  $point.args
        # $entry.package $entry.version $entry.description
        # $entry.env_add_path  $entry.env_set
    }
}
```

`entry_points` is the deduplicated union of `bins`, `shortcuts` and `shims`, so
one executable is not listed three times. `status` is `cached`, `unindexed`,
`incomplete` (failed-install residue) or `no-entry-point`. `env_set` and
`env_add_path` already have Scoop's `$dir` / `$version` / `$persist_dir` tokens
expanded, so they can be applied to a child process as they are.

To run something from the inventory without risking an install:

```powershell
scoopx --cached-only aria2c --version      # bin name, resolved inside the cache
scoopx --cached-only --from mpv mpv        # package + bin/shortcut
```

`--cached-only` never takes the install lock and never reaches `scoop install`,
so a launcher can press Enter without waiting on another run or on the network.

### Package specs (`--from`)

| Form | Meaning |
|---|---|
| `7zip` | Latest version; uses the cached version when one exists. |
| `gh@2.7.0` | Specific version. |
| `gh@latest` | Latest version (same as no version). |
| `https://.../app.json` | Manifest URL. |
| `C:\path\to\app.json` | Local manifest file. |

### Bin names

Every place that takes a bin name (`--from`, `binpath`, `hasbin`) accepts the
manifest form as written, with either separator:

```
scoopx --from gh 'bin\gh.exe'
scoopx --from gh bin/gh.exe
scoopx binpath 7zip 'bin\7zFM.exe'
```

or the flat shim name Scoop derives from it (`gh`, `7zFM`, `XXX.exe`), a
`current\` prefix, or an absolute path printed by `binpath`. Matching runs in
this order and stops at the first *unique* hit:

1. manifest path (`bin\XXX.exe`) / shim label / file name (`XXX.exe`)
2. suffix of the manifest path (`.\bin\XXX.exe`, `current\bin\XXX.exe`)
3. same file stem only — rejected when two bins share it, so `bin\a\XXX.exe`
   and `bin\b\XXX.exe` are never confused.

### Shortcut names

A name given to `shortcut` / `--from` is matched against the manifest `shortcuts`:
exact label (`7-Zip File Manager`), exact exe (`7zFM` / `7zFM.exe`), or a
case-insensitive substring of either. A trailing `.lnk` is ignored, so
`scoopx --from 7zip '7-Zip File Manager'` and
`scoopx --from 7zip '7-Zip File Manager.lnk'` run the same shortcut. Bins still
win when a name matches a bin exactly.

### Dependency reuse (`--deps`)

A temporary install normally brings its own copy of every dependency (and of
Scoop's install helpers: `7zip`, `lessmsi`, `innounp`). Those copies are small but
repeated in every cache root. `--deps` controls what happens instead:

| Mode | What is reused | Use when |
|---|---|---|
| `real` (default) | Dependencies already installed in **your Scoop** are put into the cache root as junctions; only missing ones are installed | almost always — Windows app dependencies are usually just DLLs and helpers |
| `none` | Nothing; a private copy is installed each time | the dependency's behaviour must not depend on your real Scoop; also the default when `--isolated` is given |
| `scoopx` | `real`, plus any copy found in **another scoopx cache root** | a dependency was already fetched by an earlier run |

The junctions stay in place so the app can load its dependencies at run time,
and they point at the real Scoop, so uninstalling a package from the real Scoop
later leaves a dangling junction — `scoopx cache verify` reports that.

## Examples

```powershell
# Run a tool once, without installing it
scoopx --from jq jq '.items | length' data.json

# Pin a version
scoopx --from gh@2.7.0 gh --version

# Pick a GUI entry point from a package
scoopx shortcut 7zip
scoopx shortcut 7zip '7-Zip File Manager.lnk'
scoopx --from 7zip '7-Zip File Manager'   # same thing

# Discover what a package ships
scoopx listbin 7zip

# Get the absolute path of a bin (the package is cached, nothing is run)
$sevenZip = scoopx binpath 7zip 7zFM -q
scoopx binpath aria2            # a package with a single bin is enough
scoopx binpath gh 'bin\gh.exe'  # the manifest form works too

# Dependencies: reuse the ones already installed in your Scoop (default)
scoopx binpath 7zip 7zFM -q --verbose     # prints "Reusing ..."
scoopx --from qrencode qrencode --deps none   # install a private copy instead

# Audit the shortcuts scoopx owns (add --system to include the real Start Menu)
scoopx links
scoopx links fix --dry-run
scoopx links fix --system

# Use in scripts: exit code 0 = found, 1 = not found
if (scoopx hasbin git) { 'git available' }
if (scoopx hasbin --from 7zip 7zfm -q) { '7zfm available' }

# What is cached right now?
scoopx cache
scoopx cache list 7zip --json

# Clean up
scoopx cache verify --fix
scoopx cache purge
```

## How it works

1. The package spec is normalized and hashed into `package/version/arch` (first 16 hex chars of the SHA-256).
2. A private Scoop root is created at `%LOCALAPPDATA%\scoopx\cache\<hash>`. Its `apps` folder is always a real directory; `buckets` gets one junction per real bucket, and `persist` / the download `cache` are junctioned to your real Scoop unless `--isolated` is given.
3. The archives are downloaded first (`scoop download`), then `scoop install` runs inside that private root, so it sees the shared buckets without changing your main installation. A package that is already installed in your real Scoop is copied in instead of downloaded again. Downloading first matters because step 4 moves a real folder: it must not stay moved for the length of a download.
4. Scoop's install-time side effects stay out of your real installation: its `Start Menu\Programs\Scoop Apps` folder is redirected into the cache **only once the download is done** and put back immediately afterwards (a failed download leaves the folder untouched, and `scoopx repair` puts it back if a run was killed mid-way), shortcuts an installer drops on the Desktop are moved into `<hash>\shortcuts`, and `HKCU\Environment` / `PATH` changes are undone.
5. The requested binary (or shortcut) is executed with your arguments — a package with a single bin runs it directly, ambiguous ones show a picker — and its exit code is propagated.
6. The runtime state is cleaned up; the install itself stays cached for the next run.

## Cache

- Location: `%LOCALAPPDATA%\scoopx\cache\<hash>`
- Index: `%LOCALAPPDATA%\scoopx\index.json`
- `--isolated` and `--no-cache` bypass the cache for one run.
- **The cache root on disk is the source of truth; `index.json` is derived metadata.** A root is a cache hit only when `apps\<pkg>` really holds files — an empty `current` left by a failed install is residue, so the next run reinstalls instead of failing with `Not found: <exe>`.
- `cache list` (or bare `cache`) prints package, version, arch, size, status, install date and cache key; `--json` returns the same data as JSON. Statuses: `cached`, `unindexed` (usable root missing from the index), `incomplete` (residue), `missing` (index entry without a directory).
- `cache verify` walks the disk, not just the index, and compares the two: it reports `OK` / `ADOPT` (the index disagrees with the disk — root unindexed, or a different `package`/`version`/`arch`) / `FAIL` (root gone, package incomplete, broken junction, dangling reused dependency) / `DUPE` (two roots for the same package+version). `--fix` removes `FAIL`+`DUPE` roots and rewrites `index.json` from the disk for every `ADOPT` root. Root deletion unlinks the junctions into the real Scoop first, so `persist`, the download cache and reused dependency copies are never deleted through them.
- `cache clean [pkg] [--dry-run]` deletes the version directories a previous `upgrade` superseded — the cache-side equivalent of `scoop cleanup`. It only walks `apps\<pkg>\`: the root and its `current` stay, and only non-current version directories are removed (junctions unlinked, never followed). Without a package every root is considered; a package name only filters. The real Scoop download cache is never touched, which is why `scoop cleanup -k` semantics are deliberately not reused. `--dry-run` lists what would go and how much it frees.
- `cache verify` also reports superseded versions in healthy roots (`Note: N superseded version directories … run 'scoopx cache clean'`), because a root can be perfectly healthy and still waste gigabytes.
- `cache purge <pkg>` matches the index and the roots on disk (case-insensitive), so residue from a failed install — which the index never recorded — can be removed too.
- A failed or interrupted install is rolled back: Start Menu/Desktop shortcuts are removed (overwritten ones restored), `HKCU\Environment` and machine `PATH` are reverted, temp files deleted, and the cache root is deleted **if this run created it** (`--keep` skips that so you can inspect the failure). The rollback runs from a `finally`, so it also covers exceptions thrown mid-install.
- Installs, `cache clean`, `cache purge`, `cache verify --fix` and `links fix` take a global lock (`Local\scoopx-<slug>`), because they all rewrite the same Start Menu folders, `HKCU\Environment` and `index.json`. Read-only commands (`cache list`, `binpath`, `hasbin`) never lock.
- `links` audits the shortcuts scoopx owns under `%LOCALAPPDATA%\scoopx\shortcuts`: targets that no longer exist (`dead`), targets that work but sit in another package's cache root (`drift`), and links still visible in the real Start Menu/Desktop (`stray`, needs `--system`). `links fix` rewrites the target to the package's own cache root, relocates dead targets when the same file exists elsewhere, and moves stray links into the store. Every change is appended to `%LOCALAPPDATA%\scoopx\links-fix.tsv`.

See [docs/scoopx.md](docs/scoopx.md) for the full design write-up.

## Exit codes

| Code | Meaning |
|---|---|
| `0` | Success / binary found (`hasbin`) / nothing wrong (`links check`) |
| `1` | Failure / binary or package not found (`hasbin`) / links needing attention (`links check`), links that could not be fixed (`links fix`) |
| other | Exit code of the invoked binary |

## Uninstall

```powershell
Remove-Item "$env:LOCALAPPDATA\scoopx" -Recurse -Force   # cache + index
```

Then delete `scoopx.bat` and remove its directory from `PATH`.

## License

[MIT](LICENSE)
