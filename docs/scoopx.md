# scoopx — design and usage

`scoopx` is **`npx` for [Scoop](https://scoop.sh)**: it runs a binary from a Scoop
package without permanently installing that package. It is a single
`~63 KB` batch file with an embedded PowerShell script, so there is nothing to
build, install or update.

```
scoopx jq --version
scoopx --from 7zip 7zfm
scoopx aria2            # package with a single bin: runs it directly
scoopx cache            # what is currently cached?
```

---

## 1. Purpose

Scoop is a great way to keep tools installed, but installing something *just to
run it once* has costs: it lands in `apps\`, adds shims to your `PATH`, may
write Start Menu shortcuts and environment variables, and it has to be
uninstalled (or forgotten about) later.

`scoopx` solves this:

| Goal | How scoopx achieves it |
|---|---|
| Run any Scoop package once | Installs into a private Scoop root and runs the binary |
| Do not touch the real installation | The private root is a cache directory; only download/bucket *junctions* are shared |
| Do not leak side effects | Start Menu/Desktop shortcuts and persistent env vars created during the throwaway install are rolled back |
| Be fast on the second run | Installs are cached by `package/version/arch` hash |
| Reuse what already exists | Manifests come from your buckets; already installed packages are copied instead of re-downloaded |

Typical use cases are one-off CLI tools (`jq`, `mdcat`, `aria2`, `fd`), pinned
versions (`gh@2.7.0`), GUI entry points (`scoopx shortcut 7zip`), and CI/script
helpers (`scoopx hasbin --from 7zip 7zfm`).

---

## 2. How it works

### 2.1 Entry point

`scoopx.bat` is a two-part file:

1. A few `cmd.exe` lines that locate `pwsh` (PowerShell 7+) or fall back to
   Windows PowerShell 5.1, read the file, cut everything after the marker
   `#__EMBEDDED_PS_START__` and execute it as a script block, forwarding the
   caller's arguments.
2. The PowerShell implementation, starting at that marker.

Because the PowerShell code is created with `[ScriptBlock]::Create`, the
`$PSScriptRoot` / `$MyInvocation.MyCommand.Path` values are injected manually so
the script can still resolve its own location.

> The file must keep **CRLF** line endings; `.gitattributes` opts `*.bat` out of
> EOL normalization so `cmd.exe` keeps working.

#### Passing the arguments through `-Command`

The embedded script block cannot simply read `$args`: everything after
`-Command` is part of the *PowerShell command line*, and PowerShell re-tokenizes
it as PowerShell source text. A quoted argument such as
`"C:\~\Sync\Raw\vsrustium Visual Studio Code，使用 Rust 重写.md"` therefore
loses its quotes and arrives as four separate arguments, and characters like
`;`, `&` or `$` are treated as syntax or expanded instead of passed on.

The prelude avoids that by reading the argument vector `cmd.exe` already built
for the `powershell.exe` process — `[Environment]::GetCommandLineArgs()` —
skipping past the `-Command` switch, and forwarding the remainder to the script
block with `& $sb @sxT`. That vector was split by the same `cmd.exe` rule that
produced the caller's line, so spaces, quotes, trailing backslashes and
special characters survive verbatim.

The trailing `%*` on that line is still required: it is what makes `cmd.exe`
place the caller's arguments on the PowerShell command line in the first place,
and that command line is the vector the prelude reads back. The `#` right
before it opens a PowerShell comment so the `%*` text is not also evaluated as
PowerShell source, which would reintroduce the re-tokenization the prelude
just avoided. Remove either the `%*` or the `#` and the argument vector either
disappears or is double-parsed.

### 2.2 One run, step by step

1. **Parse arguments.** Subcommands (`shortcut`, `binpath`, `links`, `listbin`,
   `hasbin`, `cache`, `help`), options (`--from`, `--shortcut`,
   `--isolated`, `--no-cache`, `--keep`, `--silent`, `--verbose`, `--async`,
   `--wait`, `--arch`, …), then the binary (or shortcut) and its arguments.

   `--help` / `-h` documents the subcommand it follows (`scoopx cache verify
   --help`), and falls back to the top-level help only when nothing is being
   run yet. After a package name it is passed through, so `scoopx jq --help`
   asks jq, not scoopx. `scoopx help <command> [action]` prints the same text
   without needing the subcommand position.

   **Only the first word is the program.** `scoopx <pkg> <bin> ...` looks like
   `--from` but is not: `<pkg>` is taken as the binary and `<bin>` becomes its
   first argument. Programs usually accept the stray word and then misbehave
   quietly — `scoopx IrfanView i_view64 pic.jpg` makes IrfanView treat its
   argument list as the browse list, so “next file” stops at that one image and
   the folder looks empty of everything else. The shape is only ambiguous, never
   provably wrong, so scoopx reports it instead of re-parsing the line:

   ```
   [scoopx] Note: 'i_view64' is a bin of 'IrfanView'; only the first word on the line is
   [scoopx]       the program, so 'i_view64' is passed to 'IrfanView' as an argument.
   [scoopx]       To run that bin:  scoopx --from IrfanView i_view64 pic.jpg
   ```

   The check is limited to a `<bin>` that the package actually declares, and a
   `<bin>` that begins with `-` is never considered, so ordinary
   `scoopx <program> <flags>` lines stay quiet.
2. **Normalize the package spec.** `7zip`, `gh@2.7.0`, `main/aria2`,
   `https://…/app.json`, `C:\…\app.json` are all reduced to
   `{ name, version, url, path }`.
3. **Compute the cache key.** `SHA256("package/version/arch")`, first 16 hex
   chars. Version/arch are resolved from the manifest when possible, so
   `scoopx gh` and `scoopx gh@latest` map to the same entry.
4. **Prepare the private Scoop root** at `%LOCALAPPDATA%\scoopx\cache\<hash>`:
   - `buckets\` gets a junction per real bucket, so `scoop install` can resolve
     manifests without owning your buckets;
   - `apps\` is *always* a plain directory (never a junction) so an install
     cannot write into your real `apps`;
   - `persist\` and the download `cache\` are junctioned to the real Scoop
     unless `--isolated` is used;
   - with `--deps real` (the default) dependencies already installed in your
     Scoop are pre-placed in `apps\` as junctions, so `scoop install` skips its
     own copies (see 2.4b).
5. **Cache hit?** If the cache directory exists and the package is really
   installed there (a `current` junction or a version directory), skip the
   install. A broken/partial entry is detected and reinstalled.
6. **Install (cache miss).** `scoop install` runs in a child PowerShell with
   `SCOOP` pointed at the private root. Afterwards scoopx:
   - restores the `PATH` and `HKCU\Environment` values scoop may have changed;
   - removes/restores Start Menu and Desktop shortcuts created by the install;
   - renames the cache directory if the final hash differs;
   - records the entry in `index.json`.
7. **Run the binary.** `Run-WithEnv` replays the recorded `env_add.json`
   variables, then invokes the resolved executable. A GUI image is started
   detached (the console window closes with scoopx); a console image is waited
   for and its exit code forwarded. `--async` / `--wait` override the decision
   (see 3.7).

### 2.3 Resolving which binary to run

- `scoopx <bin>` first checks `PATH`. If found, the system binary runs and scoopx
  exits immediately (this is what makes `scoopx git status` cheap).
- Otherwise `<bin>` is treated as a package name. After installation scoopx
  resolves it with `Resolve-BinEntry`: the manifest `bin` entries, then the
  generated shims, then a single file with that leaf under `current\`.

  Bin names are compared through one normaliser (`Get-BinNameInfo`) so that the
  manifest path, the flat shim name and a pasted absolute path are equivalent.
  Both separators work, `[IO.Path]` is never used to split a manifest string
  (outside Windows it does not treat `\` as a separator at all), and matching
  is ordered so ambiguous names are rejected instead of guessed:

  | Given | Matches |
  |---|---|
  | `bin\XXX.exe`, `bin/XXX.exe`, `.\bin\XXX.exe`, `current\bin\XXX.exe` | the manifest path |
  | `C:\...\apps\<pkg>\current\bin\XXX.exe` (from `binpath`) | the manifest path |
  | `XXX` (the shim name Scoop derives: `strip_ext(fname $target)`) | that bin, or `shims\XXX.exe` |
  | `XXX.exe` | the bin whose leaf is `XXX.exe` |
  | `XXX` when two bins share the stem (`bin\a\XXX.exe`, `bin\b\XXX.exe`) | nothing — the name is ambiguous |

- If no bin matches, the name is matched against the manifest `shortcuts` (exact
  label, exact exe, optional `.lnk`); a loose substring match is accepted as a
  last resort before the picker.
- If nothing matches, scoopx asks the manifest for its runnable entries:
  - **exactly one bin** (e.g. `aria2` → `aria2c.exe`) is run directly — no
    prompt;
  - a package with no bins but a single shortcut is treated the same way;
  - ambiguous packages (`7zip`, `sysinternals`, …) show an interactive list.
- `scoopx binpath <pkg> [bin]` reuses the same resolver and prints the absolute
  path instead of running anything, which is what shortcuts and scripts should
  point at.
- `scoopx links` audits the `.lnk` files stored under
  `%LOCALAPPDATA%\scoopx\shortcuts` (see 2.4a).

### 2.4 Isolation of side effects

Scoop does more than unpack files. During an install it also calls
`create_startmenu_shortcuts`, `env_set`, `env_add_path` and `install_psmodule`,
none of which are redirected by `$env:SCOOP` — a temporary install would otherwise
leave **permanent Start Menu shortcuts** and user environment variables behind.
scoopx attacks this in two layers.

**Layer 1 — redirect Scoop's own shortcut folder.** Scoop writes its shortcuts
into `%APPDATA%\Microsoft\Windows\Start Menu\Programs\Scoop Apps`, a folder Scoop
owns exclusively. For the duration of the install scoopx moves that folder aside
and replaces it with a junction to `<cache>\shortcuts`, so Scoop's
`WScript.Shell` calls land inside the cache. Afterwards the real folder is put
back and the junction (and anything written through it) removed. This produces
no flicker in the real Start Menu, because the real folder never contains the
temporary shortcuts.

Moving a real folder is the one risky step in the whole script, so it is
ordered and bounded to make the risk as small as possible:

| Guard | Why |
|---|---|
| `scoop download` runs **before** the folder is touched | `scoop install` downloads, unpacks, *then* creates shortcuts. Redirecting first kept the real folder aside for the whole download - minutes on a slow mirror. With the archives already on disk, the redirection only covers the unpack/install step. |
| no pre-download, no redirection | If `scoop download` reports an error (unsupported manifest type, proxy, retry), the real folder is left exactly where it is and Layer 2 cleans up the shortcuts afterwards. Start Menu flicker is the lesser evil compared with a folder that is gone while a download runs. |
| junction target created first | The rename cannot end in "cannot create the junction": `<cache>\shortcuts` exists before the real folder is moved. |
| rename, never delete | The real folder is renamed inside its own parent (atomic on NTFS), so it is unreachable for microseconds, not for the install. Nothing in this path deletes a directory. |
| failing junction is undone immediately | If the junction still cannot be created, the rename is reversed on the spot and the install continues without redirection (Layer 2 covers it). |
| `restore` renames instead of deleting | Whatever occupies the path is renamed to `.scoopx-leftover-<id>`; if the backup cannot be moved back it is retried, then **copied** into place, and the backup is kept and reported. A Start Menu without Scoop's apps is never an acceptable end state. |
| leftover repair on every install | Before an install starts - and before the folder is moved again - scoopx puts back a folder a crashed run renamed aside, and unlinks a junction it left behind. `scoopx repair` does the same on demand. |

**Layer 2 — snapshot and roll back everything else.** Installers and manifest
hooks can still write anywhere, so scoopx records the shell state before the
install and compares afterwards:

| Side effect | Countermeasure |
|---|---|
| `.lnk` elsewhere (user/system Desktop, other Start Menu folders) | Every `.lnk` under per-user and machine-wide Start Menu and Desktop is hashed before the install; new ones are moved into `<cache>\shortcuts`, and shortcuts that existed before but were rewritten are restored from a backup. |
| `env_set` / `env_add_path` / `PSModulePath` | `HKCU\Environment` is snapshotted (raw values + registry kinds) and restored: values the install added are deleted, changed ones are put back. |
| User/Machine `PATH` | Compared before/after and restored if scoop modified it. |
| Persistent scoop state | `SCOOP`, `SCOOP_CACHE`, `SCOOP_CACHE_DIR` are process-scoped and restored in a `finally` block. |

Both layers run inside the same `finally`, so a failed or cancelled install
cannot leave shortcuts or env changes behind either.

> A failed install is a transaction that is rolled back, not just a run that
> stopped. `Install-Package` opens an install journal before it does any work
> and marks it complete only at the very end; the `finally` runs
> `Rollback-InstallJournal` for everything else, including exceptions in the
> middle of the function. The journal undoes, in reverse order: the process
> environment, `HKCU\Environment` and machine `PATH`, the "Scoop Apps" folder
> (`Redirect-ScoopAppsFolder` is crash-safe: a leftover `*.scoopx-backup-<id>`
> is restored rather than deleted, and the id keeps two runs from colliding),
> shortcuts (menus cleaned, overwritten links restored from the snapshot),
> temporary files, and finally the cache root — but only one this run
> created. `--keep` skips that last step so the failure can be inspected.

### 2.4c Concurrency

Runs overlap in practice (a shell spawning two `scoopx` at once, or `cache
verify --fix` while a background install is running), and every write here is
to shared state: the Start Menu/Desktop folders, `HKCU\Environment`, the
real download cache and `index.json`. The shortcut snapshot in particular is
only meaningful if nothing else rewrites the menus while it is taken and
compared — which is exactly what `Redirect-ScoopAppsFolder` does to the same
folder. So all of it serialises on one named mutex,
`Local\scoopx-<slug of %LOCALAPPDATA%>`:

| Operation | Locked |
|---|---|
| `Install-Package` (snapshot, redirect, scoop install, restore, index write) | yes, first thing after parsing |
| `upgrade` (same isolation, plus `scoop update` and the index write) | yes, for the whole run, including every parallel worker |
| `cache clean` (removes version directories inside roots) | yes |
| `cache purge` (single package and whole cache) | yes |
| `cache verify --fix` | yes |
| `links fix` (not `check`, and not `--dry-run`) | yes |
| `cache list`, `cache export`, `cache find`, `binpath`, `hasbin`, `listbin` (read-only) | no |
| any run with `--cached-only` | no (never installs) |

The lock is reentrant on the same thread (callers nest), waits up to 120 s and
throws a clear error instead of corrupting state, and is released on every
path including an unhandled error or an `exit`. Reads never lock, so a cache
hit stays instant.

### 2.4a Shortcut store and link auditing

Shortcuts a temporary install wanted to create never stay in the real Start
Menu; the 426836e rollback moves them into `%LOCALAPPDATA%\scoopx\shortcuts`,
which keeps their original layout (`Programs\Scoop Apps\7-Zip\...`,
`Desktop\...`). Because those `.lnk` files hold an absolute path into
`cache\<hash>\`, they can still go stale:

| Problem | Cause | `links` status |
|---|---|---|
| Target file deleted | the cache root was purged | `dead` |
| Target points at another package's root | the install landed in a root owned by a different package (e.g. 7zip inside the `QREncode` root) | `drift` |
| Target gone, but the same file exists elsewhere in the package's own root | cache root was renamed after the hash was resolved | `relocate` |
| Link still visible in the user's Start Menu/Desktop | created before the rollback existed | `stray` |

`scoopx links` resolves the canonical root for each package (`<hash>` of
`package//<arch>`, falling back to the newest index entry) and compares it with
the root the link actually uses. `links fix` rewrites `TargetPath` to the
canonical root, keeps the working directory at the same depth below
`apps\<pkg>`, leaves an explicit `IconLocation` untouched (`,0` follows the
new target automatically), and moves `stray` links into the store. Every
change is appended to `%LOCALAPPDATA%\scoopx\links-fix.tsv` so it can be undone.

### 2.4b Dependency reuse (`--deps`)

A temporary install normally unpacks its own copy of every dependency, and of
Scoop's install helpers (`7zip`, `lessmsi`, `innounp`, ...). Those copies are
small but repeated in every cache root: on a machine with a dozen such roots that
was ~120 MB of duplicates.

`Install-Package` therefore resolves the package's dependency list first — by
asking Scoop itself (`scoop depends <pkg>` run against an empty root, so helpers
Scoop would install are included) — and then pre-places any dependency that is
already installed as a **junction inside `<cache>\apps\`**:

```
<cache>\apps\7zip       -> C:\Users\...\Scoop\apps\7zip   (junction)
<cache>\apps\lessmsi    -> C:\Users\...\Scoop\apps\lessmsi (junction)
<cache>\apps\qrencode    (real directory, just unpacked)
```

Scoop's `installed()` / `prune_installed()` only look at whether a package
directory exists in `apps\`, so `scoop install` then skips those dependencies
instead of unpacking duplicates — no Scoop patch is needed.

| `--deps` | Reused from | Notes |
|---|---|---|
| `real` (default) | your real Scoop only | what almost every Windows package needs |
| `none` | nothing | private copy per cache root; `--isolated` and `-i` imply this |
| `scoopx` | real Scoop, then other scoopx cache roots | opt-in because the link crosses cache roots |

Consequences worth knowing:

- The junctions stay in place: the app loads its dependency DLLs at run time.
- They point at your real Scoop, so uninstalling that package from the real
  Scoop leaves a dangling junction; `scoopx cache verify` reports it as
  `reused dependency '...' dangles -> ...`.
- `scoopx cache purge` deletes only the cache root; the dependency copies in the
  real Scoop are never touched (the junctions are unlinked, not followed).
- A dependency that is *not* installed anywhere is left to `scoop install`, which
  fetches it normally.

### 2.5 Cache layout

```
%LOCALAPPDATA%\scoopx\
├─ index.json                     # { version, entries: { <hash>: { package, version, arch, installed } } }
└─ cache\
   └─ <hash>\                     # one private Scoop root per package/version/arch
      ├─ apps\<package>\<version>\ # the unpacked app
      │  └─ current\              # junction to the version directory
      ├─ buckets\                 # junctions to the real buckets
      ├─ shims\                   # scoop-generated shims
      ├─ cache\                   # junction to the real download cache (unless --isolated)
      ├─ persist\                 # junction to the real persist (unless --isolated)
      ├─ env_add.json             # recorded env_add for replay at run time
      └─ shortcuts\               # shortcuts Scoop/installers wanted to add
```

`index.json` is a **derived** catalogue, never the authority. What decides whether
a run is a cache hit, whether a root can be purged, and whether an entry is
healthy is the root on disk: a root counts only when `apps\<pkg>` really holds
files (an empty `current` left by a failed install is residue, not a hit).
`index.json` is rebuilt from the disk whenever it disagrees:

- `cache verify` walks the disk (not the index) and diffs the two, printing one of
  `OK` / `ADOPT` (the index disagrees: root unindexed, or a different
  `package`/`version`/`arch` — the line shows what the index claims) /
  `FAIL` (root gone, package incomplete, broken junction) / `DUPE` (two roots for
  the same package+version — older keys kept the package's on-disk casing, so
  `aria2` and `Aria2` could each own one).
- `cache verify --fix` removes `FAIL`/`DUPE` roots and rewrites `index.json` from
  the disk for every `ADOPT` root, so the two agree again; `FAIL` also covers
  roots left behind by a failed install, which used to be invisible to both
  `cache purge` and the index. A missing manifest is only a note (bins still
  resolve by name), never a reason to delete a working root.
- `cache purge <pkg>` matches index entries *and* roots on disk (case-insensitive),
  so a residue root is removable even though it was never recorded.
- A cache hit with an unindexed root writes the metadata back on the spot, so
  `cache` never hides a root that `scoopx <pkg>` would reuse.
- The cache key lower-cases the package name, so `scoopx Aria2` and `scoopx aria2`
  share one root (`cache verify` collapses roots made before that fix).

### 2.6 Upgrading a cache root

`scoopx upgrade` does not reimplement an upgrade. It compares the version in the
root's `current` junction with the version in the bucket manifest and, when they
differ, runs **Scoop's own `scoop update <pkg>`** with `$env:SCOOP` pointed at
the cache root. Scoop's download, unpack, `current` junction, shims, installer
handling and manifest-driven `env_*` all run exactly as they do for an installed
app.

Run one at a time (`--jobs 1`), the isolation is the same one an install uses,
and it is literally the same function: `Invoke-ScoopInCacheRoot` runs either
`scoop install` or `scoop update`, pre-downloads the archive with
`scoop download` before the real `Scoop Apps` folder is moved aside, snapshots
and reverts Start Menu/Desktop shortcuts, restores `HKCU\Environment` and
machine `PATH`, and fills the install journal so a failed upgrade rolls those
side effects back. A failed upgrade never deletes the root itself (it
pre-existed); the files Scoop already unpacked stay. A parallel batch does the
shared part once for the whole run instead (below).

`scoop update <pkg>` also checks Scoop's own `LAST_UPDATE` stamp and, when it is
older than three hours, self-updates Scoop and syncs every bucket before touching
the app. In a throwaway root that would git-clone Scoop into `cache\<hash>\apps`
and rewrite the user's `config.json`. `Invoke-Upgrade` therefore points
`XDG_CONFIG_HOME` at a copy of `%USERPROFILE%\.config\scoop\config.json` whose
`last_update` is set to now: proxy/aria2/every other setting is preserved, the
self-update and bucket sync are skipped, and anything Scoop writes to its config
lands in the copy (deleted afterwards), never in the real file.

#### Parallel batches (`--jobs`)

A batch of more than one package runs up to `--jobs` (default 4) `scoop update`
processes at once; Scoop's own per-app update is serial, so the concurrency is
scoopx's. `--jobs 0` means one worker per CPU (capped at 8), and a batch is never
wider than the number of packages - a single package therefore always uses the
per-package path above.

| Concern | How the batch handles it |
|---|---|
| Per-root environment | Each child builds its own process environment (`SCOOP`, `SCOOP_CACHE`, `SCOOP_CACHE_DIR`, `XDG_CONFIG_HOME`) in its `-Command` text (`Start-ScoopUpdateWorker`); the parent's environment is never repointed. |
| `HKCU\Environment`, machine `PATH` | Snapshotted once before the first child, restored once after the last (`Invoke-UpgradeParallel`). Concurrent `env_set` / `env_add_path` writes are wiped by the restore. |
| Shortcuts | The real `Scoop Apps` folder is **not** moved aside for a parallel batch - with several Scoop processes writing at once it would have to stay hidden for the whole run. Instead the menus are snapshotted first, and afterwards (`Restore-BatchShortcuts`) a new `.lnk` is routed by its target into the `shortcuts` store of the cache root it points at, a pre-existing link that was overwritten is restored from the backup, and a link that points nowhere in the cache is removed. |
| One failure | Reported (plus Scoop's output) and counted; the other workers finish and the batch still restores the shared state. A running process (`Running process detected`) is a skip. |
| Retry | A failed worker is retried once, one at a time, through the per-package path. That retry is the only point where a parallel run moves the real `Scoop Apps` folder, it happens after every worker has exited, and it uses the same crash-safe rename/junction/restore as an install (a leftover backup is put back by `scoopx repair` and by the repair at the start of the next run). |
| Killed mid-run | A batch never leaves the folder renamed; at worst the new `.lnk` files are still in the menus, and `scoopx links fix --system` moves them into the store. |
| `--jobs 1` | Falls back to the per-package path: each root gets its own Start Menu redirect and its own install journal, exactly like an install. |
| Caveat | Two installers that use the same fixed temp path can collide when run simultaneously; `--jobs 1` avoids that, at the cost of speed. |

| Decision | Rule |
|---|---|
| Which roots | Only version-less keys (`sha256(pkg//arch)`): a root created by `scoopx gh@2.7.0` or `gh@latest` was asked for that version and is reported, not upgraded. |
| Which packages | Named packages only, or every cached root when no name is given. `cache`/`bucket` spellings (`main/7zip`, `7zip@2.0`) are accepted as names. |
| Is it newer? | `latest -eq installed` → reported current, with no Scoop call at all. Anything else is handed to `scoop update`, which makes the real decision (it also skips a version it considers not newer). |
| Where the version comes from | The bucket manifest your Scoop uses (`Get-PackageManifest`), not a network query. Buckets are **not** refreshed: run `scoop update` first when a package looks current although the bucket moved on. |
| Index | The key is version-less on purpose, so after the upgrade `index.json` is rewritten from the disk (`Set-CacheIndexEntry`). `Get-CacheRootMetadata` reads the version from `current`, so a root holding both the old and new version directory reports the new one. |
| Shortcuts | The new `.lnk` files land in the root's `shortcuts` store, like an install. If Scoop removed the old version directory, a stored link can go `dead`; `scoopx links fix` relocates it. |
| Dependencies | Only the named package is updated. A reused dependency (`--deps real`/`scoopx`) follows your real Scoop; a private copy (`--deps none`) is left as it is. |
| The version it replaced | Stays in the root until something removes it. `scoop update` deliberately keeps the old version and leaves the removal to `scoop cleanup`; scoopx has no rollback to the old version (`scoopx pkg@1.2` re-caches a pinned root instead), so `--clean` does that removal right after a successful upgrade, and `scoopx cache clean` does it afterwards for runs that skipped the flag. |

#### Superseded versions (`cache clean`)

`upgrade` runs the update, not the cleanup, so a root can be perfectly healthy
and still carry the previous version. That is the same situation `scoop cleanup`
exists for, and scoopx's equivalent is `scoopx cache clean`:

```powershell
scoopx cache clean --dry-run      # how much is reclaimable, per package
scoopx cache clean                # remove every superseded version
scoopx cache clean 7zip aria2     # only these packages
scoopx upgrade --clean            # remove them as part of the upgrade
```

What it removes is only `apps\<pkg>\<version>` directories that are not the
current one. The root, its `current`, its `shims`, its `buckets` and its
`shortcuts` store all stay, so `cache purge` is still the command for "delete
the root". Both layouts Scoop produces are handled:

| Layout | How the current version is found |
|---|---|
| `current` is a junction to `<version>` (normal installs) | the junction's target leaf |
| `<version>` is a link to `current` (the reverse-junction layout these roots use after `scoop update`) | the version directory whose target leaf is `current` |
| neither (no `current`, no link) | the newest version name, the same fallback Scoop uses |

Deliberately **not** delegated to `scoop cleanup`:

- one Scoop process per package is not worth it, and the decision is a directory
  listing;
- `scoop cleanup -k` also deletes outdated downloads, and that download cache
  belongs to the real Scoop, which scoopx leaves alone by design.

Deletion reuses `Remove-CacheRoot`, so a junction held inside a version directory
is unlinked rather than followed. `cache verify` reports the backlog
(`Note: N superseded version directories …, X MB reclaimable - run 'scoopx cache
clean'`) so a store full of old versions shows up in a health check instead of
being discovered by accident.

## 3. Usage

### 3.1 Commands

| Command | Description |
|---|---|
| `scoopx <bin> [args...]` | Run a `PATH` binary, or install the package of that name and run its bin. |
| `scoopx --from <pkg> <bin> [args...]` | Install `<pkg>` temporarily and run `<bin>`. |
| `scoopx --from <pkg> <shortcut>[.lnk]` | Install `<pkg>` temporarily and run that manifest shortcut. |
| `scoopx --shortcut <name>` | Force shortcut resolution (instead of a bin) for the `--from` name. |
| `scoopx shortcut <pkg> [sc[.lnk]] [args...]` | List the manifest's shortcuts and run the chosen one, or run the named one directly; everything after the shortcut name is passed to the program. |
| `scoopx binpath <pkg> [bin] [--json]` | Print the absolute path of a bin (installs into the cache, executes nothing). |
| `scoopx links [check\|fix] [--dry-run] [--json] [--system]` | Audit the `.lnk` files scoopx owns; `fix` rewrites dead/drifting targets and moves stray links out of the real menus. |
| `scoopx repair [--json]` | Put back the real `Start Menu\Programs\Scoop Apps` folder when a run was killed while it was redirected. Installs do this automatically; this is the manual entry point. |
| `scoopx listbin <pkg> [--json]` | Print `bin` entries from the manifest (no install); the cached manifest is preferred. |
| `scoopx hasbin [--from <pkg>] [bin]` | Test whether a binary/package exists; exit code only. |
| `scoopx cache [list] [filter] [--json] [--no-size]` | List cached applications and disk usage (the default view). |
| `scoopx cache export [filter] [--size] [--compress]` | JSON inventory of every runnable entry point (bins, shortcuts, shims) with absolute paths, args and the package's environment. Read-only, offline, no lock. |
| `scoopx cache find <name> [--json]` | Which cached package provides this bin/shim/shortcut. |
| `scoopx cache clean [pkg]` | Remove the version directories an `upgrade` superseded (the `scoop cleanup` of the cache). |
| `scoopx cache purge [pkg]` | Remove all cached packages, or one package (matched in the index and on disk). |
| `scoopx cache verify [--fix]` | Validate cache roots against the disk; `--fix` removes broken roots and re-indexes usable ones. |
| `scoopx upgrade [pkg...] [--jobs N] [--dry-run]` | Upgrade cached packages in place with Scoop's own `scoop update` (see 2.6). Without a package every root is checked; up to `--jobs` upgrades run at once. |
| `scoopx help [command] [action]` | Help for one command or one cache action; same as `scoopx <command> --help`. |

#### Command taxonomy

The split is by **what a command acts on**, not by whether it writes to disk.

| Object | Commands | Why there |
|---|---|---|
| A package / one run | the default action (install + run), `upgrade`, `shortcut`, `binpath`, `listbin`, `hasbin` | Parse a package and its manifest; may install or upgrade one and run something from it |
| The cache store | `cache list\|export\|find\|purge\|verify` | The subject is `<data>\cache` and `index.json`; a package name is only a filter |
| The shell's links and menus | `links`, `repair` | The subject is the real Start Menu / Desktop, which can span several cache roots |
| Metadata | `help`, `--version` | — |

Read-only is not a group of its own: `binpath`, `hasbin` and `listbin` write
nothing and are still top-level, because they are about a package. `cache purge`
and `cache verify --fix` do write and are still `cache` actions, because they
delete/repair **the store**. The dividing question is "what is the noun?", not
"does it mutate?".

`upgrade` therefore is a top-level verb next to `install`: it changes which
version a cache root holds and goes through the whole install transaction (the
global lock, `Scoop Apps`/environment isolation, the install journal, the
`env_add` replay, the `--jobs` workers). `purge` stays under `cache`: it removes
roots, and `<pkg>` only narrows which roots. Naming follows Scoop itself, where
`scoop update <app>` is a verb and `scoop cache` manages the download cache.

### 3.2 Options

scoopx's own options must come *before* the binary (`scoopx --wait mpv`); once
the first positional is known, the rest of the line belongs to the program.

| Option | Meaning |
|---|---|
| `--from <pkg>` | Package spec instead of the first positional argument. |
| `--shortcut <n>` | Run the manifest shortcut named `<n>` (`.lnk` optional). |
| `--deps <mode>` | Dependency handling: `real` (default: reuse what your Scoop has), `none` (private copy), `scoopx` (also reuse other scoopx cache roots). |
| `-i`, `--independent` | Pass `--independent` to Scoop: no dependencies are installed at all. |
| `-k`, `--no-cache` | Ignore the scoopx cache and the download cache. |
| `-s`, `--skip-hash-check` | Skip hash validation (use with care). |
| `-u`, `--no-update-scoop` | Do not self-update Scoop during install (default on). |
| `-a`, `--arch <arch>` | Force `64bit`, `32bit` or `arm64`. |
| `--isolated` | Do not reuse the real `apps`, `persist` or download cache. Implies `--deps none` unless `--deps` is given. |
| `--cached-only` | Answer from the cache or fail. No install, no download, no install lock; a bin name is resolved inside the cache as well. |
| `--version`, `-V` | Print the version and exit. |
| `--data-dir <path>` | Use another data root (also `$env:SCOOPX_DATA`). |
| `--keep` | Keep the cache directory after the run (debugging). Also stops a failed run from deleting the root it created. |
| `-q`, `--silent` | Suppress progress output. |
| `--verbose` | Print cache decisions and install steps. |
| `--async`, `--gui` | Do not wait: exit at once, no console kept open. Forced on a console program, its output is lost. `--gui` is an alias of `--async`. |
| `--wait` | Force the waiting launch whatever the image is. |
| `--json` | Machine-readable output for `cache` / `binpath` / `links check` / `listbin` / `cache find`. |
| `--no-size` | With `cache list`: skip the recursive size walk. |
| `--size` | With `cache export`: add a per-root `size`. |
| `--compress` | With `cache export`: single-line JSON. |
| `--fix` | With `cache verify`: remove broken roots and re-index usable ones; with `links`: rewrite/relocate broken links. |
| `--dry-run` | With `links fix`, `upgrade` or `cache clean`: show the plan without changing anything. |
| `--clean` | With `upgrade`: also delete the version each successful upgrade superseded. |
| `--jobs N`, `-j N` | With `upgrade`: how many `scoop update` runs at once. Default 4; `0` = one per CPU (capped at 8); `1` = one at a time with per-package isolation. |
| `--system` | With `links`: include the real Start Menu and Desktop in the scan. |
| `-h`, `--help` | Help. |

### 3.3 Package specs

| Form | Meaning |
|---|---|
| `aria2` | Latest version from your buckets; a cached entry is reused. |
| `gh@2.7.0` | Pinned version. |
| `main/aria2` | Explicit bucket. |
| `https://…/app.json` | Manifest URL. |
| `C:\path\to\app.json` | Local manifest. |
| `aria2@latest` | Latest, resolved to the manifest version. |

### 3.4 Shortcut names

A shortcut name is matched against the manifest `shortcuts` entries: exact
label (`7-Zip File Manager`), exact exe (`7zFM` / `7zFM.exe`), or a
case-insensitive substring of either. A trailing `.lnk` is ignored, so
`--from 7zip '7-Zip File Manager.lnk'` and `--from 7zip '7-Zip File Manager'`
are equivalent. Bins win when a name matches a bin exactly.

Arguments after the name reach the program, the same way a bin's do:

```powershell
scoopx shortcut mpv mpv movie.mkv     # the shortcut entry (mpv.exe), with a file
scoopx --from mpv mpv movie.mkv       # same
```

A manifest shortcut is resolved to the `.exe` it names and started directly -
scoopx never launches a stored `.lnk` - so what happens to arguments is
scoopx's own decision, not the shell's. (A shortcut *file* does accept them too:
`start foo.lnk movie.mkv` appends the tail to the link's command line. That
behaviour is not relied on here; see 3.7 for what scoopx does instead.)

### 3.5 Examples

```powershell
# One-off CLI tools
scoopx jq '.items | length' data.json
scoopx --from aria2 aria2c --version
scoopx aria2 --version                  # same thing: single-bin package

# Pin a version
scoopx --from gh@2.7.0 gh auth status

# GUI entry points
scoopx shortcut 7zip
scoopx shortcut 7zip '7-Zip File Manager.lnk'
scoopx shortcut mpv mpv movie.mkv      # shortcut + arguments for the program
scoopx --from 7zip '7-Zip File Manager'     # same shortcut, no picker
scoopx listbin 7zip

# Paths for scripts and shortcuts (package is cached, nothing is executed)
$sevenZip = scoopx binpath 7zip 7zFM -q
scoopx binpath aria2 --json             # single-bin package: no name needed

# Audit the .lnk files scoopx owns (--system also scans the real menus)
scoopx links
scoopx links fix --dry-run
scoopx links fix --system

# Scripting
if (scoopx hasbin --from 7zip 7zfm -q) { '7zfm available' }
scoopx cache --json | ConvertFrom-Json | Select-Object package, version, size

# Cache maintenance
scoopx cache
scoopx cache verify --fix
scoopx cache clean --dry-run
scoopx cache clean
scoopx cache purge 7zip

# Upgrade cached packages (all, or the ones named)
scoopx upgrade --dry-run
scoopx upgrade
scoopx upgrade 7zip aria2
scoopx upgrade --jobs 8          # 8 updates at once
scoopx upgrade --jobs 1          # per-package isolation, one at a time
scoopx upgrade --clean          # also drop the version each upgrade replaced
```

### 3.6 Exit codes

| Code | Meaning |
|---|---|
| `0` | Success; for `hasbin`: found; for `binpath`: path printed; for `links check`: nothing wrong. For a detached (GUI) launch: the program was started, scoopx no longer waits, so the program's exit code is not available. |
| `1` | Failure; for `hasbin`: not found/missing package; for `binpath`: package/bin not found; for `links`: links need attention or could not be fixed; for `upgrade`: a package failed, is not cached, or has no manifest in the buckets. |
| other | The exit code of the binary that was run. |

### 3.7 The console window: GUI vs console, and `--async` / `--wait`

`scoopx` is a batch file, so the console window it runs in belongs to
`cmd.exe` and `powershell.exe`, not to the program being started. A GUI program
(mpv, 7-Zip, …) never creates a console of its own, yet the window used to stay
on screen for the program's whole lifetime, because both `cmd.exe` and
PowerShell wait for their child (PowerShell's `&` blocks on native programs,
GUI ones included).

By default that wait is now decided per program. Before launching, scoopx reads
the target's PE optional header (`Subsystem` field, offset `0x44`: `2` = GUI,
`3` = console):

- **GUI image** → started detached and `scoopx` exits at once, so the console
  window closes with scoopx instead of with the program.
- **Console image** → run in this console and waited for, exactly as before:
  its output, exit code and Ctrl-C handling depend on that console.
- **Not a PE image** (a `.cmd`/`.bat` wrapper, an unreadable file) → treated as
  a console program and waited for, because that is the safe assumption.

#### The console wrapper of a GUI program

One shape defeats the subsystem rule, and it is common: a package ships a
`.com` next to an `.exe`. mpv's manifest declares `bin: mpv.com` and
`shortcuts: [mpv.exe, mpv]` - the `.com` is the console build, a
console-subsystem image that forwards to the GUI `mpv.exe` and waits for it.
Read on its own it is a console program, so the console stayed for the whole of
`scoopx mpv movie.mkv`; the window the user saw *was* the console scoopx had
been started in, and it closed when the film ended.

So a `.com` whose same-named `.exe` is a GUI image is treated as a GUI
program, and the decision moves from "what image is this" to "what was it asked
to do":

| Invocation | Mode | Why |
|---|---|---|
| `scoopx mpv movie.mkv` | detached | a file to play is a GUI session |
| `scoopx mpv https://...` | detached | same, a URL to play |
| `scoopx mpv` | detached | bare name: open the player |
| `scoopx mpv --version` | waited | options only: the printed text is the result |
| `scoopx mpv movie.mkv > log.txt` | waited | stdout/stderr redirected: a pipe wants the text |
| `scoopx --gui mpv --version` | detached | `--async`/`--gui` overrides |
| `scoopx --wait mpv movie.mkv` | waited | `--wait` overrides |

The wrapper itself is started detached, never replaced by the `.exe`, so
whatever else it does - forwarding arguments, setting up a path - still
happens. The `.exe` is only read to learn that the pair is GUI.
`--async` (its old spelling `--gui` still works) and `--wait` override the
decision:

```powershell
scoopx mpv                          # GUI image: detached, console closes
scoopx jq '.items | length' f.json  # console image: waited for, as before
scoopx --async some.cmd             # force the detach (output is lost)
scoopx --wait mpv                   # force the wait: gets mpv's exit code back
```

What the detached launch does and does not do:

- The detached program inherits the environment `scoopx` built for it
  (`SCOOP`, `SCOOP_CACHE`, `env_add_path`, `env_set`), so `$dir`, `$persist_dir`
  and dependency paths keep working.
- The exit code is `0` once the program is running; scoopx no longer waits, so
  the program's own exit code is lost. Use `--wait` when a script needs it.
- When the name resolves to a Scoop shim on `PATH` (a package that is already
  installed), the sibling `<name>.shim` file is followed to the real exe and
  the subsystem is read from that: the shim is itself a console program that
  waits for its target, so detaching the shim would only move the waiting into
  a hidden console.
- A program that *attaches* to the parent console for logging (mpv's
  `--terminal=auto` does) may lose that log output when the console goes away.
  A package that misbehaves can be given its own switch
  (`scoopx mpv --terminal=no`) or forced back with `--wait`.
- Neither flag removes the console window itself, and nothing inside the script
  can: the window is allocated for `cmd.exe` before any scoopx code runs. To
  avoid even the brief flash when scoopx is started from Explorer, `Win+R` or a
  shortcut, go through the windowless entry point `scoopx.vbs` (3.8).

### 3.8 The windowless entry point (`scoopx.vbs`)

`scoopx.vbs` sits next to `scoopx.bat` and starts it without ever drawing a
console window:

```
wscript.exe "C:\path\to\scoopx.vbs" mpv
```

`wscript.exe` is a GUI-subsystem program with no console of its own, and it
starts `cmd /c scoopx.bat ...` through `WScript.Shell.Run cmdLine, 0, True`
(window style `SW_HIDE`, wait). `cmd.exe` therefore has its console hidden from
the moment it is created — no window is ever drawn, not even briefly — while
scoopx still installs, resolves and launches inside that hidden console. The
exit code comes back through `WScript.Quit`.

Limits, all by design because the console is invisible:

- Anything written to it (progress, `--verbose`, `help`, `listbin`, `binpath`,
  `cache list`) is lost. Output-producing subcommands belong to `scoopx.bat`.
- A package that would ask which bin to run (`Read-Host` selection) asks into a
  hidden console and hangs; name the bin explicitly.
- It is VBScript: Windows 11 24H2 demotes `vbscript` to a Feature-on-Demand,
  and locked-down machines disable `.vbs` outright. The alternative, which
  needs a compiler but no script host, is a small `/SUBSYSTEM:WINDOWS` launcher
  that calls `CreateProcess("cmd.exe", "/c scoopx.bat ...", CREATE_NO_WINDOW)`.

---

## 4. Limitations

- Windows only; requires an existing Scoop installation.
- Packages whose *installer* writes outside `%SCOOP%` in ways other than
  shortcuts/env (registry keys, services, `%APPDATA%` files) are only partially
  isolated. Shortcuts, shell folders and persistent environment variables are
  covered; arbitrary registry writes are not.
- Global (`-g`) installs are not supported.
- `scoopx cache purge` (or a failed run of another package that removes a root)
  can delete files of a program started detached (`--async`) while it is still
  running;
  the running image itself is protected by Windows, its data files are not.
- `scoop install` runs in a child process, so a package that needs an
  interactive console prompt during install will stall.
- `scoopx upgrade` runs several installers at once when `--jobs` is above 1;
  two installers that use the same fixed temp path can collide. Use
  `--jobs 1` when that happens.
