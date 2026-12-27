@echo off
setlocal
where pwsh >nul 2>nul && set "PS_EXE=pwsh" || set "PS_EXE=powershell"
"%PS_EXE%" -NoProfile -ExecutionPolicy Bypass -Command "$c=[IO.File]::ReadAllText('%~f0');$m='__EMBEDDED_PS_START__';$i=$c.LastIndexOf($m);$nl=[char]10;$j=$c.IndexOf($nl,$i);$s=$c.Substring($j+1).TrimEnd();$p='%~f0';$d=Split-Path -Parent $p;$a='$PSCommandPath='''+$p+'''; $PSScriptRoot='''+$d+'''; $MyInvocation=[PSCustomObject]@{MyCommand=[PSCustomObject]@{Path='''+$p+'''}}; ';if($s -match '(?s)^\s*param\s*\('){$x=0;for($k=$s.IndexOf('(');$k -lt $s.Length;$k++){if($s[$k] -eq '('){$x++}elseif($s[$k] -eq ')'){$x--;if($x -eq 0){break}}};$s=$s.Substring(0,$k+1)+[char]10+$a+$s.Substring($k+1).TrimStart([char]13,[char]10)}else{$s=$a+$s};$sxG=[Environment]::GetCommandLineArgs();$sxK=[Array]::IndexOf($sxG,'-Command');$sxT=@($args);if($sxK -ge 0){$sxK+=2;$sxT=@();if($sxG.Count -gt $sxK){$sxT=@($sxG[$sxK..($sxG.Count-1)])}};&([ScriptBlock]::Create($s)) @sxT #" %*
exit /b %errorlevel%

#__EMBEDDED_PS_START__
<#
.SYNOPSIS
    npx-like command for scoop - install and run packages temporarily
.EXAMPLE
    scoopx jq --help
    scoopx mdcat@2.7.0 README.md
    scoopx --from 7zip 7zfm
    scoopx --from gh@2.7.0 gh --version
    scoopx shortcut 7zip
    scoopx listbin 7zip
    scoopx hasbin git
    scoopx hasbin --from 7zip 7zfm
    scoopx cache
    scoopx cache verify --fix
    scoopx cache purge 7zip
    scoopx upgrade
    scoopx upgrade 7zip --dry-run
#>

$ErrorActionPreference = 'Stop'
$SCRIPT_DIR = Split-Path -Parent $MyInvocation.MyCommand.Path
# The data root is %LOCALAPPDATA%\scoopx unless the environment or --data-dir
# says otherwise. It is read by the helpers below at call time, so the option
# parser can still reassign it before anything touches the cache.
$SCOOPX_DATA = if ($env:SCOOPX_DATA) { $env:SCOOPX_DATA } else { Join-Path $env:LOCALAPPDATA 'scoopx' }
$VERSION = '1.15.1'
$script:SCOOPX_LOCK_DEPTH = 0
$script:SCOOPX_LOCK_HELD = 0

# ============================================================================
# Helper functions (defined first)
# ============================================================================

function Get-CacheDirHash {
    # Cache key = first 16 hex chars of SHA256("package/version/arch").
    # The package name is lower-cased so `scoopx Aria2` and `scoopx aria2` map to
    # the same root instead of growing a duplicate one (Windows paths are
    # case-insensitive, the hash is not).
    param(
        [string]$Package,
        [string]$PackageVersion,
        [string]$Arch
    )
    $input = "$($Package.ToLowerInvariant())/$PackageVersion/$Arch"
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($input)
    $hex = [System.BitConverter]::ToString([System.Security.Cryptography.SHA256]::Create().ComputeHash($bytes)) -replace '-',''
    return $hex.Substring(0, 16)
}

function Resolve-ExistingCacheRoot {
    # Adopt an already-installed root for this package instead of creating a new
    # one. Needed because older keys were built from the package's on-disk
    # casing and because index.json may have drifted; a root on disk that really
    # holds the package is the source of truth. Returns $null when there is none
    # (or when several candidates disagree on the version).
    param(
        [string]$Package,
        [string]$Version,
        [string]$Arch
    )
    $hits = @(Find-CacheRootsForPackage -Package $Package)
    if ($hits.Count -eq 0) { return $null }
    $candidates = @()
    foreach ($key in $hits) {
        $root = Join-Path (Join-Path $SCOOPX_DATA 'cache') $key
        # The version comes from the root's `current` junction, not from the
        # first version directory: after an upgrade both versions exist and the
        # old one would otherwise be reported.
        $meta = Get-CacheRootMetadata -Root $root -Package $Package
        $ver = $meta.Version
        if ($Version -and $ver -and ($ver -ne $Version)) { continue }
        if ($Arch -and $Arch -ne 'unknown' -and $meta.Arch -and ($meta.Arch -ne $Arch)) { continue }
        $candidates += [PSCustomObject]@{ Key = $key; Root = $root; Version = $ver; Meta = $meta }
    }
    if ($candidates.Count -eq 0) { return $null }
    $picked = @($candidates | Sort-Object { if ($_.Meta.Installed) { [datetime]$_.Meta.Installed } else { [datetime]::MinValue } } -Descending)[0]
    return $picked.Key
}

function Resolve-CachedPackageRoot {
    # The cache root of an already-installed package, or $null. This is the only
    # lookup --cached-only permits: no lock, no index write, no install.
    param(
        [string]$Package,
        [string]$Version,
        [string]$Arch
    )
    if (-not $Package) { return $null }
    $key = Resolve-ExistingCacheRoot -Package $Package -Version $Version -Arch $Arch
    if (-not $key) { return $null }
    $root = Join-Path (Join-Path $SCOOPX_DATA 'cache') $key
    # A root that exists but holds no package is failed-install residue, not a
    # cache hit; nothing runnable comes out of it.
    if (-not (Test-PackageInstalled -PkgDir (Join-Path (Join-Path $root 'apps') $Package))) { return $null }
    return $root
}

function Show-Version {
    # `scoopx --version`. A consumer has to be able to tell what it is talking
    # to before it calls `cache export`; --version used to be treated as a
    # package name and handed to `scoop install`.
    Write-Output "scoopx $VERSION"
    if ($VERBOSE) {
        Write-Output "data:  $SCOOPX_DATA"
        Write-Output "cache: $(Join-Path $SCOOPX_DATA 'cache')"
        Write-Output "script: $SCRIPT_DIR"
    }
}

function Show-Help {
    param([string]$Command)

    if ($Command) {
        switch ($Command) {
            'install' {
                Write-Host "Usage: scoopx [--from] <package> <binary> [args...]"
                Write-Host "       scoopx --from <package> <shortcut>[.lnk] [args...] [--shortcut]"
                Write-Host "       scoopx <binary> [args...]"
                Write-Host ""
                Write-Host "Installs a package in an isolated environment, runs the specified"
                Write-Host "binary, then cleans up. Packages are cached by hash for fast re-use."
                Write-Host ""
                Write-Host "Options:"
                Write-Host "  --from          Package spec (name, url, path, with optional @version)"
                Write-Host "  --shortcut <n>  Run the package shortcut named <n> (the .lnk extension"
                Write-Host "                  is optional) instead of a binary"
                Write-Host "  --isolated      Don't reuse system scoop's apps/persist/cache"
                Write-Host "  --silent        Suppress output"
                Write-Host "  --async, --gui  Always start the program detached and"
                Write-Host "                  exit at once, even for a console program"
                Write-Host "  --wait          Never detach: wait for the program"
                Write-Host "  --keep          Keep cache dir after run"
                Write-Host "  --no-cache      Skip cache, force re-download"
                Write-Host "  --verbose       Verbose output"
                Write-Host ""
                Write-Host "When the package exposes exactly one bin it is run without asking."
                Write-Host "A name that matches a manifest shortcut is run as that shortcut"
                Write-Host "(the .lnk extension is optional), e.g. 'scoopx --from 7zip 7zfm'."
            }
            'upgrade' {
                Write-Host "Usage: scoopx upgrade [package...] [--jobs N] [--dry-run] [--clean]"
                Write-Host ""
                Write-Host "Moves cached packages to the version their bucket manifest now"
                Write-Host "names, by running Scoop's own 'scoop update <package>' inside the"
                Write-Host "cache root - download, unpack, current junction, shims and the"
                Write-Host "manifest-driven env are Scoop's, not a second implementation."
                Write-Host "Without a package every cached package is checked."
                Write-Host ""
                Write-Host "'upgrade' is a top-level verb, not a 'cache' action: it changes the"
                Write-Host "version a cache root holds and runs the install transaction (lock,"
                Write-Host "Start Menu/env isolation, journal), exactly like 'install' does."
                Write-Host ""
                Write-Host "  scoopx upgrade              Upgrade everything in the cache"
                Write-Host "  scoopx upgrade 7zip aria2   Upgrade just these"
                Write-Host "  scoopx upgrade --dry-run    Show what would be upgraded"
                Write-Host ""
                Write-Host "Only roots keyed by package/arch are upgraded. A root cached from a"
                Write-Host "pinned spec ('scoopx gh@2.7.0', 'gh@latest') was asked for that"
                Write-Host "version, so it is reported and left alone; cache it as plain 'gh'"
                Write-Host "to track the latest version."
                Write-Host ""
                Write-Host "Buckets are not refreshed: 'scoopx upgrade' sees the manifests your"
                Write-Host "Scoop currently has, so run 'scoop update' first if a package"
                Write-Host "reports itself current although the bucket has a newer manifest."
                Write-Host "Shortcuts the upgrade rewrites are kept in the root's shortcuts"
                Write-Host "store; 'scoopx links fix' relocates ones pointing at a version"
                Write-Host "directory Scoop removed."
                Write-Host ""
                Write-Host "Options:"
                Write-Host "  --jobs N, -j N  How many `scoop update` runs at once (default 4)."
                Write-Host "                  0 = one per CPU (capped at 8); 1 = one at a time, each"
                Write-Host "                  with its own Start Menu redirect and rollback"
                Write-Host "  --clean     Also delete the version each successful upgrade superseded."
                Write-Host "              Without it the old version stays in its root (Scoop leaves"
                Write-Host "              that removal to 'scoop cleanup'), so the cache keeps growing;"
                Write-Host "              'scoopx cache clean' removes it afterwards."
                Write-Host "  --dry-run   Show the plan, change nothing"
                Write-Host "  --silent    Suppress progress output"
                Write-Host "  --verbose   Show the decisions (manifest version, pinned, ...)"
                Write-Host ""
                Write-Host "Parallel upgrades run several `scoop update` processes at once. The"
                Write-Host "shell state is snapshotted once for the batch: the user's"
                Write-Host "environment and machine PATH are restored afterwards, and the"
                Write-Host "shortcuts the runs leave in the real menus are moved into the"
                Write-Host "store of the cache root they point at. The real 'Scoop Apps'"
                Write-Host "folder is never renamed by a parallel batch; only a failed worker"
                Write-Host "is retried once, one at a time, with the per-package isolation"
                Write-Host "(own redirect and rollback, as with --jobs 1)."
                Write-Host ""
                Write-Host "Exit codes: 0 = upgraded / already current, 1 = a package failed,"
                Write-Host "is not cached, or has no manifest in the buckets."
            }
            'shortcut' {
                Write-Host "Usage: scoopx shortcut <package> [shortcut[.lnk]] [args...]"
                Write-Host ""
                Write-Host "Lists the package's shortcuts and runs the chosen one. When a"
                Write-Host "shortcut name is given, it is run directly (the .lnk extension is"
                Write-Host "optional); a package with a single shortcut runs it without asking."
                Write-Host ""
                Write-Host "Matching: exact label (e.g. '7-Zip File Manager'), exact exe"
                Write-Host "('7zFM' / '7zFM.exe'), or a case-insensitive substring of either."
            }
            'binpath' {
                Write-Host "Usage: scoopx binpath <package> [bin] [--json]"
                Write-Host "       scoopx binpath --from <package> [bin] [--json]"
                Write-Host ""
                Write-Host "Prints the absolute path of a bin inside a package, installing it"
                Write-Host "into the cache first (cached runs are reused, nothing is executed)."
                Write-Host "That makes it usable from scripts and from a Start Menu or Desktop"
                Write-Host "shortcut that needs a real path:"
                Write-Host ""
                Write-Host "  `$scoopxBin = scoopx binpath 7zip 7zfm"
                Write-Host ""
                Write-Host "Matching, in order of preference:"
                Write-Host "  1. the manifest path    bin\XXX.exe  (also bin/XXX.exe, .\bin\XXX.exe,"
                Write-Host "                          current\bin\XXX.exe, or a pasted absolute path)"
                Write-Host "  2. the shim name        XXX          (stem of the target: bin\XXX.exe -> XXX)"
                Write-Host "  3. the file name        XXX.exe"
                Write-Host "A name that matches two bins ambiguously is rejected instead of guessed,"
                Write-Host "so 'bin\a\XXX.exe' and 'bin\b\XXX.exe' stay distinguishable."
                Write-Host "Omit <bin> when the package ships exactly one."
                Write-Host ""
                Write-Host "Options:"
                Write-Host "  --json      Print package/bin/path/args/cached as JSON"
                Write-Host ""
                Write-Host "Exit codes: 0 = printed a path, 1 = package/bin not found."
            }
            'links' {
                Write-Host "Usage: scoopx links [check|fix] [--dry-run] [--json] [--system]"
                Write-Host ""
                Write-Host "Audits the shortcuts scoopx owns and reports ones that are dead or"
                Write-Host "that point into another package's cache root."
                Write-Host ""
                Write-Host "  check       Report and exit 1 when something needs attention (default)"
                Write-Host "  fix         Rewrite the target to the package's own cache root; move"
                Write-Host "              links still living in the real Start Menu/Desktop into"
                Write-Host "              the scoopx store at %LOCALAPPDATA%\scoopx\shortcuts"
                Write-Host ""
                Write-Host "Statuses:"
                Write-Host "  ok          target exists and lives in the package's own cache root"
                Write-Host "  drift       target works but sits in another package's cache root"
                Write-Host "  relocate    target is gone, the same file was found elsewhere"
                Write-Host "  stray       link is visible in the real Start Menu/Desktop"
                Write-Host "  dead        target is gone and nothing can be relocated"
                Write-Host ""
                Write-Host "Options:"
                Write-Host "  --dry-run   With fix: show what would change, modify nothing"
                Write-Host "  --json      Machine-readable output (check)"
                Write-Host "  --system    Also scan the real Start Menu and Desktop"
                Write-Host ""
                Write-Host "Every fix is appended to %LOCALAPPDATA%\scoopx\links-fix.tsv."
            }
            'cache' {
                Write-Host "Usage: scoopx cache [list|clean|export|find|purge|verify] [package]"
                Write-Host ""
                Write-Host "Inspect and maintain the throwaway roots under"
                Write-Host "%LOCALAPPDATA%\scoopx\cache. Run scoopx help cache export,"
                Write-Host "scoopx help cache find, scoopx help cache list, scoopx help cache"
                Write-Host "clean, scoopx help cache purge or scoopx help cache verify for the"
                Write-Host "details of one action."
                Write-Host ""
                Write-Host "Everything here acts on the cache store (the roots and index.json),"
                Write-Host "not on a package's lifecycle: a package name is only a filter, which"
                Write-Host "is why purge and verify --fix live here even though they write."
                Write-Host "Upgrading a cached package is 'scoopx upgrade', a top-level verb"
                Write-Host "like install, because it replaces what the root holds."
                Write-Host ""
                Write-Host "Subcommands:"
                Write-Host "  list [pkg]  List cached packages (default), optionally filtered"
                Write-Host "  export      JSON inventory of what the cache can run (paths, args, env)"
                Write-Host "  find <name> Which cached package provides this bin/shim/shortcut"
                Write-Host "  clean       Remove the versions an upgrade superseded (scoop cleanup)"
                Write-Host "  purge       Remove all cached packages"
                Write-Host "  purge <pkg> Remove a specific package from cache"
                Write-Host "  verify      Diff the cache roots on disk against index.json"
                Write-Host ""
                Write-Host "Options:"
                Write-Host "  --fix       With verify: remove broken roots, re-index usable ones"
                Write-Host "  --dry-run   With clean: show what would be removed, delete nothing"
                Write-Host "  --json      Machine-readable output (list, find, export)"
                Write-Host "  --compress  Single-line JSON (export)"
                Write-Host "  --no-size   Skip the recursive size walk (list)"
                Write-Host "  --size      Include per-root size (export; off by default)"
            }
            'clean' {
                Write-Host "Usage: scoopx cache clean [package...] [--dry-run]"
                Write-Host ""
                Write-Host "Removes the version directories a previous upgrade superseded - what"
                Write-Host "'scoop cleanup' does for your real Scoop. The cache root stays; the"
                Write-Host "package inside it keeps only its current version. Without a package"
                Write-Host "every root is considered, and a package name only filters."
                Write-Host ""
                Write-Host "Why this exists: 'scoop update' keeps the version it replaces and"
                Write-Host "leaves the removal to 'scoop cleanup', which scoopx never ran - so"
                Write-Host "every upgraded package kept paying for its previous version."
                Write-Host ""
                Write-Host "Both Scoop layouts are understood: `current` as a junction to the"
                Write-Host "version directory, and the reverse-junction layout these roots use"
                Write-Host "(the version name links to `current`). Only directories are"
                Write-Host "removed; links are unlinked, and no junction is ever followed."
                Write-Host ""
                Write-Host "The download cache is never touched: `scoop cleanup -k` would delete"
                Write-Host "from the real Scoop's cache, which scoopx leaves alone by design."
                Write-Host ""
                Write-Host "Options:"
                Write-Host "  --dry-run   List what would be removed and how much it frees"
                Write-Host ""
                Write-Host "Exit codes: 0 = cleaned (or nothing to clean), 1 = nothing matched"
                Write-Host "the given package name."
            }
            'export' {
                Write-Host "Usage: scoopx cache export [filter] [--json] [--size] [--compress]"
                Write-Host ""
                Write-Host "Prints one JSON document describing everything the cache can run,"
                Write-Host "for consumers that are not scoopx (a launcher that indexes the"
                Write-Host "cache, a script that builds shortcuts):"
                Write-Host ""
                Write-Host "  entries[]  one row per cache root:"
                Write-Host "    key, package, version, arch, bucket, installed, path, app_dir"
                Write-Host "    status       cached | unindexed | incomplete | no-entry-point"
                Write-Host "    description  from the cached manifest"
                Write-Host "    bins[]       label, exe, path (absolute), args, exists"
                Write-Host "    shortcuts[]  label, exe, path, lnk, exists"
                Write-Host "    shims[]      label, path, target, exists"
                Write-Host "    entry_points[]  deduplicated union of the three: label, kind,"
                Write-Host "                    path, args"
                Write-Host "    env_add_path[]  absolute directories the package wants on PATH"
                Write-Host "    env_set         variables with $dir/$version/$persist_dir expanded"
                Write-Host ""
                Write-Host "Read-only and offline: no lock, no install, no index write. The"
                Write-Host "manifest is read from the cache root first, so a broken buckets"
                Write-Host "junction does not empty the list. Size is opt-in (--size) because"
                Write-Host "measuring roots walks the whole cache."
                Write-Host ""
                Write-Host "Options:"
                Write-Host "  --json      Accepted for symmetry; export always emits JSON"
                Write-Host "  --size      Add a per-root 'size' in bytes"
                Write-Host "  --compress  Emit a single line"
                Write-Host ""
                Write-Host "Exit codes: 0 = exported (possibly empty), 1 = cache unreadable."
            }
            'find' {
                Write-Host "Usage: scoopx cache find <name> [--json]"
                Write-Host ""
                Write-Host "Reverse lookup: which cached package provides this name? Matches a"
                Write-Host "bin label, a shim, a shortcut label, or an exe file name with or"
                Write-Host "without '.exe'. This is what makes 'scoopx --cached-only <name>'"
                Write-Host "work without knowing the package:"
                Write-Host ""
                Write-Host "  scoopx cache find aria2c"
                Write-Host "  scoopx --cached-only aria2c --version"
                Write-Host ""
                Write-Host "Options:"
                Write-Host "  --json      Print matches as JSON"
                Write-Host ""
                Write-Host "Exit codes: 0 = found, 1 = not in the cache."
            }
            'list' {
                Write-Host "Usage: scoopx cache [list] [filter] [--json]"
                Write-Host ""
                Write-Host "Lists the roots found in %LOCALAPPDATA%\scoopx\cache. This is the"
                Write-Host "same view scoopx cache prints; <filter> matches the package"
                Write-Host "name, the version or the cache key."
                Write-Host ""
                Write-Host "Columns: PACKAGE VERSION ARCH SIZE STATUS CACHED KEY."
                Write-Host ""
                Write-Host "Statuses:"
                Write-Host "  cached      usable root, recorded in index.json"
                Write-Host "  unindexed   usable root that index.json does not know about"
                Write-Host "  incomplete  residue (empty current / no files); the next run"
                Write-Host "              reinstalls over it"
                Write-Host "  missing     index entry whose directory is gone"
                Write-Host ""
                Write-Host "Options:"
                Write-Host "  --json      Print the same rows as JSON"
                Write-Host ""
                Write-Host "Exit codes: 0 = listed, 1 = the filter matched nothing."
            }
            'purge' {
                Write-Host "Usage: scoopx cache purge [package]"
                Write-Host ""
                Write-Host "Deletes cache roots. Without a package every root is removed."
                Write-Host "With one, the package is matched case-insensitively in"
                Write-Host "index.json AND in the roots on disk, so residue from a failed"
                Write-Host "install - which the index never recorded - is removable too."
                Write-Host ""
                Write-Host "Each root's junctions into the real Scoop (persist\, cache\ and"
                Write-Host "the reused dependencies in apps\) are unlinked before the root is"
                Write-Host "deleted, so a purge can never delete the real installation."
                Write-Host ""
                Write-Host "There is no cache <package> shorthand: a bare package name used"
                Write-Host "to mean purge, so scoopx cache 7zip deleted a root silently."
                Write-Host ""
                Write-Host "Exit codes: 0 = removed, 1 = package not found in cache."
            }
            'verify' {
                Write-Host "Usage: scoopx cache verify [--fix]"
                Write-Host ""
                Write-Host "Diffs the cache roots on disk against index.json. The disk is the"
                Write-Host "source of truth; the index is derived metadata that is rebuilt from"
                Write-Host "it whenever the two disagree."
                Write-Host ""
                Write-Host "Rows:"
                Write-Host "  OK      root and index agree"
                Write-Host "  ADOPT   the index disagrees (root unindexed, or a different"
                Write-Host "          package/version/arch); the line shows what the index claims"
                Write-Host "  FAIL    root gone, package incomplete, broken junction, or a reused"
                Write-Host "          dependency whose target was uninstalled"
                Write-Host "  DUPE    two roots for the same package+version"
                Write-Host ""
                Write-Host "A missing manifest is only a note (bins still resolve by file name),"
                Write-Host "never a reason to delete a working root."
                Write-Host ""
                Write-Host "Options:"
                Write-Host "  --fix   Remove FAIL and DUPE roots, and rewrite index.json from the"
                Write-Host "          disk for every ADOPT root"
                Write-Host ""
                Write-Host "Exit codes: 0 = nothing to do, 1 = something needs fixing."
            }
            'hasbin' {
                Write-Host "Usage: scoopx hasbin [--from <package>] [binary]"
                Write-Host ""
                Write-Host "Checks whether a binary exists. Prints the result unless"
                Write-Host "--silent/-q is given; always signals via exit code."
                Write-Host ""
                Write-Host "Without --from:  Searches the system PATH."
                Write-Host "With --from:     Checks the package manifest for the binary"
                Write-Host "                 (no installation performed). Omit <binary>"
                Write-Host "                 to just test that the package exists."
                Write-Host ""
                Write-Host "Exit codes:"
                Write-Host "  0   Found"
                Write-Host "  1   Not found / package missing"
            }
            'listbin' {
                Write-Host "Usage: scoopx listbin <package>"
                Write-Host "       scoopx listbin --from <package>"
                Write-Host ""
                Write-Host "Prints the bin entries of a package's manifest as"
                Write-Host "<label>  (<exe>)[ args], one per line. Nothing is installed:"
                Write-Host "the manifest is read from your buckets only."
                Write-Host ""
                Write-Host "Exit codes: 0 = listed, 1 = package not found in the buckets."
            }
            'repair' {
                Write-Host "Usage: scoopx repair [--json]"
                Write-Host ""
                Write-Host "Puts back the real start-menu folder if a run that was killed"
                Write-Host "did not get to it: 'Scoop Apps' is moved aside during an"
                Write-Host "install so Scoop's shortcuts land in the cache instead of the"
                Write-Host "real menus, and a crash in that window leaves it renamed."
                Write-Host ""
                Write-Host "Every install repairs this before it starts, so this command is"
                Write-Host "only needed when the Start Menu lost its Scoop entries and no"
                Write-Host "install has run since. It never deletes a folder: anything in"
                Write-Host "the way is renamed aside and reported."
                Write-Host ""
                Write-Host "Options:"
                Write-Host "  --json      Machine-readable result"
                Write-Host ""
                Write-Host "Exit codes: 0 = intact or repaired, 1 = still missing/redirected."
            }
            'help' {
                Write-Host "Usage: scoopx help [command]"
                Write-Host "       scoopx <command> --help"
                Write-Host ""
                Write-Host "Prints the top-level help, or the help of one command:"
                Write-Host ""
                Write-Host "  install     the default action (install a package and run it)"
                Write-Host "  shortcut    run a manifest shortcut"
                Write-Host "  binpath     print the absolute path of a bin"
                Write-Host "  links       audit/fix the shortcuts scoopx owns"
                Write-Host "  repair      put back a Start Menu folder left renamed by a crash"
                Write-Host "  listbin     print a package's bin entries (no install)"
                Write-Host "  hasbin      test whether a binary/package exists"
                Write-Host "  cache       list/export/find/purge/verify the cache"
                Write-Host "  cache list | cache export | cache find | cache purge | cache verify"
                Write-Host "              the individual cache actions"
                Write-Host "  upgrade     upgrade cached packages (all when none is named)"
                Write-Host "  help        this text"
                Write-Host ""
                Write-Host "--help documents a scoopx command only where scoopx owns the"
                Write-Host "argument. After a package name it belongs to the program being"
                Write-Host "run: scoopx jq --help runs jq's --help."
            }
            default { Write-Host "Unknown command: $Command" }
        }
        return
    }

    Write-Host "Usage: scoopx <binary> [args...]"
    Write-Host "       scoopx --from <package> <binary|shortcut>[.lnk] [args...]"
    Write-Host "       scoopx shortcut <package> [shortcut[.lnk]] [args...]"
    Write-Host "       scoopx binpath <package> [bin] [--json]"
    Write-Host "       scoopx links [check|fix] [--dry-run] [--json] [--system]"
    Write-Host "       scoopx repair [--json]"
    Write-Host "       scoopx listbin <package>"
    Write-Host "       scoopx hasbin [--from <package>] [binary]"
    Write-Host "       scoopx cache [list|export|find|purge|verify] [package]"
    Write-Host "       scoopx cache export [--json] [--size]"
    Write-Host "       scoopx upgrade [package...] [--jobs N] [--dry-run]"
    Write-Host ""
    Write-Host "Commands:"
    Write-Host "  <bin> [args...]               Run bin (system or package)"
    Write-Host "  --from <pkg> <bin> [args...]  Install and run from package"
    Write-Host "  --from <pkg> <sc>[.lnk]       Install and run a shortcut (see below)"
    Write-Host "  --shortcut <sc>[.lnk]         Force shortcut resolution"
    Write-Host "  shortcut <pkg> [sc[.lnk]]      List shortcuts / run the named one"
    Write-Host "  binpath <pkg> [bin] [--json]   Print the absolute path of a bin"
    Write-Host "  links [check|fix]             Audit/fix scoopx shortcut links"
    Write-Host "  repair                        Put back a Start Menu 'Scoop Apps' folder"
    Write-Host "                                left renamed by an interrupted run"
    Write-Host "  listbin <pkg>                  List bin entries from manifest"
    Write-Host "  hasbin [--from <pkg>] <bin>    Check if binary exists (exit code only)"
    Write-Host "  cache [list] [pkg]            List cached packages (default view, --json)"
    Write-Host "  cache export [pkg]            JSON inventory: every bin/shortcut/shim with"
    Write-Host "                                its absolute path, args and environment"
    Write-Host "  cache find <name>             Which cached package provides this bin"
    Write-Host "  cache purge                   Remove all cached packages"
    Write-Host "  cache purge <pkg>             Remove specific package from cache (index or disk)"
    Write-Host "  cache verify [--fix]          Diff the roots on disk against index.json;"
    Write-Host "                                --fix removes broken roots and re-indexes usable ones"
    Write-Host "  cache clean [pkg...]          Remove the versions an upgrade superseded"
    Write-Host "                                (--dry-run shows what would go)"
    Write-Host "  upgrade [pkg...]              Upgrade cached packages in place (all when omitted)"
    Write-Host "                                --jobs N sets how many run at once (default 4)"
    Write-Host "                                --clean also removes the superseded versions"
    Write-Host "  help [command]                Help for a command, or for one cache action"
    Write-Host "                                (e.g. 'scoopx help cache verify')"
    Write-Host ""
    Write-Host "Commands are grouped by what they act on, not by whether they write:"
    Write-Host "  a package / one run   install (default), upgrade, shortcut, binpath,"
    Write-Host "                        listbin, hasbin"
    Write-Host "  the cache store       cache list|clean|export|find|purge|verify (a package"
    Write-Host "                        name there is only a filter)"
    Write-Host "  the shell's menus     links, repair"
    Write-Host "  metadata              help, --version"
    Write-Host "That is why 'upgrade' is top-level (it replaces the version a root"
    Write-Host "holds and runs the install transaction) while 'purge' is a 'cache'"
    Write-Host "action (it deletes roots, and a package name only narrows which)."
    Write-Host ""
    Write-Host "Package Formats (--from):"
    Write-Host "  <package>                    Package name (uses cached version if available)"
    Write-Host "  <package@version>            Specific version (e.g. gh@2.7.0)"
    Write-Host "  <package@latest>             Latest version (same as no version)"
    Write-Host "  <url>                        Manifest URL"
    Write-Host "  <path\to\app.json>           Local manifest"
    Write-Host ""
    Write-Host "Bins (--from, binpath, hasbin) may be named as they appear in the manifest:"
    Write-Host "  bin\XXX.exe   bin/XXX.exe   .\bin\XXX.exe   current\bin\XXX.exe"
    Write-Host "or by the flat shim name scoop derives from it:   XXX   or   XXX.exe"
    Write-Host ""
    Write-Host "Only the first word on the line is the program. 'scoopx <pkg> <bin> ...' is"
    Write-Host "not --from: <bin> is passed to <pkg> as an argument. Use 'scoopx <bin> ...'"
    Write-Host "or 'scoopx --from <pkg> <bin> ...'."
    Write-Host ""
    Write-Host "Shortcuts (--from):"
    Write-Host "  <name> matches a manifest shortcut label ('7-Zip File Manager'),"
    Write-Host "  its exe ('7zFM' or '7zFM.exe'), or a substring of either. A trailing"
    Write-Host "  '.lnk' is ignored, so both of these run the same shortcut:"
    Write-Host "    scoopx --from 7zip '7-Zip File Manager'"
    Write-Host "    scoopx --from 7zip '7-Zip File Manager.lnk'"
    Write-Host "  Bins are still preferred when the name matches a bin exactly."
    Write-Host ""
    Write-Host "Scoop Options:"
    Write-Host "  --deps <mode>          Dependency handling: real (default), none, scoopx"
    Write-Host "                           real   = reuse deps already installed in your Scoop"
    Write-Host "                           scoopx = also reuse deps from other scoopx cache roots"
    Write-Host "                           none   = install a private copy (default with --isolated)"
    Write-Host "  -i, --independent      Don't let scoop install dependencies at all"
    Write-Host "  -k, --no-cache         Don't use download cache"
    Write-Host "  -s, --skip-hash-check  Skip hash validation"
    Write-Host "  -u, --no-update-scoop  Don't update Scoop before install"
    Write-Host "  -a, --arch <arch>      Use specified architecture"
    Write-Host "  --isolated             Don't reuse system scoop's apps/persist/cache"
    Write-Host "                         (implies --deps none unless --deps is given)"
    Write-Host "  --silent               Suppress output"
    Write-Host "  --keep                 Keep cache dir after run"
    Write-Host "  --verbose              Verbose output"
    Write-Host "  --async, --gui         Always start the program detached and exit at once,"
    Write-Host "                         even when it is a console program (its output"
    Write-Host "                         is then lost). Without either flag the PE subsystem"
    Write-Host "                         decides: a GUI program is detached and the console"
    Write-Host "                         closes with scoopx, a console program is waited for."
    Write-Host "                         A console wrapper with a GUI sibling (mpv's"
    Write-Host "                         'mpv.com' next to 'mpv.exe') counts as GUI when it"
    Write-Host "                         is given a file/bare name to open, so the console"
    Write-Host "                         closes while the player runs; '--wait' or a pipe"
    Write-Host "                         keeps its console output."
    Write-Host "  --wait                 Never detach: wait for the program whatever it is"
    Write-Host "  --cached-only          Use the cache or fail; never install or download."
    Write-Host "                         A bin name is also resolved inside the cache, so"
    Write-Host "                         'scoopx --cached-only aria2c' runs without --from."
    Write-Host "  --version, -V          Print the scoopx version and exit"
    Write-Host "  --data-dir <path>      Use another data root (default %LOCALAPPDATA%\scoopx,"
    Write-Host "                         or $env:SCOOPX_DATA)"
    Write-Host "  --no-size              Cache list: skip the recursive size walk"
    Write-Host "  --size                 Cache export: include a per-root size"
    Write-Host "  --compress             Cache export: single-line JSON"
    Write-Host "  --jobs N, -j N         Upgrade: how many scoop update runs at once (default 4,"
    Write-Host "                         0 = one per CPU, 1 = one at a time)"
    Write-Host ""
    Write-Host "Help:"
    Write-Host "  scoopx help <command>        Document a command: install, upgrade, shortcut,"
    Write-Host "                               binpath, links, listbin, hasbin, cache, repair, help"
    Write-Host "  scoopx <command> --help      The same, asked from the command itself"
    Write-Host "  scoopx help cache <action>   Document cache list, export, find, purge or verify"
    Write-Host ""
    Write-Host "  --help follows the argument it belongs to: after a subcommand it"
    Write-Host "  documents that subcommand, after a package name it is handed to the"
    Write-Host "  program being run (scoopx jq --help runs jq's own --help)."
}

function Get-PackageSpec {
    param([string]$Spec)
    $result = @{ Name = $null; Version = $null; IsUrl = $false; IsPath = $false; Bucket = $null }

    if ($Spec -match '^https?://') {
        $result.IsUrl = $true
        if ($Spec -match '^(.+)@(.+)$') { $result.Name = $Matches[1]; $result.Version = $Matches[2] }
        else { $result.Name = $Spec }
        return $result
    }

    # Handle bucket/pkgname format (e.g., main/7zip, extras/vscode)
    if ($Spec -match '^([^/]+)/([^@/]+)(?:@(.+))?$') {
        $result.Name = $Matches[2]
        $result.Bucket = $Matches[1]
        $v = $Matches[3]
        if ($v -and $v -ne 'latest') { $result.Version = $v }
        return $result
    }

    if ($Spec -match '[\\/]' -or $Spec -match '^[A-Za-z]:') {
        $result.IsPath = $true
        if ($Spec -match '^(.+)@(.+)$') { $result.Name = $Matches[1]; $result.Version = $Matches[2] }
        else { $result.Name = $Spec }
        return $result
    }

    if ($Spec -match '^(.+)@(.+)$') {
        $result.Name = $Matches[1]
        $v = $Matches[2]
        if ($v -ne 'latest') { $result.Version = $v }
    }
    else { $result.Name = $Spec }
    return $result
}

function Detect-Arch {
    param($Manifest)
    if (-not $Manifest) {
        if ([Environment]::Is64BitOperatingSystem) { return '64bit' } else { return '32bit' }
    }

    if ($Manifest.architecture -is [string]) { return $Manifest.architecture }
    if ($Manifest.arch -is [string]) { return $Manifest.arch }

    $archObj = $null
    if ($Manifest.architecture -and $Manifest.architecture -isnot [string]) { $archObj = $Manifest.architecture }
    elseif ($Manifest.arch -and $Manifest.arch -isnot [string]) { $archObj = $Manifest.arch }

    if ($archObj -and $archObj.PSObject.Properties.Count -gt 0) {
        $is64 = [Environment]::Is64BitOperatingSystem
        if ($is64 -and $archObj.'64bit') { return '64bit' }
        elseif (-not $is64 -and $archObj.'32bit') { return '32bit' }
        else { return $archObj.PSObject.Properties[0].Name }
    }

    if ([Environment]::Is64BitOperatingSystem) { return '64bit' } else { return '32bit' }
}

function Get-PathLeafParts {
    # Manifest strings and user input may use either separator ('bin\XXX.exe'
    # or 'bin/XXX.exe'), and outside Windows [IO.Path] does not treat '\' as a
    # directory separator at all. Derive the leaf and stem by hand so both
    # forms behave the same everywhere.
    param([string]$Path)
    if (-not $Path) { return [PSCustomObject]@{ Leaf = $null; Stem = $null } }
    $p = $Path.Trim().Trim('"') -replace '/', '\'
    $leaf = ($p -split '\\')[-1]
    $dot = $leaf.LastIndexOf('.')
    $stem = if ($dot -gt 0) { $leaf.Substring(0, $dot) } else { $leaf }
    return [PSCustomObject]@{ Leaf = $leaf; Stem = $stem }
}

function Get-BinNameInfo {
    # Normalise how a bin is named so that a manifest path, the flat shim name
    # and a pasted absolute path all compare equal:
    #   bin\XXX.exe   bin/XXX.exe   .\bin\XXX.exe   current\bin\XXX.exe
    #   XXX.exe       XXX          C:\...\apps\pkg\current\bin\XXX.exe
    param([string]$Name)
    $n = $Name
    if (-not $n) { return $null }
    $n = $n.Trim().Trim('"')
    $n = $n -replace '/', '\'
    $n = $n -replace '\\+', '\'
    # A path pasted from 'scoopx binpath' points inside a cache root: keep only
    # the package-relative tail (everything after ...\current\).
    $m = [regex]::Match($n, '^(?i).*\\apps\\([^\\]+)\\current\\(.+)$')
    if ($m.Success) { $n = $m.Groups[2].Value }
    $n = $n -replace '^(?i)current\\', ''
    while ($n.StartsWith('.\')) { $n = $n.Substring(2) }
    $n = $n -replace '(^|\\)\\.(\\|$)', '$1'
    $n = $n.TrimStart('\')
    $n = $n.TrimEnd('\')
    $parts = Get-PathLeafParts -Path $n
    return [PSCustomObject]@{
        Full = $n
        Leaf = $parts.Leaf
        Stem = $parts.Stem
        HasDir = $n.Contains('\')
    }
}

function Get-BinShimNames {
    # Scoop names its shims after the *stem* of the manifest target
    # (lib/install.ps1: shim_def -> strip_ext(fname $target)), so 'bin\XXX.exe'
    # and 'bin\XXX.cmd' both produce a flat 'XXX' shim. Callers append the
    # shim extensions themselves.
    param([string]$BinName)
    $info = Get-BinNameInfo -Name $BinName
    if (-not $info -or -not $info.Stem) { return @() }
    if ($info.Stem.Contains('\')) { return @() }
    return @($info.Stem)
}

function Get-ManifestBins {
    # Parse the manifest's bin entries the same way scoop does (scoop's shim_def):
    # each entry is a path string, or an array of [target, shim_name, args].
    param($Manifest)
    $bins = @()
    if (-not $Manifest -or -not $Manifest.bin) { return $bins }
    foreach ($b in @($Manifest.bin)) {
        $target = $null; $shimName = $null; $binArgs = @()
        if ($b -is [string]) {
            $target = $b
        } else {
            $target = $b[0]
            if ($b.Length -ge 2 -and $b[1]) { $shimName = $b[1] }
            if ($b.Length -ge 3 -and $b[2]) { $binArgs = @($b[2]) }
        }
        if (-not $target) { continue }
        $label = if ($shimName) { $shimName } else { (Get-PathLeafParts -Path $target).Stem }
        $bins += [PSCustomObject]@{ Exe = $target; Label = $label; Args = $binArgs }
    }
    return $bins
}

function Test-PackageInstalled {
    # True when the package directory really contains the app: a `current` link
    # that resolves to something non-empty, or a version directory with files.
    # An empty `current` left behind by a failed install must NOT count, or the
    # next run sees a cache hit and dies with "Not found: <exe>" instead of
    # reinstalling (that was the `scoopx XXX` -> `cache purge XXX` mismatch).
    param([string]$PkgDir)
    if (-not $PkgDir -or -not (Test-Path -LiteralPath $PkgDir)) { return $false }
    $current = Join-Path $PkgDir 'current'
    if (Test-Path -LiteralPath $current) {
        return [bool]@(Get-ChildItem -LiteralPath $current -Force -ErrorAction SilentlyContinue).Count
    }
    $verDir = Get-ChildItem -LiteralPath $PkgDir -Directory -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -ne 'current' } | Select-Object -First 1
    if (-not $verDir) { return $false }
    return [bool]@(Get-ChildItem -LiteralPath $verDir.FullName -Force -ErrorAction SilentlyContinue).Count
}

function Get-RealScoopRoot {
    # Path of the user's real Scoop installation (the one with shims\scoop.cmd).
    if ($env:SCOOP -and (Test-Path (Join-Path $env:SCOOP 'shims\scoop.cmd'))) { return $env:SCOOP }
    $userScoop = Join-Path $env:USERPROFILE 'scoop'
    if (Test-Path (Join-Path $userScoop 'shims\scoop.cmd')) { return $userScoop }
    return $null
}

function Resolve-RealScoopApp {
    # The real Scoop apps directory for a package, with the on-disk casing
    # restored (apps\7zip vs apps\7Zip on a case-insensitive volume). Returns
    # $null when the package is not installed in the real Scoop.
    param(
        [string]$Package,
        [string]$ScoopRoot
    )
    if (-not $Package -or -not $ScoopRoot) { return $null }
    $appsDir = Join-Path $ScoopRoot 'apps'
    if (-not (Test-Path $appsDir)) { return $null }
    $hit = Get-ChildItem $appsDir -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -ieq $Package } | Select-Object -First 1
    if (-not $hit) { return $null }
    if (-not (Test-PackageInstalled -PkgDir $hit.FullName)) { return $null }
    return $hit.FullName
}

function Get-ScoopDependencyNames {
    # Resolve a package's dependency list (nested deps plus Scoop's install
    # helpers) by asking Scoop itself, so the answer matches what
    # `scoop install` would do. Returns plain package names, the package itself
    # excluded. An empty list means "no dependencies" or "could not resolve".
    param(
        [string]$PkgSpec,
        [string]$PackageName,
        [string]$ScoopRoot,
        [string]$RealRoot
    )
    $names = @()
    $shell = Get-ShellExe
    if (-not $shell) { return $names }

    # Ask Scoop from a root where nothing is installed yet, so its answer
    # includes the helpers and deps it would really install. (`scoop depends`
    # run from the real root hides helpers that are already present.)
    # Scoop warns about missing shims/buckets on stderr and this script runs with
    # $ErrorActionPreference = 'Stop', so use a child process with redirected
    # files instead of capturing a native command pipe.
    $origScoop = $env:SCOOP
    if ($ScoopRoot) {
        $env:SCOOP = $ScoopRoot
        foreach ($sub in @('apps', 'shims', 'buckets', 'persist', 'cache')) {
            $d = Join-Path $ScoopRoot $sub
            if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force -ErrorAction SilentlyContinue | Out-Null }
        }
        # A fresh root has no buckets: junction the real ones so manifests resolve.
        $bucketsDir = Join-Path $ScoopRoot 'buckets'
        $hasBucket = Get-ChildItem $bucketsDir -Directory -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $hasBucket -and $RealRoot) {
            $realBuckets = Join-Path $RealRoot 'buckets'
            if (Test-Path $realBuckets) {
                Get-ChildItem $realBuckets -Directory -ErrorAction SilentlyContinue | ForEach-Object {
                    $t = Join-Path $bucketsDir $_.Name
                    if (-not (Test-Path $t)) {
                        New-Item -ItemType Junction -Path $t -Target $_.FullName -Force -ErrorAction SilentlyContinue | Out-Null
                    }
                }
            }
        }
    }

    $tmp = Join-Path $env:TEMP "scoopx_dep_$([guid]::NewGuid().ToString('N').Substring(0,8)).txt"
    $raw = @()
    try {
        $quoted = $PkgSpec -replace "'", "''"
        $proc = Start-Process -FilePath $shell -ArgumentList @('-NoProfile', '-Command', "scoop depends '$quoted'") `
            -NoNewWindow -Wait -RedirectStandardOutput $tmp -RedirectStandardError "$tmp.err" -PassThru
        if (Test-Path $tmp) { $raw = @(Get-Content $tmp) }
    } catch {
        $raw = @()
    } finally {
        $env:SCOOP = $origScoop
        Remove-Item $tmp, "$tmp.err" -Force -ErrorAction SilentlyContinue
    }

    foreach ($line in @($raw)) {
        $text = [string]$line
        # Scoop colourises the table; strip ANSI escapes before parsing.
        $text = [regex]::Replace($text, ([string][char]27 + '\[[0-9;]*m'), '').Trim()
        if (-not $text) { continue }
        if ($text -match '^-+\s*-+$') { continue }
        # Columns are 'Source Name': a bucket (or url) then the app name.
        $m = [regex]::Match($text, '^(\S+)\s+(\S+)$')
        if (-not $m.Success) { continue }
        $source = $m.Groups[1].Value
        $name = $m.Groups[2].Value
        if ($source -eq 'Source' -and $name -eq 'Name') { continue }
        $leaf = ($name -split '[\\/]')[-1]
        if (-not $leaf) { continue }
        if ($PackageName -and ($leaf -ieq $PackageName)) { continue }
        if ($names -notcontains $leaf) { $names += $leaf }
    }
    return $names
}

function Find-InstalledDependency {
    # Locate an already-installed copy of a dependency for --deps reuse.
    # 'real'   : the user's real Scoop apps directory
    # 'scoopx' : the real Scoop first, then any other scoopx cache root
    # Returns the app directory or $null.
    param(
        [string]$Package,
        [string]$Mode,
        [string]$ScoopRoot,
        [string]$CacheDir
    )
    if (-not $Package) { return $null }

    $real = Resolve-RealScoopApp -Package $Package -ScoopRoot $ScoopRoot
    if ($real) { return $real }
    if ($Mode -ne 'scoopx') { return $null }

    # Look for the package in the other scoopx cache roots.
    $cacheRoot = Join-Path $SCOOPX_DATA 'cache'
    if (-not (Test-Path $cacheRoot)) { return $null }
    foreach ($root in (Get-ChildItem $cacheRoot -Directory -ErrorAction SilentlyContinue)) {
        if ($CacheDir -and ($root.FullName -ieq $CacheDir)) { continue }
        $candidate = Join-Path (Join-Path $root.FullName 'apps') $Package
        if (-not (Test-Path $candidate)) {
            $hit = Get-ChildItem (Join-Path $root.FullName 'apps') -Directory -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -ieq $Package } | Select-Object -First 1
            if (-not $hit) { continue }
            $candidate = $hit.FullName
        }
        if (Test-PackageInstalled -PkgDir $candidate) { return $candidate }
    }
    return $null
}

function Add-ReusedDependencies {
    # Pre-place the package's dependencies in <cache>\apps as junctions to an
    # already-installed copy. Scoop treats a package that is present in its
    # apps directory as installed, so it then skips those dependencies
    # (prune_installed) instead of unpacking its own duplicate copy.
    # The junctions stay in place afterwards: the app may need the dependency
    # at run time (DLLs) and scoopx's env_add replay points at those paths.
    # Returns the list of linked dependency names.
    param(
        [string]$CacheDir,
        [string]$PkgSpec,
        [string]$PackageName,
        [string]$Mode,
        [string]$ScoopRoot
    )
    $linked = @()
    if ($Mode -eq 'none') { return $linked }

    $appsDir = Join-Path $CacheDir 'apps'
    $deps = Get-ScoopDependencyNames -PkgSpec $PkgSpec -PackageName $PackageName -ScoopRoot $CacheDir -RealRoot $ScoopRoot
    if ($deps.Count -eq 0) {
        if ($VERBOSE) { Write-Host "[verbose] $PackageName needs no dependencies" }
        return $linked
    }

    foreach ($dep in $deps) {
        $target = Find-InstalledDependency -Package $dep -Mode $Mode -ScoopRoot $ScoopRoot -CacheDir $CacheDir
        if (-not $target) {
            if ($VERBOSE) { Write-Host "[verbose] Dependency '$dep' is not installed anywhere; letting scoop install it" }
            continue
        }
        $leaf = Split-Path -Leaf $target
        $linkPath = Join-Path $appsDir $leaf
        if (Test-Path $linkPath) {
            $linked += $leaf
            continue
        }
        try {
            New-Item -ItemType Junction -Path $linkPath -Target $target -Force -ErrorAction Stop | Out-Null
            $linked += $leaf
            if ($VERBOSE) { Write-Host "[verbose] Reused dependency $leaf -> $target" }
        } catch {
            if ($VERBOSE) { Write-Host "[verbose] Could not link dependency $dep : $($_.Exception.Message)" -ForegroundColor Yellow }
        }
    }
    return $linked
}

function Get-PackageBinaryCandidates {
    # Paths checked when running a manifest bin/shortcut entry.
    param(
        [string]$AppDir,
        [string]$CacheDir,
        [string]$ExePath,
        [string]$Label
    )
    $candidates = @()
    if ($ExePath) { $candidates += Join-Path (Join-Path $AppDir 'current') $ExePath }
    $shimNames = @()
    if ($Label) { $shimNames += $Label }
    if ($ExePath) { $shimNames += Get-BinShimNames -BinName $ExePath }
    $shimNames = @($shimNames | Where-Object { $_ } | Select-Object -Unique)
    foreach ($name in $shimNames) {
        $stem = (Get-BinNameInfo -Name $name).Stem
        if (-not $stem) { continue }
        foreach ($ext in @('.exe', '.cmd', '.ps1')) {
            $candidates += Join-Path (Join-Path $CacheDir 'shims') "$stem$ext"
        }
    }
    return $candidates
}

function Resolve-PackageBinary {
    # Resolve an executable the way scoop does: the manifest path under current\,
    # then scoop's shims (scoop creates .exe/.cmd/.ps1 shims, never just .cmd),
    # then a search for the file name under current\. Returns the path or $null.
    param(
        [string]$AppDir,
        [string]$CacheDir,
        [string]$ExePath,
        [string]$Label
    )
    $hit = Get-PackageBinaryCandidates -AppDir $AppDir -CacheDir $CacheDir -ExePath $ExePath -Label $Label |
        Where-Object { Test-Path $_ } | Select-Object -First 1
    if ($hit) { return $hit }

    $leaf = if ($ExePath) { (Get-PathLeafParts -Path $ExePath).Leaf } else { $Label }
    $currentDir = Join-Path $AppDir 'current'
    if ($leaf -and (Test-Path $currentDir)) {
        $found = Get-ChildItem $currentDir -Recurse -File -Filter $leaf -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if ($found) { return $found.FullName }
    }
    return $null
}

function Get-ShellExe {
    # 'scoop' itself is a cmd shim; run it with the PowerShell we are already
    # running under, falling back to whatever is available.
    $candidate = Join-Path $PSHOME $(if ($PSVersionTable.PSEdition -eq 'Core') { 'pwsh.exe' } else { 'powershell.exe' })
    if (Test-Path $candidate) { return $candidate }
    return $(if (Get-Command pwsh -ErrorAction SilentlyContinue) { 'pwsh' } else { 'powershell' })
}

# ============================================================================
# Launching: the console belongs to scoopx, not to the program it runs
# ============================================================================
# scoopx is a batch file, so its console was created for cmd.exe and
# powershell.exe. A GUI program never gets a console of its own - and without
# help the console would still stay on screen for the program's whole lifetime,
# because cmd.exe and PowerShell (the `&` call operator blocks on native
# programs, unlike cmd) both wait for the child. So the launch mode is chosen
# per image: a GUI image is started detached and scoopx exits immediately, so
# the console goes away with it, while a console image is waited for as before.

function Get-ImageSubsystem {
    # PE optional header, Subsystem field. It sits at offset 0x44 from the start
    # of the optional header for PE32 and PE32+ alike, so the absolute offset is
    # e_lfanew + 4 ('PE\0\0') + 20 (COFF header) + 0x44.
    #   2 = IMAGE_SUBSYSTEM_WINDOWS_GUI   no console of its own
    #   3 = IMAGE_SUBSYSTEM_WINDOWS_CUI   wants (or allocates) a console
    # Returns $null for anything that is not a PE image: a .cmd/.bat shim, a
    # .lnk, a text manifest, or a file that cannot be read.
    param([string]$Path)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    $fs = $null
    try {
        $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    } catch { return $null }
    try {
        if ($fs.Length -lt 0x48) { return $null }
        $br = New-Object IO.BinaryReader($fs)
        $fs.Position = 0x3C
        $lfanew = $br.ReadInt32()
        if ($lfanew -le 0 -or ($lfanew + 94) -gt $fs.Length) { return $null }
        $fs.Position = $lfanew
        if ($br.ReadUInt32() -ne 0x00004550) { return $null }
        $fs.Position = $lfanew + 92
        return $br.ReadUInt16()
    } catch {
        return $null
    } finally {
        $fs.Dispose()
    }
}

function ConvertTo-QuotedArg {
    # Windows argument quoting (the rules CommandLineToArgvW uses), needed only
    # on Windows PowerShell 5.1, where ProcessStartInfo has no ArgumentList.
    param([string]$Value)
    if ($null -eq $Value) { return '""' }
    if ($Value.Length -gt 0 -and $Value -notmatch '[\s"]') { return $Value }
    $sb = New-Object Text.StringBuilder
    [void]$sb.Append('"')
    $backslashes = 0
    foreach ($ch in $Value.ToCharArray()) {
        if ($ch -eq '\') { $backslashes++; continue }
        if ($ch -eq '"') { [void]$sb.Append(('\' * ($backslashes * 2 + 1)) + '"'); $backslashes = 0; continue }
        if ($backslashes -gt 0) { [void]$sb.Append('\' * $backslashes); $backslashes = 0 }
        [void]$sb.Append($ch)
    }
    if ($backslashes -gt 0) { [void]$sb.Append('\' * ($backslashes * 2)) }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function Start-ChildNoWait {
    # Start a program as a child that outlives scoopx.
    #   UseShellExecute = false  keeps the environment Run-WithEnv just built
    #                            (SCOOP, SCOOP_CACHE, env_add_path, ...) and
    #                            avoids the ShellExecute quoting mess.
    #   CreateNoWindow  = true   CREATE_NO_WINDOW: if the child does need a
    #                            console it gets one with no window at all -
    #                            unlike Start-Process -WindowStyle Hidden, which
    #                            draws the window first and hides it after.
    # Also the reason Start-Process is not used: it does not wait only if you
    # ask it not to, and it re-quotes arguments itself.
    param(
        [string]$Path,
        [array]$Arguments = @(),
        [string]$WorkingDirectory
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Path
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    if (-not $WorkingDirectory) { $WorkingDirectory = (Get-Location).Path }
    $psi.WorkingDirectory = $WorkingDirectory
    if ($psi.PSObject.Properties['ArgumentList']) {
        foreach ($a in $Arguments) { $psi.ArgumentList.Add([string]$a) }
    } else {
        $psi.Arguments = (@($Arguments) | ForEach-Object { ConvertTo-QuotedArg ([string]$_) }) -join ' '
    }
    $proc = [System.Diagnostics.Process]::Start($psi)
    if ($VERBOSE) { Write-Host "[verbose] Detached: $Path (pid $($proc.Id))" -ForegroundColor Yellow }
    return $proc
}

function Resolve-ShimTarget {
    # A Scoop shim is a console program that starts the real exe and waits for
    # it, so detaching the shim would just move the waiting into another (hidden)
    # console. Follow '<name>.shim' to the target it names instead. Used only
    # when the name was found on PATH - a name served from the scoopx cache is
    # already the real exe.
    param([string]$Path)
    if (-not $Path) { return $null }
    $shim = [IO.Path]::ChangeExtension($Path, '.shim')
    if (-not (Test-Path -LiteralPath $shim -PathType Leaf)) { return $null }
    try { $lines = @(Get-Content -LiteralPath $shim -ErrorAction Stop) } catch { return $null }
    $pathLine = $lines | Where-Object { $_ -match '^\s*path\s*=' } | Select-Object -First 1
    if (-not $pathLine) { return $null }
    # A shim that also sets environment variables for its target cannot be
    # bypassed without losing them, so it is left alone (and kept as a
    # console-level waiter) rather than half-reproduced here.
    if ($lines | Where-Object { $_ -match '^\s*env\s*=' }) { return $null }
    $target = ($pathLine -replace '^\s*path\s*=\s*', '').Trim().Trim('"')
    if (-not $target -or -not (Test-Path -LiteralPath $target -PathType Leaf)) { return $null }
    $shimArgs = @()
    $argsLine = $lines | Where-Object { $_ -match '^\s*args\s*=' } | Select-Object -First 1
    if ($argsLine) {
        $raw = ($argsLine -replace '^\s*args\s*=\s*', '').Trim()
        if ($raw) { $shimArgs = @($raw -split '\s+' | Where-Object { $_ }) }
    }
    return [PSCustomObject]@{ Path = $target; Args = $shimArgs }
}

function Get-GuiCompanion {
    # `foo.com` is the console build of a GUI program (mpv ships `mpv.com` next
    # to `mpv.exe`, and the manifest's bin entry points at the .com). It is a
    # PE console image that forwards to the GUI exe and waits for it, so the
    # subsystem field alone says "console program": `scoopx mpv movie.mkv` kept
    # its console open until the film ended, and the wrapper's window was the
    # console scoopx was started in. A GUI sibling changes what the pair is, so
    # it is reported here and the launch decision treats the pair as GUI.
    # Returns the GUI exe, or $null when this is not such a wrapper.
    param([string]$Path)
    if (-not $Path -or -not ($Path -match '\.com$')) { return $null }
    $exe = [IO.Path]::ChangeExtension($Path, '.exe')
    if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) { return $null }
    if ((Get-ImageSubsystem -Path $exe) -ne 2) { return $null }
    return $exe
}

function Test-GuiInvocation {
    # Is this run a GUI session, or is the console output the point?
    #   bare name (no arguments)      open the program -> GUI
    #   a file, a URL, a playlist     -> GUI
    #   options only (`--version`)    the text is the result -> console
    #   stdout/stderr redirected      a pipe wants the text -> console
    # Only asked about a console wrapper that has a GUI sibling, so a program
    # with no such wrapper is never affected.
    param([array]$Arguments)
    try {
        if ([Console]::IsOutputRedirected) { return $false }
        if ([Console]::IsErrorRedirected) { return $false }
    } catch { return $false }
    if (-not $Arguments -or @($Arguments).Count -eq 0) { return $true }
    foreach ($a in $Arguments) {
        $s = [string]$a
        if (-not $s) { continue }
        # An argument that is not an option is something to play/open. `-` alone
        # is stdin for mpv and is still not an option string.
        if ($s -ne '-' -and -not $s.StartsWith('-')) { return $true }
    }
    return $false
}

function Test-DetachDecision {
    # The launch decision, in one place: $true when the program is started
    # detached (scoopx exits at once, so the console closes), $false when it is
    # run in this console and waited for. `--async` always detaches, a GUI image
    # detaches, and a console wrapper of a GUI image detaches for a GUI
    # invocation (Test-GuiInvocation). Everything else keeps the console.
    param([string]$Path, [array]$Arguments = @())
    if ($LAUNCH_MODE -eq 'async') { return $true }
    $subsystem = Get-ImageSubsystem -Path $Path
    if ($subsystem -eq 2) { return $true }
    if ($subsystem -eq 3 -and (Get-GuiCompanion -Path $Path) -and (Test-GuiInvocation -Arguments $Arguments)) { return $true }
    return $false
}

function Invoke-PackageBinary {
    # The one place a package's program is started. The launch mode is decided
    # per image: a GUI image is detached, so the console closes with scoopx
    # instead of staying for the program's lifetime, while a console image is
    # run here and waited for (detaching it would cost it its output).
    # A console image that is the wrapper of a GUI one (`mpv.com` -> `mpv.exe`)
    # counts as GUI when the run is a GUI session - see Test-GuiInvocation; the
    # wrapper itself is detached, never replaced, so it keeps forwarding.
    # `--async` (alias `--gui`) forces the detach, `--wait` forces the wait, and
    # with neither the PE subsystem decides.
    param(
        [string]$Path,
        [array]$Arguments = @()
    )
    if ($LAUNCH_MODE -ne 'wait') {
        $isGui = ((Get-ImageSubsystem -Path $Path) -eq 2)
        $companion = if ($isGui) { $null } else { Get-GuiCompanion -Path $Path }
        if (Test-DetachDecision -Path $Path -Arguments $Arguments) {
            if ($VERBOSE -and $companion) { Write-Host "[verbose] $([IO.Path]::GetFileName($Path)) wraps GUI $([IO.Path]::GetFileName($companion)); detaching" -ForegroundColor Yellow }
            if ($LAUNCH_MODE -eq 'async' -and -not $isGui -and -not $SILENT) {
                Write-Host "[scoopx] --async: '$([IO.Path]::GetFileName($Path))' is not a GUI image; detaching it anyway, so its console output is lost." -ForegroundColor Yellow
            }
            try {
                $null = Start-ChildNoWait -Path $Path -Arguments $Arguments
                $global:LASTEXITCODE = 0
                return
            } catch {
                # Cannot detach (locked, gone, permissions): fall through and run
                # it here rather than failing the whole run.
                if (-not $SILENT) { Write-Host "[scoopx] could not start '$([IO.Path]::GetFileName($Path))' detached ($($_.Exception.Message)); running it in this console." -ForegroundColor Yellow }
            }
        }
    }
    & $Path @Arguments
    # $LASTEXITCODE is set in this function's scope; the callers finish with
    # `exit $LASTEXITCODE`, so hand it up explicitly.
    $global:LASTEXITCODE = $LASTEXITCODE
}

function Invoke-ScoopDownload {
    # Fill the download cache *before* the Start Menu folder is moved aside.
    #
    # `scoop install` downloads, unpacks, and only then creates shortcuts, all in
    # one process. Replacing "Scoop Apps" before it starts therefore kept the real
    # folder aside for the whole download - minutes on a slow mirror - and a
    # failed download only made that window longer. `scoop download` writes the
    # archives and nothing else, so the redirection can wait until the bytes are
    # on disk and only cover the unpack/install step.
    #
    # Best effort by design: whatever this does not fetch, `scoop install`
    # downloads itself. Any error is swallowed (and only verbose-logged), so a
    # proxy or a manifest type `scoop download` rejects cannot break an install.
    param(
        [string]$PkgSpec,
        [string]$PkgName,
        [string]$Arch,
        [string]$OutPath
    )
    $target = if ($PkgSpec) { $PkgSpec } else { $PkgName }
    if (-not $target -or -not $OutPath) { return $false }

    $downloadArgs = @('download', $target)
    if ($Arch) { $downloadArgs += @('--arch', $Arch) }

    try {
        $proc = Start-Process -FilePath (Get-ShellExe) `
            -ArgumentList @('-NoProfile', '-Command', ('scoop ' + ($downloadArgs -join ' '))) `
            -NoNewWindow -Wait -RedirectStandardOutput $OutPath -RedirectStandardError "$OutPath.err" -PassThru
    } catch {
        if ($VERBOSE) { Write-Host "[verbose] scoop download failed to start: $($_.Exception.Message)" -ForegroundColor Yellow }
        return $false
    }
    # Scoop's exit code cannot be trusted here: `scoop download nosuchpkg` prints
    # "ERROR Couldn't find manifest" and still exits 0. What matters is whether the
    # download reported an error, so the output is inspected as well. The "ERROR"
    # prefix is scoop's own (unlocalised) marker, not an installer's text.
    $reportedError = $null
    if (Test-Path -LiteralPath $OutPath) {
        $reportedError = @(Get-Content -LiteralPath $OutPath -ErrorAction SilentlyContinue) |
            Where-Object { $_ -match '^\s*ERROR\b' } | Select-Object -First 1
    }
    if (-not $reportedError -and (Test-Path "$OutPath.err")) {
        $reportedError = @(Get-Content -LiteralPath "$OutPath.err" -ErrorAction SilentlyContinue) |
            Where-Object { $_ -match '^\s*ERROR\b' } | Select-Object -First 1
    }

    if ($proc -and $proc.ExitCode -eq 0 -and -not $reportedError) {
        if ($VERBOSE) { Write-Host "[verbose] Downloaded $target before touching the Start Menu" }
        return $true
    }
    if ($VERBOSE) {
        $detail = if ($reportedError) { ([string]$reportedError).Trim() } else { '' }
        if (-not $detail -and (Test-Path "$OutPath.err")) {
            $detail = (Get-Content "$OutPath.err" -ErrorAction SilentlyContinue | Select-Object -Last 1)
        }
        Write-Host "[verbose] Pre-download of $target did not succeed$(if ($detail) { ": $detail" }); installing directly" -ForegroundColor Yellow
    }
    return $false
}

function Merge-ArchManifest {
    # Scoop merges the package's `architecture.<arch>` block into the manifest
    # before it installs anything, so bin, shortcuts, env_set and env_add_path
    # can live there (IrfanView declares both its bin and its shortcut inside
    # architecture.64bit). A reader that only looks at the top level sees a
    # package with nothing to run.
    # -Arch short-circuits the install.json read when the caller already knows
    # which architecture was installed (the export reads 50 roots per call).
    param(
        $Manifest,
        [string]$PkgName,
        [string]$CacheDir,
        [string]$Arch
    )
    if (-not $Manifest -or -not $Manifest.architecture) { return $Manifest }

    $arch = if ($Arch) { $Arch } else { $SCOOP_ARCH }
    if (-not $arch -and $PkgName -and $CacheDir) {
        $installJson = Join-Path (Join-Path (Join-Path (Join-Path $CacheDir 'apps') $PkgName) 'current') 'install.json'
        if (Test-Path -LiteralPath $installJson) {
            try {
                $recorded = Get-Content -LiteralPath $installJson -Raw | ConvertFrom-Json
                if ($recorded.architecture) { $arch = [string]$recorded.architecture }
            } catch { }
        }
    }

    $candidates = @()
    if ($arch) { $candidates += $arch }
    foreach ($name in @('64bit', '32bit', 'arm64')) {
        if ($candidates -notcontains $name) { $candidates += $name }
    }
    foreach ($name in $candidates) {
        $block = $Manifest.architecture.$name
        if (-not $block) { continue }
        foreach ($prop in @($block.PSObject.Properties)) {
            $Manifest | Add-Member -NotePropertyName $prop.Name -NotePropertyValue $prop.Value -Force
        }
        break
    }
    return $Manifest
}

function Get-PackageManifest {
    # Load a package manifest from the real scoop buckets, falling back to the
    # buckets junctioned inside the scoopx cache dir. The architecture block is
    # merged in, because that is where a manifest may keep bin/shortcuts.
    param(
        [string]$PkgName,
        [string]$CacheDir
    )
    $roots = @()
    if ($env:SCOOP -and (Test-Path (Join-Path $env:SCOOP 'shims\scoop.cmd'))) { $roots += $env:SCOOP }
    $userScoop = Join-Path $env:USERPROFILE 'scoop'
    if (Test-Path (Join-Path $userScoop 'shims\scoop.cmd')) { $roots += $userScoop }
    if ($CacheDir) { $roots += $CacheDir }
    foreach ($root in $roots) {
        $buckets = Join-Path $root 'buckets'
        if (-not (Test-Path $buckets)) { continue }
        $file = Get-ChildItem $buckets -Recurse -Filter "$PkgName.json" -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($file) {
            try {
                $manifest = Get-Content $file.FullName -Raw | ConvertFrom-Json
                return (Merge-ArchManifest -Manifest $manifest -PkgName $PkgName -CacheDir $CacheDir)
            } catch { }
        }
    }
    return $null
}

function Read-InstalledManifest {
    # The manifest scoop leaves beside an installed package
    # (apps\<pkg>\current\manifest.json). One file read, deliberately: the hint
    # below may be consulted on the fast path of every invocation, so it must
    # not rescan the buckets - and the package that is about to run is, by
    # definition, already installed.
    param([string]$Root, [string]$PkgName)
    if (-not $Root -or -not $PkgName) { return $null }
    $file = Join-Path (Join-Path (Join-Path (Join-Path $Root 'apps') $PkgName) 'current') 'manifest.json'
    if (-not (Test-Path -LiteralPath $file)) { return $null }
    try { $manifest = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json } catch { return $null }
    return (Merge-ArchManifest -Manifest $manifest -PkgName $PkgName -CacheDir $Root)
}

function Get-InstalledManifest {
    # Fallback for callers that have no path to the package to hand: try the
    # scoopx cache first (index lookup, then the roots on disk), then the real
    # Scoop installation.
    param([string]$PkgName)
    if (-not $PkgName) { return $null }
    $roots = @()
    $cacheRoot = Resolve-CachedPackageRoot -Package $PkgName
    if ($cacheRoot) { $roots += $cacheRoot }
    if ($env:SCOOP_REAL) { $roots += $env:SCOOP_REAL }
    $roots += (Join-Path $env:USERPROFILE 'scoop')
    foreach ($root in $roots) {
        $manifest = Read-InstalledManifest -Root $root -PkgName $PkgName
        if ($manifest) { return $manifest }
    }
    return $null
}

function Show-PackageBinMisreadHint {
    # `scoopx <package> <bin> [args...]` reads like `--from` but is not: only the
    # first word on the line is the program, so every later word is handed to it
    # as an argument. A program normally swallows the stray word and then
    # misbehaves quietly - `scoopx IrfanView i_view64 pic.jpg` makes IrfanView
    # treat its argument list as the browse list, so 'next file' stops dead at
    # that one image - which looks like a bug in the program rather than in the
    # command line.
    # Reported instead of corrected: re-parsing the line behind the user's back
    # would change what an already-correct invocation does, and the shape is
    # only ambiguous, never provably wrong.
    #
    # ExePath is where the name on PATH really leads. Reading the package out of
    # it ('<root>\apps\<pkg>\current\...') costs one Test-Path and keeps this
    # out of the cache scan that Resolve-CachedPackageRoot would do.
    param(
        [string]$Name,
        [array]$Leading,
        [string]$ExePath,
        $Manifest
    )
    if ($SILENT -or -not $Name -or -not $Leading -or @($Leading).Count -lt 1) { return }
    $first = [string]@($Leading)[0]
    # A flag is never a bin name, and a path is never a package name.
    if (-not $first -or $first -like '-*' -or $Name -match '[\\/]') { return }
    $pkg = $Name
    if (-not $Manifest -and $ExePath) {
        $where = [regex]::Match($ExePath, '^(?<root>.+?)[\\/]apps[\\/](?<pkg>[^\\/]+)[\\/]current[\\/]', 'IgnoreCase')
        if ($where.Success) {
            $pkg = $where.Groups['pkg'].Value
            $Manifest = Read-InstalledManifest -Root $where.Groups['root'].Value -PkgName $pkg
        }
    }
    if (-not $Manifest) { $Manifest = Get-InstalledManifest -PkgName $Name }
    if (-not $Manifest) { return }
    if (-not (Find-ManifestBin -Manifest $Manifest -BinName $first)) { return }
    $rest = @($Leading | Select-Object -Skip 1)
    $suggestion = (@('scoopx', '--from', $pkg, $first) + $rest |
        ForEach-Object { ConvertTo-QuotedArg ([string]$_) }) -join ' '
    Write-Host "[scoopx] Note: '$first' is a bin of '$pkg'; only the first word on the line is" -ForegroundColor Yellow
    Write-Host "[scoopx]       the program, so '$first' is passed to '$pkg' as an argument." -ForegroundColor Yellow
    Write-Host "[scoopx]       To run that bin:  $suggestion" -ForegroundColor Yellow
}

function Get-PackageItems {
    # Runnable entries of a package: manifest bin definitions plus shortcuts.
    # AppDir may be empty (manifest-only callers such as hasbin): entries then
    # carry no Path, which is only used when running the entry.
    param(
        $Manifest,
        [string]$AppDir
    )
    $items = @()
    if (-not $Manifest) { return $items }
    if ($Manifest.bin) {
        foreach ($binDef in (Get-ManifestBins -Manifest $Manifest)) {
            $items += [PSCustomObject]@{ Type = 'bin'; Label = $binDef.Label; Exe = $binDef.Exe; Args = $binDef.Args; Path = $null }
        }
    }
    if ($Manifest.shortcuts) {
        foreach ($sc in $Manifest.shortcuts) {
            $exe = $sc[0]; $label = $sc[1]
            $entryPath = if ($AppDir) { Join-Path (Join-Path $AppDir 'current') $exe } else { $null }
            $items += [PSCustomObject]@{
                Type = 'shortcut'; Label = $label
                Exe  = (Get-PathLeafParts -Path $exe).Leaf
                Args = @()
                Path = $entryPath
            }
        }
    }
    return $items
}

function Find-ShortcutItem {
    # Match a shortcut entry from a package manifest. <Shortcut> is the label
    # ('7-Zip File Manager'), the exe ('7zFM.exe'/ '7zFM') or a case-insensitive
    # substring of either; an optional trailing '.lnk' is ignored. Returns $null
    # when the package ships no such shortcut or the name is ambiguous.
    param(
        $Items,
        [string]$Shortcut,
        [switch]$ExactOnly
    )
    if (-not $Items -or -not $Shortcut) { return $null }
    $shortcuts = @($Items | Where-Object { $_.Type -eq 'shortcut' })
    if ($shortcuts.Count -eq 0) { return $null }

    $want = $Shortcut.Trim()
    if ($want.EndsWith('.lnk', [StringComparison]::OrdinalIgnoreCase)) {
        $want = $want.Substring(0, $want.Length - 4).Trim()
    }
    if (-not $want) { return $null }

    # Exact label (shortcuts can be nested: '7-Zip\7-Zip File Manager'), then
    # exact exe name with or without extension, then a substring match.
    $wantParts = Get-PathLeafParts -Path $want
    $exact = @($shortcuts | Where-Object {
        $_.Label -ieq $want -or
        (Get-PathLeafParts -Path $_.Label).Leaf -ieq $want -or
        $_.Exe -ieq $want -or
        (Get-PathLeafParts -Path $_.Exe).Stem -ieq $want -or
        (Get-PathLeafParts -Path $_.Exe).Stem -ieq $wantParts.Stem
    })
    if ($exact.Count -eq 1) { return $exact[0] }
    if ($exact.Count -gt 1) { return $null }
    if ($ExactOnly) { return $null }

    $fuzzy = @($shortcuts | Where-Object {
        ($_.Label -and $_.Label -like "*$want*") -or
        ($_.Exe -and (Get-PathLeafParts -Path $_.Exe).Stem -like "*$want*")
    })
    if ($fuzzy.Count -ge 1) { return $fuzzy[0] }
    return $null
}

function Select-SoleEntry {
    # A package with exactly one bin is unambiguous: run it without asking.
    # With no bins at all, a single shortcut is equally unambiguous.
    param($Items)
    if (-not $Items) { return $null }
    $bins = @($Items | Where-Object { $_.Type -eq 'bin' })
    if ($bins.Count -eq 1) { return $bins[0] }
    if ($bins.Count -eq 0 -and @($Items).Count -eq 1) { return @($Items)[0] }
    return $null
}

function Find-ManifestBin {
    # Match a manifest bin entry however the user named it: the manifest path
    # ('bin\XXX.exe', also written 'bin/XXX.exe', '.\bin\XXX.exe' or
    # 'current\bin\XXX.exe'), the flat shim name ('XXX'), or the leaf
    # ('XXX.exe'). Matching is tried from most to least specific so that two
    # entries sharing a file stem stay unambiguous — the strict forms win and
    # an ambiguous loose match returns $null.
    param(
        $Manifest,
        [string]$BinName
    )
    if (-not $Manifest -or -not $BinName) { return $null }
    $bins = @(Get-ManifestBins -Manifest $Manifest)
    if ($bins.Count -eq 0) { return $null }
    $want = Get-BinNameInfo -Name $BinName
    if (-not $want) { return $null }

    # 1. exact: manifest path, shim label, leaf ('bin\XXX.exe', 'XXX', 'XXX.exe')
    $hit = @($bins | Where-Object {
        $c = Get-BinNameInfo -Name $_.Exe
        ($c.Full -ieq $want.Full) -or
        ($_.Label -ieq $want.Leaf) -or
        ($_.Label -ieq $want.Stem) -or
        ($c.Leaf -ieq $want.Leaf)
    })
    if ($hit.Count -eq 1) { return $hit[0] }
    if ($hit.Count -gt 1) { return $null }

    # 2. the user's path is a suffix of the manifest path ('XXX.exe' given,
    #    manifest says 'bin\XXX.exe'; or 'Lib\idle.bat' vs 'Lib\idlelib\...')
    if ($want.HasDir -or $want.Leaf) {
        $hit = @($bins | Where-Object {
            $c = Get-BinNameInfo -Name $_.Exe
            $tail = if ($want.HasDir) { $want.Full } else { $want.Leaf }
            $c.Full.EndsWith('\' + $tail, [StringComparison]::OrdinalIgnoreCase)
        })
        if ($hit.Count -eq 1) { return $hit[0] }
        if ($hit.Count -gt 1) { return $null }
    }

    # 3. loose: same file stem ('XXX' vs 'bin\XXX.exe'). Only unambiguous.
    $hit = @($bins | Where-Object { (Get-BinNameInfo -Name $_.Exe).Stem -ieq $want.Stem })
    if ($hit.Count -eq 1) { return $hit[0] }
    return $null
}

function Resolve-BinEntry {
    # Resolve a bin name inside an installed package the same way scoop does:
    # manifest bin definition first (path under current\ or its shim), then
    # scoop's shims, then a file-name search under current\.
    param(
        [string]$CacheDir,
        [string]$PkgName,
        [string]$BinName,
        $Manifest
    )
    $appDir = Join-Path (Join-Path $CacheDir 'apps') $PkgName
    $manifest = if ($Manifest) { $Manifest } else { Get-PackageManifest -PkgName $PkgName -CacheDir $CacheDir }

    $binDef = Find-ManifestBin -Manifest $manifest -BinName $BinName
    if ($binDef) {
        $src = Resolve-PackageBinary -AppDir $appDir -CacheDir $CacheDir -ExePath $binDef.Exe -Label $binDef.Label
        if ($src) {
            return [PSCustomObject]@{ Path = $src; Args = @($binDef.Args); Label = $binDef.Label; Kind = 'bin' }
        }
    }

    # A path (rather than a flat name) may name a file directly: 'bin\XXX.exe'
    # or a stub that scoop did not create a shim for (e.g. 'Lib\idlelib\idle.bat').
    $direct = Get-BinNameInfo -Name $BinName
    if ($direct -and $direct.HasDir) {
        $file = Join-Path (Join-Path $appDir 'current') $direct.Full
        if (Test-Path -LiteralPath $file -PathType Leaf) {
            return [PSCustomObject]@{ Path = $file; Args = @(); Label = $direct.Stem; Kind = 'file' }
        }
    }

    foreach ($name in (Get-BinShimNames -BinName $BinName)) {
        foreach ($ext in @('.exe', '.cmd', '.ps1')) {
            $p = Join-Path (Join-Path $CacheDir 'shims') "$name$ext"
            if (Test-Path -LiteralPath $p -PathType Leaf) {
                return [PSCustomObject]@{ Path = $p; Args = @(); Label = $name; Kind = 'shim' }
            }
        }
    }

    # Last resort: a single file with that leaf anywhere under apps\<pkg>\current.
    # Only used when exactly one matches, so an ambiguous name never silently
    # resolves to a random architecture/build directory.
    if ($direct -and $direct.Leaf) {
        $found = @(Get-ChildItem (Join-Path (Join-Path $CacheDir 'apps') $PkgName) -Recurse -File -Filter $direct.Leaf -ErrorAction SilentlyContinue)
        if ($found.Count -eq 1) {
            return [PSCustomObject]@{ Path = $found[0].FullName; Args = @(); Label = $direct.Stem; Kind = 'file' }
        }
    }
    return $null
}

function Invoke-PackageItem {
    # Run one bin/shortcut entry with scoopx's cached environment.
    param(
        [string]$CacheDir,
        [string]$AppDir,
        $Item,
        [array]$ExtraArgs = @()
    )
    $entry = $Item
    $extra = $ExtraArgs
    Run-WithEnv -CacheDir $CacheDir -ScriptBlock {
        if ($entry.Type -eq 'bin') {
            $src = Resolve-PackageBinary -AppDir $AppDir -CacheDir $CacheDir -ExePath $entry.Exe -Label $entry.Label
            if (-not $src) {
                $tried = Get-PackageBinaryCandidates -AppDir $AppDir -CacheDir $CacheDir -ExePath $entry.Exe -Label $entry.Label
                Write-Host "Not found: $($entry.Exe) (bin '$($entry.Label)')" -ForegroundColor Red
                Write-Host ("  Tried: " + ($tried -join ' ; ')) -ForegroundColor Red
                Write-Host "  Also searched under: $(Join-Path $AppDir 'current')" -ForegroundColor Red
                exit 1
            }
            Invoke-PackageBinary -Path $src -Arguments @($entry.Args + $extra)
        } else {
            $src = Resolve-PackageBinary -AppDir $AppDir -CacheDir $CacheDir -ExePath $entry.Exe -Label $null
            if (-not $src) {
                $tried = Get-PackageBinaryCandidates -AppDir $AppDir -CacheDir $CacheDir -ExePath $entry.Exe -Label $null
                Write-Host "Not found: shortcut '$($entry.Label)' ($($entry.Exe))" -ForegroundColor Red
                Write-Host ("  Tried: " + ($tried -join ' ; ')) -ForegroundColor Red
                exit 1
            }
            # A manifest shortcut is resolved to its exe here - scoopx never
            # launches a stored .lnk - so everything after the shortcut name
            # travels the same way a bin's arguments do. Without this the file
            # a GUI package was asked to open (`scoopx shortcut mpv mpv film.mkv`)
            # never reached the program and the player opened empty.
            Invoke-PackageBinary -Path $src -Arguments @($entry.Args + $extra)
        }
    }
}

function Get-UserEnvSnapshot {
    # Current user's persistent environment (HKCU\Environment). Scoop's
    # env_set / env_add_path / PSModulePath helpers write here, which would
    # leak a temporary install into the real system.
    $snap = @{}
    try {
        # Get-Item on HKCU:\Environment hands back a read-only handle, and
        # Restore-UserEnvFromSnapshot needs to write, so read through
        # Registry::CurrentUser explicitly.
        $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment', $false)
        if (-not $key) { return $snap }
        foreach ($name in $key.GetValueNames()) {
            $raw = $key.GetValue($name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
            $snap[$name] = [PSCustomObject]@{
                Value = $raw
                Kind  = $key.GetValueKind($name)
            }
        }
        $key.Close()
    } catch {}
    return $snap
}

function Restore-UserEnvFromSnapshot {
    # Undo persistent environment changes made by a temporary install.
    param([hashtable]$Snapshot)
    if (-not $Snapshot) { return 0 }
    $changed = 0
    try {
        # Must be writable: Get-Item returns a read-only provider handle and
        # every SetValue/DeleteValue on it throws "Cannot write to the registry
        # key", which is why leaked env vars used to survive a rollback.
        $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment', $true)
        if (-not $key) { return 0 }
        $now = @{}
        foreach ($name in $key.GetValueNames()) {
            $now[$name] = $key.GetValue($name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        }
        foreach ($name in @($now.Keys)) {
            if (-not $Snapshot.ContainsKey($name)) {
                $key.DeleteValue($name, $false)
                $changed++
                if ($VERBOSE) { Write-Host "[verbose] Removed temp env var: $name" }
                continue
            }
            $orig = $Snapshot[$name]
            if ("$($now[$name])" -ne "$($orig.Value)") {
                $key.SetValue($name, $orig.Value, $orig.Kind)
                $changed++
                if ($VERBOSE) { Write-Host "[verbose] Restored env var: $name" }
            }
        }
        $key.Close()
    } catch {}
    return $changed
}

function Get-ScoopAppsState {
    # What the real "Scoop Apps" folder looks like right now. Used by
    # `scoopx repair` to decide (and report) whether a run that died left work
    # behind: a junction still pointing into a cache root, or the real folder
    # sitting next to its path under a `.scoopx-backup-*` name.
    param([string]$Folder)
    $state = [PSCustomObject]@{
        Folder     = $Folder
        Exists     = $false
        IsJunction = $false
        Backups    = @()
        Leftovers  = @()
        HasProblem = $false
    }
    if (-not $Folder) { return $state }

    $item = Get-Item -LiteralPath $Folder -Force -ErrorAction SilentlyContinue
    if ($item) {
        $state.Exists = $true
        $state.IsJunction = [bool]($item.Attributes -band [IO.FileAttributes]::ReparsePoint)
    }

    $parent = Split-Path -Parent $Folder
    $leaf = Split-Path -Leaf $Folder
    if ($parent -and (Test-Path -LiteralPath $parent)) {
        $children = @(Get-ChildItem -LiteralPath $parent -Directory -Force -ErrorAction SilentlyContinue)
        $state.Backups = @($children | Where-Object { $_.Name -like "$leaf.scoopx-backup-*" } |
            Sort-Object LastWriteTime -Descending)
        $state.Leftovers = @($children | Where-Object { $_.Name -like "$leaf.scoopx-leftover-*" })
    }

    # A junction means a run never restored; a backup without the folder means the
    # same run died one step earlier. Anything else is either clean or only has
    # stale copies, which `repair` reports but does not touch.
    $state.HasProblem = $state.IsJunction -or ((-not $state.Exists) -and ($state.Backups.Count -gt 0))
    return $state
}

function Repair-ScoopAppsFolder {
    # Put back a real "Scoop Apps" folder that a crashed run renamed aside, and
    # drop a junction it left behind. Called before any install and before the
    # folder is moved again, so a second crash cannot build on the first one's
    # leftovers. Never deletes a directory: whatever is in the way is renamed.
    param([string]$Folder)
    if (-not $Folder) { return }
    $parent = Split-Path -Parent $Folder
    $leaf = Split-Path -Leaf $Folder

    $existing = Get-Item -LiteralPath $Folder -Force -ErrorAction SilentlyContinue
    if ($existing -and ($existing.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        Remove-Junction -Path $Folder
        if ($VERBOSE) { Write-Host "[verbose] Removed a leftover Scoop Apps junction" }
        $existing = $null
    }
    if ($existing) {
        # A real folder is in place; any backup next to it is stale residue from a
        # run that got that far back. Nothing to restore.
        return
    }
    if (-not $parent -or -not (Test-Path -LiteralPath $parent)) { return }

    $stale = @(Get-ChildItem -LiteralPath $parent -Directory -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -like "$leaf.scoopx-backup-*" } |
        Sort-Object LastWriteTime -Descending)
    if ($stale.Count -eq 0) { return }

    try {
        Move-Item -LiteralPath $stale[0].FullName -Destination $Folder -Force -ErrorAction Stop
        if ($VERBOSE) { Write-Host "[verbose] Restored a Scoop Apps folder left behind by a crashed run" }
    } catch {
        if ($VERBOSE) { Write-Host "[verbose] Could not restore the stale Scoop Apps backup: $($_.Exception.Message)" -ForegroundColor Yellow }
        return
    }
    # Older backups from the same crash sequence are no longer needed.
    for ($n = 1; $n -lt $stale.Count; $n++) {
        Remove-Item -LiteralPath $stale[$n].FullName -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Redirect-ScoopAppsFolder {
    # Scoop's create_startmenu_shortcuts() always writes to
    # "<Start Menu>\Programs\Scoop Apps" and ignores $env:SCOOP, so during a
    # throwaway install that folder is replaced by a junction to
    # <cache>\shortcuts and Scoop's .lnk files land in the cache instead of the
    # real Start Menu.
    #
    # This is the one place scoopx moves a real user artifact, so it is ordered
    # so that the user's folder is never gone for longer than one atomic rename:
    #   1. the junction target is created first, so the rename cannot be followed
    #      by "cannot create the junction";
    #   2. the real folder is renamed inside its own parent (atomic on NTFS);
    #   3. if the junction still cannot be created, the rename is undone at once
    #      and the run continues with the snapshot/rollback pass instead;
    #   4. nothing here deletes a directory.
    # Callers hold Enter-ScoopxLock, so two runs cannot interleave.
    param([string]$CacheDir)
    $state = [PSCustomObject]@{ Folder = $null; Backup = $null; Redirected = $false }
    $folder = Get-ScoopAppsFolder
    if (-not $folder) { return $state }
    $state.Folder = $folder

    Repair-ScoopAppsFolder -Folder $folder

    # The junction target has to exist before the switch; creating it here also
    # keeps a failing New-Item Directory out of the window where a junction is
    # expected.
    $target = Join-Path $CacheDir 'shortcuts'
    if (-not (Test-Path -LiteralPath $target)) {
        New-Item -ItemType Directory -Path $target -Force -ErrorAction SilentlyContinue | Out-Null
    }
    if (-not (Test-Path -LiteralPath $target)) {
        if ($VERBOSE) { Write-Host "[verbose] Cannot create '$target'; leaving 'Scoop Apps' untouched" -ForegroundColor Yellow }
        return $state
    }

    $backup = $null
    if (Test-Path -LiteralPath $folder) {
        $backup = "$folder.scoopx-backup-$([guid]::NewGuid().ToString('N').Substring(0,8))"
        try {
            Move-Item -LiteralPath $folder -Destination $backup -Force -ErrorAction Stop
        } catch {
            # Could not relocate it (locked?): leave it in place and let the
            # snapshot/rollback pass handle whatever scoop writes there.
            if ($VERBOSE) { Write-Host "[verbose] Could not move 'Scoop Apps' aside: $($_.Exception.Message)" -ForegroundColor Yellow }
            return $state
        }
    }

    try {
        New-Item -ItemType Junction -Path $folder -Target $target -ErrorAction Stop | Out-Null
        $state.Backup = $backup
        $state.Redirected = $true
        if ($VERBOSE) { Write-Host "[verbose] Redirected '$folder' -> $target" }
    } catch {
        if ($VERBOSE) { Write-Host "[verbose] Could not redirect 'Scoop Apps': $($_.Exception.Message)" -ForegroundColor Yellow }
        # Undo the rename immediately: an install that runs without the
        # redirection is harmless (the snapshot pass covers it), a Start Menu
        # folder sitting under a backup name is not.
        if ($backup -and (Test-Path -LiteralPath $backup)) {
            try { Move-Item -LiteralPath $backup -Destination $folder -Force -ErrorAction Stop }
            catch {
                # Restoring is what matters most here; say where it went.
                [Console]::Error.WriteLine("[scoopx] The Start Menu folder 'Scoop Apps' could not be put back; it is at '$backup'.")
            }
        }
    }
    return $state
}

function Restore-ScoopAppsFolder {
    # Undo Redirect-ScoopAppsFolder: unlink the junction and put the real folder
    # back exactly as it was. Ordered so the user's folder always exists:
    #   - the junction is unlinked with [IO.Directory]::Delete (never a recursive
    #     remove, which would walk the cache);
    #   - anything already sitting at the path is renamed aside, never deleted;
    #   - the backup is moved back with retries, and failing that its contents are
    #     copied into a fresh folder, so the Start Menu is never left empty;
    #   - the copy fallback keeps the backup and prints where it is.
    param($State)
    if (-not $State -or -not $State.Folder) { return }
    $folder = $State.Folder
    $backup = $State.Backup

    $item = Get-Item -LiteralPath $folder -Force -ErrorAction SilentlyContinue
    if ($item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        Remove-Junction -Path $folder
        $item = $null
    }

    if (-not $backup -or -not (Test-Path -LiteralPath $backup)) {
        # Nothing was moved aside (or it is already back), but a junction may have
        # been left pointing into the cache: it is gone above and that is enough.
        return
    }

    $leftover = $null
    if (Test-Path -LiteralPath $folder) {
        $leftover = "$folder.scoopx-leftover-$([guid]::NewGuid().ToString('N').Substring(0,8))"
        try {
            Move-Item -LiteralPath $folder -Destination $leftover -Force -ErrorAction Stop
        } catch {
            # Something holds the path (an Explorer window?). Keeping the backup is
            # safer than deleting what is there; report both locations.
            [Console]::Error.WriteLine(
                "[scoopx] Could not free '$folder' to put the real Scoop Apps folder back. " +
                "It is preserved at '$backup'.")
            return
        }
    }

    $restored = $false
    for ($attempt = 0; $attempt -lt 3 -and -not $restored; $attempt++) {
        try {
            Move-Item -LiteralPath $backup -Destination $folder -Force -ErrorAction Stop
            $restored = $true
        } catch {
            Start-Sleep -Milliseconds 150
        }
    }
    if (-not $restored) {
        # Last resort: copy the contents into a fresh folder. A duplicate is a much
        # smaller problem than a Start Menu without Scoop's apps, and the backup is
        # kept so nothing is lost either way.
        try {
            New-Item -ItemType Directory -Path $folder -Force -ErrorAction Stop | Out-Null
            Copy-Item -Path (Join-Path $backup '*') -Destination $folder -Recurse -Force -ErrorAction Stop
            [Console]::Error.WriteLine(
                "[scoopx] Put the Scoop Apps folder back by copying; the original is kept at '$backup'.")
        } catch {
            [Console]::Error.WriteLine(
                "[scoopx] Could not put the Scoop Apps folder back. It is preserved at '$backup'.")
        }
    }

    # Only remove the aside copy once the real folder is back in place, and only
    # the copy this run created (the backup keeps the user's files when the move
    # did not happen).
    if ($restored -and $leftover -and (Test-Path -LiteralPath $leftover)) {
        Remove-Item -LiteralPath $leftover -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ($VERBOSE) { Write-Host "[verbose] Restored '$folder'" }
}

function Remove-Junction {
    # Delete a junction/symlink itself, never the directory it points at.
    # `Remove-Item -Force` on a junction throws NullReferenceException in Windows
    # PowerShell 5.1, and -Recurse would risk walking the target. The .NET call
    # only unlinks the reparse point. Anything that is not a reparse point is
    # left alone: callers only use this for junctions.
    param([string]$Path)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return }
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if (-not $item) { return }
    if (-not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return }
    try { [IO.Directory]::Delete($Path) } catch {
        if ($VERBOSE) { Write-Host "[verbose] Could not unlink $Path : $($_.Exception.Message)" -ForegroundColor Yellow }
    }
}

function Remove-CacheRoot {
    # Delete a cache root without ever walking through a junction. A root holds
    # junctions into the real Scoop: persist\ and cache\ at the top level and
    # one junction per reused dependency inside apps\. Unlinking them first
    # guarantees purge/verify can never delete the real installation.
    param([string]$Path)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return }
    $rootItem = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if (-not $rootItem) { return }
    if ($rootItem.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        Remove-Junction -Path $Path
        return
    }
    $links = @(Get-ChildItem -LiteralPath $Path -Recurse -Directory -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint })
    foreach ($lnk in $links) { Remove-Junction -Path $lnk.FullName }
    Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $Path) { cmd /c rmdir /s /q "$Path" 2>$null }
}

function Enter-ScoopxLock {
    # One global lock for every write scoopx makes outside its own cache dir:
    # Start Menu / Desktop shortcuts, persistent env vars, machine PATH, the
    # derived index.json and the cache roots themselves. Concurrency damage
    # here is silent (a half-restored "Scoop Apps" folder, two runs purging one
    # root, a shortcut snapshot taken while another run rewrites the menu), so
    # everything that touches shared state serialises on one named mutex.
    # Reentrant on the same thread: callers may nest.
    param([int]$TimeoutMs = 120000)
    if (-not $script:SCOOPX_MUTEX) {
        # Keep only [A-Za-z0-9]: a kernel object name may not contain "\",
        # "/" or other punctuation, or New-Object Mutex throws
        # "Could not find a part of the path".
        $slug = $env:LOCALAPPDATA -replace '[^A-Za-z0-9]', '_'
        $name = 'Local\scoopx-{0}' -f $slug
        $script:SCOOPX_MUTEX = New-Object System.Threading.Mutex($false, $name)
    }
    $script:SCOOPX_LOCK_DEPTH++
    if (-not $script:SCOOPX_MUTEX.WaitOne([TimeSpan]::FromMilliseconds($TimeoutMs))) {
        $script:SCOOPX_LOCK_DEPTH--
        throw "Another scoopx run holds the cache/shortcut lock (waited $TimeoutMs ms)."
    }
    $script:SCOOPX_LOCK_HELD++
    # Return nothing: a `$true` here would leak into the caller's output stream
    # (and into Install-Package's return value, which must stay a single path).
}

function Exit-ScoopxLock {
    if ($script:SCOOPX_LOCK_DEPTH -gt 0) { $script:SCOOPX_LOCK_DEPTH-- }
    if ($script:SCOOPX_LOCK_HELD -gt 0) {
        $script:SCOOPX_LOCK_HELD--
        try { $script:SCOOPX_MUTEX.ReleaseMutex() } catch { }
    }
}

function Find-CacheRootsForPackage {
    # Cache roots on disk whose own package is this package (case-insensitive,
    # reused-dep junctions and Scoop's helpers excluded). index.json only lists
    # successful installs, so purge and cache-hit adoption need this to reach
    # roots left behind by a failed or older install.
    param([string]$Package)
    $hits = @()
    if (-not $Package) { return $hits }
    $rootDir = Join-Path $SCOOPX_DATA 'cache'
    if (-not (Test-Path -LiteralPath $rootDir)) { return $hits }
    foreach ($root in (Get-ChildItem -LiteralPath $rootDir -Directory -Force -ErrorAction SilentlyContinue)) {
        $own = Get-RootOwnPackage -RootKey $root.Name -RootPath $root.FullName -IndexPackage $null
        if ($own -and ($own -ieq $Package)) { $hits += $root.Name }
    }
    return $hits
}

function Get-RootOwnPackage {
    # Which package a cache root belongs to. A root can contain more than one
    # real directory: older installs unpacked Scoop's own helpers (7zip,
    # lessmsi, innounp, dark) next to the package, so `apps\` alone is
    # ambiguous. Prefer the package whose name reproduces the root's key, then
    # the package the index remembers, then anything that is not a helper.
    param(
        [string]$RootKey,
        [string]$RootPath,
        [string]$IndexPackage
    )
    $appsDir = Join-Path $RootPath 'apps'
    if (-not (Test-Path -LiteralPath $appsDir)) { return $null }
    $candidates = @(Get-ChildItem -LiteralPath $appsDir -Directory -Force -ErrorAction SilentlyContinue |
        Where-Object { -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) })
    if ($candidates.Count -eq 0) { return $null }

    if ($RootKey) {
        foreach ($c in $candidates) {
            foreach ($arch in @('64bit', '32bit', 'arm64', 'unknown')) {
                if ((Get-CacheDirHash -Package $c.Name -PackageVersion $null -Arch $arch) -eq $RootKey) { return $c.Name }
            }
        }
    }
    if ($IndexPackage) {
        $hit = @($candidates | Where-Object { $_.Name -ieq $IndexPackage })
        if ($hit.Count -gt 0) { return $hit[0].Name }
    }
    # Scoop's install helpers, never the package the root was made for.
    $helpers = @('7zip', 'lessmsi', 'innounp', 'innounp-unicode', 'dark', 'scoop')
    $real = @($candidates | Where-Object { $helpers -notcontains $_.Name.ToLowerInvariant() })
    if ($real.Count -gt 0) { return $real[0].Name }
    return $candidates[0].Name
}

function Get-CacheRootMetadata {
    # Read package/version/arch/date straight from an installed cache root, so
    # index.json (derived metadata) can be rebuilt after it drifted or was lost.
    param(
        [string]$Root,
        [string]$Package
    )
    $meta = [PSCustomObject]@{
        Package   = $Package
        Version   = $null
        Arch      = $null
        Installed = $null
        Bucket    = $null
    }
    if (-not $Package -or -not $Root) { return $meta }
    $pkgDir = Join-Path (Join-Path $Root 'apps') $Package
    if (-not (Test-Path -LiteralPath $pkgDir)) { return $meta }
    # Scoop's `update` leaves the previous version directory next to the new
    # one, so "the version" is what `current` points at. The newest directory
    # is the fallback for a root whose junction is missing.
    $verDir = $null
    $currentPath = Join-Path $pkgDir 'current'
    if (Test-Path -LiteralPath $currentPath) {
        $currentItem = Get-Item -LiteralPath $currentPath -Force -ErrorAction SilentlyContinue
        if ($currentItem -and ($currentItem.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            $target = @($currentItem.Target)[0]
            if ($target) {
                $leaf = Split-Path -Leaf (([string]$target).TrimEnd('\', '/'))
                $candidate = Join-Path $pkgDir $leaf
                if (Test-Path -LiteralPath $candidate) {
                    $verDir = Get-Item -LiteralPath $candidate -Force -ErrorAction SilentlyContinue
                }
            }
        }
    }
    if (-not $verDir) {
        $verDir = @(Get-ChildItem -LiteralPath $pkgDir -Directory -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -ne 'current' } |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1)[0]
    }
    if ($verDir) {
        $meta.Version = $verDir.Name
        $meta.Installed = $verDir.LastWriteTime.ToString('o')
    } else {
        $meta.Installed = (Get-Item -LiteralPath $pkgDir -Force).LastWriteTime.ToString('o')
    }
    foreach ($dir in @((Join-Path $pkgDir 'current'), $(if ($verDir) { $verDir.FullName } else { $null }))) {
        if (-not $dir) { continue }
        $sj = Join-Path $dir 'install.json'
        if (-not (Test-Path -LiteralPath $sj)) { continue }
        try {
            $j = Get-Content -LiteralPath $sj -Raw -ErrorAction Stop | ConvertFrom-Json
            if ($j.architecture) { $meta.Arch = [string]$j.architecture }
            if ($j.bucket) { $meta.Bucket = [string]$j.bucket }
        } catch { }
        if ($meta.Arch) { break }
    }
    return $meta
}

function Get-FileHashString {
    param([string]$Path)
    try {
        $sha = [System.Security.Cryptography.SHA256]::Create()
        $stream = [IO.File]::OpenRead($Path)
        try { return [Convert]::ToBase64String($sha.ComputeHash($stream)) }
        finally { $stream.Dispose(); $sha.Dispose() }
    } catch { return $null }
}

function Get-ScoopAppsFolder {
    # The folder Scoop uses for its own shortcuts ("Start Menu\Programs\Scoop Apps").
    try {
        $startMenu = [Environment]::GetFolderPath('StartMenu')
        if (-not $startMenu) { return $null }
        return (Join-Path (Join-Path $startMenu 'Programs') 'Scoop Apps')
    } catch { return $null }
}

function Get-ShortcutFolders {
    # Folders where Scoop (or a package installer) drops .lnk files: per-user and
    # machine-wide Start Menu, plus per-user and machine-wide Desktop.
    $folders = @()
    foreach ($name in @('StartMenu', 'CommonStartMenu', 'Desktop', 'CommonDesktopDirectory')) {
        try {
            $root = [Environment]::GetFolderPath($name)
            if ($root -and (Test-Path $root) -and -not ($folders -contains $root)) { $folders += $root }
        } catch {}
    }
    return $folders
}

function Get-ShortcutSnapshot {
    # Record every .lnk the user can see, with a content hash and a backup copy,
    # so a temporary install can be rolled back byte-for-byte.
    param([string]$BackupDir)
    $map = @{}
    $files = @()
    foreach ($root in (Get-ShortcutFolders)) {
        $files += Get-ChildItem $root -Recurse -File -Filter '*.lnk' -Force -ErrorAction SilentlyContinue |
            ForEach-Object { $_.FullName }
    }
    foreach ($f in $files) {
        if ($map.ContainsKey($f)) { continue }
        $hash = Get-FileHashString -Path $f
        if (-not $hash) { continue }
        $map[$f] = [PSCustomObject]@{ Hash = $hash; Backup = $null }
    }

    if ($BackupDir -and $map.Count -gt 0) {
        $n = 0
        foreach ($f in @($map.Keys)) {
            if (-not (Test-Path $BackupDir)) {
                New-Item -ItemType Directory -Path $BackupDir -Force -ErrorAction SilentlyContinue | Out-Null
            }
            $n++
            $copy = Join-Path $BackupDir "$n.lnk"
            try {
                Copy-Item -LiteralPath $f -Destination $copy -Force -ErrorAction Stop
                $map[$f].Backup = $copy
            } catch {}
        }
    }
    return $map
}

function Restore-ShortcutsAfterInstall {
    # Remove shortcuts a temporary install created in the real Start Menu /
    # Desktop, and restore any pre-existing shortcut it overwrote. New shortcuts
    # are moved into the cache dir so they remain inspectable. Runs after the
    # Scoop Apps folder has been restored, so untouched shortcuts simply hash
    # the same as their snapshot and are left alone.
    # Returns the number of shell shortcuts that were affected.
    param(
        $Before,
        [string]$DestDir
    )
    if ($null -eq $Before) { return 0 }
    $affected = 0

    foreach ($root in (Get-ShortcutFolders)) {
        $files = @(Get-ChildItem $root -Recurse -File -Filter '*.lnk' -Force -ErrorAction SilentlyContinue |
            ForEach-Object { $_.FullName })
        foreach ($f in $files) {
            $hash = Get-FileHashString -Path $f
            if ($Before.ContainsKey($f)) {
                # Pre-existing shortcut: only act when its target was rewritten.
                # If it cannot be hashed right now, leave it alone.
                if (-not $hash -or $hash -eq $Before[$f].Hash) { continue }
                $backup = $Before[$f].Backup
                if ($backup -and (Test-Path $backup)) {
                    try {
                        Copy-Item -LiteralPath $backup -Destination $f -Force -ErrorAction Stop
                        $affected++
                        if ($VERBOSE) { Write-Host "[verbose] Restored pre-existing shortcut: $f" }
                        continue
                    } catch {}
                }
            }

            # New shortcut: get it out of the user's menus. Without a DestDir
            # (the root is about to be deleted) it is simply removed.
            $affected++

            if (-not $DestDir) {
                Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue
                if ($VERBOSE) { Write-Host "[verbose] Removed shortcut from real menus: $f" }
                continue
            }
            New-Item -ItemType Directory -Path $DestDir -Force -ErrorAction SilentlyContinue | Out-Null
            $leaf = [IO.Path]::GetFileName($f)
            $dest = Join-Path $DestDir $leaf
            if (Test-Path $dest) {
                $dest = Join-Path $DestDir ("{0}-{1}.lnk" -f [IO.Path]::GetFileNameWithoutExtension($leaf), [guid]::NewGuid().ToString('N').Substring(0, 8))
            }
            try {
                Move-Item -LiteralPath $f -Destination $dest -Force -ErrorAction Stop
                if ($VERBOSE) { Write-Host "[verbose] Removed shortcut from real menus: $f" }
            } catch {
                Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue
            }
        }
    }

    Remove-EmptyScoopAppsFolders

    return $affected
}

# ============================================================================
# Transactional install: rollback on any failure
# ============================================================================

function New-InstallJournal {
    # Everything a temporary install must undo if it does not finish: the
    # cache root it created, whether the Start Menu folder was moved aside, the
    # shortcut/env/PATH snapshots and where shortcut backups live. Install-Package
    # fills it in as it goes and Rollback-InstallJournal replays it in reverse.
    param(
        [string]$CacheDir,
        [bool]$CreatedRoot,
        [string]$DestDir
    )
    return [PSCustomObject]@{
        CacheDir       = $CacheDir
        CreatedRoot    = $CreatedRoot
        KeepRoot       = $false
        DestDir        = $DestDir
        ScoopAppsState = $null
        ShortcutBefore = $null
        UserEnvBefore  = $null
        MachinePath    = $null
        EnvVars        = $null
        ScoopEnv       = $null
        OutputFiles    = @()
        Steps          = @()
    }
}

function Rollback-InstallJournal {
    # Undo a temporary install in reverse order, each step guarded so one
    # failure cannot skip the rest. Never throws: a rollback that dies half
    # way would be worse than the failure it is cleaning up.
    param($Journal)
    if (-not $Journal) { return }

    # 1. Process environment back to the caller's.
    if ($Journal.ScoopEnv) {
        try {
            $env:SCOOP = $Journal.ScoopEnv.SCOOP
            $env:SCOOP_CACHE = $Journal.ScoopEnv.CACHE
            $env:SCOOP_CACHE_DIR = $Journal.ScoopEnv.CACHE_DIR
            $env:XDG_CONFIG_HOME = $Journal.ScoopEnv.XDG
            foreach ($k in @($Journal.EnvVars.Keys)) {
                [Environment]::SetEnvironmentVariable($k, $Journal.EnvVars[$k], 'Process')
            }
        } catch {}
    }

    # 2. Persistent environment (HKCU\Environment) and machine PATH.
    if ($Journal.UserEnvBefore) {
        try {
            $n = Restore-UserEnvFromSnapshot -Snapshot $Journal.UserEnvBefore
            if ($n -gt 0 -and $VERBOSE) { Write-Host "[verbose] Rollback: restored $n persistent environment value(s)" }
        } catch {}
    }
    if ($null -ne $Journal.MachinePath) {
        try {
            $cur = [Environment]::GetEnvironmentVariable('Path', 'Machine')
            if ($cur -ne $Journal.MachinePath) {
                [Environment]::SetEnvironmentVariable('Path', $Journal.MachinePath, 'Machine')
                if ($VERBOSE) { Write-Host "[verbose] Rollback: restored machine PATH" }
            }
        } catch {}
    }

    # 3. The real "Scoop Apps" folder must come back before shortcuts are
    #    compared, or the junction still hides the user's own shortcuts.
    if ($Journal.ScoopAppsState) {
        try { Restore-ScoopAppsFolder -State $Journal.ScoopAppsState } catch {}
    }
    if ($Journal.ShortcutBefore) {
        # Shortcuts the aborted install created are taken out of the menus
        # either way. They are only parked in the root's `shortcuts` store when
        # that root survives (it pre-existed); when this run created the root it
        # is deleted a moment later in step 5, so parking them there would only
        # produce files that vanish with it.
        $shortcutDest = if ($Journal.CreatedRoot -and -not $Journal.KeepRoot) { $null } else { $Journal.DestDir }
        try {
            $n = Restore-ShortcutsAfterInstall -Before $Journal.ShortcutBefore -DestDir $shortcutDest
            if ($n -gt 0 -and -not $SILENT) { Write-Host "[scoopx] Rolled back $n Start Menu/Desktop shortcut(s)." }
        } catch {}
    }
    try { Remove-Item -LiteralPath (Join-Path $Journal.CacheDir 'shortcuts-backup') -Recurse -Force -ErrorAction SilentlyContinue } catch {}

    # 4. Temporary files.
    foreach ($f in @($Journal.OutputFiles)) {
        try { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue } catch {}
    }

    # 5. The cache root, but only when this run created it: an existing
    #    root may hold a working install of another version.
    if ($Journal.CreatedRoot -and $Journal.CacheDir -and -not $Journal.KeepRoot) {
        try {
            if (Test-Path -LiteralPath $Journal.CacheDir) {
                Remove-CacheRoot -Path $Journal.CacheDir
                if ($VERBOSE) { Write-Host "[verbose] Rollback: removed cache root $($Journal.CacheDir)" }
            }
        } catch {}
    }
}

function Get-RealScoopDownloadCache {
    # Where the real Scoop keeps downloaded archives: cache_path from
    # ~/.config/scoop/config.json, else <scoop>\cache. $null when neither
    # exists, which leaves scoopx's own download cache in charge.
    param([string]$ScoopRoot)
    if (-not $ScoopRoot) { return $null }
    $cfgPath = Join-Path $env:USERPROFILE '.config\scoop\config.json'
    if (Test-Path -LiteralPath $cfgPath) {
        try {
            $cfg = Get-Content -LiteralPath $cfgPath -Raw -ErrorAction SilentlyContinue | ConvertFrom-Json
            if ($cfg.cache_path) { return $cfg.cache_path }
        } catch { }
    }
    $candidate = Join-Path $ScoopRoot 'cache'
    if (Test-Path -LiteralPath $candidate) { return $candidate }
    return $null
}

function Connect-CacheRootBuckets {
    # Install and upgrade both run Scoop with $env:SCOOP pointed at the cache
    # root, and Scoop resolves a manifest from <root>\buckets. Fill that folder
    # with one junction per real bucket, so the root sees exactly the manifests
    # the caller's own Scoop does.
    param([string]$CacheDir)
    $scoopReal = Get-RealScoopRoot
    if (-not $CacheDir -or -not $scoopReal) { return }
    $realBuckets = Join-Path $scoopReal 'buckets'
    if (-not (Test-Path -LiteralPath $realBuckets)) { return }
    $toolBuckets = Join-Path $CacheDir 'buckets'
    New-Item -ItemType Directory -Path $toolBuckets -Force -ErrorAction SilentlyContinue | Out-Null
    foreach ($dir in @(Get-ChildItem -LiteralPath $realBuckets -Directory -Force -ErrorAction SilentlyContinue)) {
        $target = Join-Path $toolBuckets $dir.Name
        if (Test-Path -LiteralPath $target) { continue }
        New-Item -ItemType Junction -Path $target -Target $dir.FullName -Force -ErrorAction SilentlyContinue | Out-Null
    }
}

function Invoke-ScoopInCacheRoot {
    # Run one Scoop command with $env:SCOOP pointed at a throwaway root and keep
    # its side effects there: the real "Scoop Apps" folder is moved aside for the
    # unpack step (and only once the archives are on disk), the user's persistent
    # environment and the machine PATH are restored afterwards, and shortcuts
    # written into the real menus are pulled back into the cache.
    #
    # Shared by Install-Package (`scoop install`) and Invoke-Upgrade
    # (`scoop update`): both unpack into a root and both would leak the same
    # Start Menu / environment changes without this isolation.
    #
    # The journal is filled in as the run proceeds, so a caller that does not
    # reach its success mark can undo the side effects with
    # Rollback-InstallJournal. Returns the exit code and captured output; never
    # writes to the pipeline beyond that object.
    param(
        [string]$CacheDir,
        [string[]]$ScoopArgs,
        $Journal,
        [string]$PkgSpec,
        [string]$PkgName,
        [string]$Arch,
        [string]$DownloadCache,
        [string]$ConfigHome,
        [switch]$Predownload
    )
    $result = [PSCustomObject]@{ ExitCode = 1; Output = @(); Downloaded = $false }
    if (-not $CacheDir -or -not $ScoopArgs -or $ScoopArgs.Count -eq 0) { return $result }
    if (-not $Journal) {
        $Journal = New-InstallJournal -CacheDir $CacheDir -CreatedRoot $false -DestDir (Join-Path $CacheDir 'shortcuts')
    }

    $tmpOut = Join-Path $env:TEMP "scoopx_out_$([guid]::NewGuid().ToString('N').Substring(0,8)).txt"
    $origScoop = $env:SCOOP
    $origScoopCache = $env:SCOOP_CACHE
    $origScoopCacheDir = $env:SCOOP_CACHE_DIR
    $origUserEnv = Get-UserEnvSnapshot
    $origMachinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $origConfigHome = $env:XDG_CONFIG_HOME
    $Journal.ScoopEnv = [PSCustomObject]@{ SCOOP = $origScoop; CACHE = $origScoopCache; CACHE_DIR = $origScoopCacheDir; XDG = $origConfigHome }
    $Journal.EnvVars = @{}
    foreach ($k in @((Get-ChildItem Env: | Where-Object { $_.Name -like 'PATH*' -or $_.Name -like '*_PATH' }).Name)) {
        $Journal.EnvVars[$k] = [Environment]::GetEnvironmentVariable($k, 'Process')
    }
    $Journal.UserEnvBefore = $origUserEnv
    $Journal.MachinePath = $origMachinePath
    $Journal.OutputFiles = @($tmpOut, "$tmpOut.err")

    $proc = $null
    $shortcutBefore = $null
    $scoopAppsState = $null
    try {
        $env:SCOOP = $CacheDir
        if ($DownloadCache) {
            New-Item -ItemType Directory -Path $DownloadCache -Force -ErrorAction SilentlyContinue | Out-Null
            $env:SCOOP_CACHE = $DownloadCache
            $env:SCOOP_CACHE_DIR = $DownloadCache
        }
        # Redirect Scoop's config only when the caller prepared a copy (the
        # upgrade path, so `scoop update` does not self-update); installs keep
        # the user's own config as before.
        if ($ConfigHome) { $env:XDG_CONFIG_HOME = $ConfigHome }

        if ($Predownload) {
            # Download first. `scoop install` would download, unpack and then
            # create shortcuts, so moving the Start Menu folder before it
            # started kept the real folder aside for the whole download - and a
            # slow mirror or a retry made that window minutes long. Fetching the
            # archives here means the redirection below only covers the
            # unpack/install step.
            $downloadOut = "$tmpOut.dl"
            $result.Downloaded = Invoke-ScoopDownload -PkgSpec $PkgSpec -PkgName $PkgName -Arch $Arch -OutPath $downloadOut
            Remove-Item $downloadOut, "$downloadOut.err" -Force -ErrorAction SilentlyContinue
        }

        $shortcutBefore = Get-ShortcutSnapshot -BackupDir (Join-Path $CacheDir 'shortcuts-backup')
        $Journal.ShortcutBefore = $shortcutBefore

        # Only touch the user's Start Menu when the bytes are already here. If
        # the pre-download did not succeed (a manifest type `scoop download`
        # rejects, a proxy, a retry), the install is left to download on its own
        # and the real folder is not moved at all: the shortcut
        # snapshot/rollback pass then takes the new .lnk files out of the real
        # menus afterwards. A little Start Menu flicker is a much smaller
        # problem than a folder that is gone while a download runs.
        if (-not $Predownload -or $result.Downloaded) {
            $scoopAppsState = Redirect-ScoopAppsFolder -CacheDir $CacheDir
        } elseif ($VERBOSE) {
            Write-Host "[verbose] Not moving 'Scoop Apps': the download is not finished yet" -ForegroundColor Yellow
        }
        $Journal.ScoopAppsState = $scoopAppsState
        $proc = Start-Process -FilePath (Get-ShellExe) `
            -ArgumentList @('-NoProfile', '-Command', ('scoop ' + ($ScoopArgs -join ' '))) `
            -NoNewWindow -Wait -RedirectStandardOutput $tmpOut -RedirectStandardError "$tmpOut.err" -PassThru
    } finally {
        Restore-ScoopAppsFolder -State $scoopAppsState
        $env:SCOOP = $origScoop
        $env:SCOOP_CACHE = $origScoopCache
        $env:SCOOP_CACHE_DIR = $origScoopCacheDir
        $env:XDG_CONFIG_HOME = $origConfigHome

        $currentMachinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
        if ($currentMachinePath -ne $origMachinePath) {
            try {
                [Environment]::SetEnvironmentVariable('Path', $origMachinePath, 'Machine')
                if ($VERBOSE) { Write-Host "[verbose] Restored machine PATH (scoop modified it)" }
            } catch {
                if ($VERBOSE) { Write-Host "[verbose] Could not restore machine PATH: $($_.Exception.Message)" -ForegroundColor Yellow }
            }
        }
        $envRestored = Restore-UserEnvFromSnapshot -Snapshot $origUserEnv
        if ($envRestored -gt 0 -and $VERBOSE) {
            Write-Host "[verbose] Restored $envRestored persistent environment value(s)"
        }
        if ($null -ne $shortcutBefore) {
            $affectedShortcuts = Restore-ShortcutsAfterInstall -Before $shortcutBefore -DestDir (Join-Path $CacheDir 'shortcuts')
            if ($affectedShortcuts -gt 0 -and -not $SILENT) {
                Write-Host "`r[scoopx] Reverted $affectedShortcuts Start Menu/Desktop shortcut(s).              "
            }
        }
        Remove-Item (Join-Path $CacheDir 'shortcuts-backup') -Recurse -Force -ErrorAction SilentlyContinue
    }

    $result.Output = @()
    if (Test-Path -LiteralPath $tmpOut) { $result.Output += @(Get-Content -LiteralPath $tmpOut) }
    if (Test-Path -LiteralPath "$tmpOut.err") { $result.Output += @(Get-Content -LiteralPath "$tmpOut.err") }
    Remove-Item $tmpOut, "$tmpOut.err" -Force -ErrorAction SilentlyContinue
    $result.ExitCode = if ($proc) { $proc.ExitCode } else { 1 }
    return $result
}

function Install-Package {
    param(
        [string]$PkgSpec,
        [string]$PkgName
    )

    # --cached-only is the read-only mode a launcher uses: answer from the cache
    # or fail, and never enter the transaction below (it takes the global mutex
    # and may run `scoop install`, i.e. download). A launcher that presses Enter
    # must not wait 120 s on another run's lock or stall on the network.
    if ($CACHED_ONLY) {
        $parsedSpec = Get-PackageSpec -Spec $PkgSpec
        $cachedRoot = Resolve-CachedPackageRoot -Package $parsedSpec.Name -Version $parsedSpec.Version -Arch $SCOOP_ARCH
        if ($cachedRoot) {
            if ($VERBOSE) { Write-Host "[verbose] --cached-only: reusing $cachedRoot" -ForegroundColor Cyan }
            return $cachedRoot
        }
        Write-Host "ERROR: '$PkgSpec' is not in the scoopx cache and --cached-only was given." -ForegroundColor Red
        Write-Host "  Cache it once without --cached-only, or drop the switch:" -ForegroundColor Yellow
        Write-Host "    scoopx --from $PkgSpec <bin>" -ForegroundColor Yellow
        return $null
    }

    if (-not $SILENT -and -not $JSON_OUT) { Write-Host -NoNewline "`r[scoopx] Installing $PkgName temporarily...                                    " }
    # The whole install is a transaction: the journal and the lock are taken
    # before any work, so every exit path - scoop erroring out, a download
    # timeout, a partial unpack, an exception anywhere below - is rolled back
    # by the finally at the end of this function. The lock comes first because
    # this run moves Start Menu folders, persistent env vars, index.json and
    # cache roots, all of which another run may be touching at the same time.
    $cacheJournal = New-InstallJournal -CacheDir $null -CreatedRoot $false -DestDir $null
    if ($NO_CLEANUP) { $cacheJournal.KeepRoot = $true }
    $null = Enter-ScoopxLock
    $installCompleted = $false
    try {

    # A previous run that died between the rename and the restore left the real
    # "Scoop Apps" folder under a backup name. Put it back before doing anything
    # else, so this run cannot stack another rename on top of it.
    Repair-ScoopAppsFolder -Folder (Get-ScoopAppsFolder)

    # Find real scoop home
    $scoopReal = $null
    if ($env:SCOOP -and (Test-Path (Join-Path $env:SCOOP 'shims\scoop.cmd'))) {
        $scoopReal = $env:SCOOP
    }
    if (-not $scoopReal) {
        $userScoop = Join-Path $env:USERPROFILE 'scoop'
        if (Test-Path (Join-Path $userScoop 'shims\scoop.cmd')) { $scoopReal = $userScoop }
    }
    if (-not $scoopReal) {
        Write-Host "ERROR: scoop not found. Install: https://scoop.sh"
        return $null
    }

    # Resolve real scoop's download cache dir
    $realCache = Get-RealScoopDownloadCache -ScoopRoot $scoopReal

    # Ensure data directories
    New-Item -ItemType Directory -Path (Join-Path $SCOOPX_DATA 'cache') -Force -ErrorAction SilentlyContinue | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $SCOOPX_DATA 'persist') -Force -ErrorAction SilentlyContinue | Out-Null

    # Parse package spec
    $parsed = Get-PackageSpec -Spec $PkgSpec

    # Detect architecture
    $arch = if ($SCOOP_ARCH) { $SCOOP_ARCH } else { 'unknown' }

    # Calculate hash
    $hash = Get-CacheDirHash -Package $parsed.Name -PackageVersion $parsed.Version -Arch $arch

    $cacheDir = Join-Path $SCOOPX_DATA "cache\$hash"
    $cacheIdxPath = Join-Path $SCOOPX_DATA 'index.json'

    # Initialize index
    if (-not (Test-Path $cacheIdxPath)) {
        @{ version = 1; entries = @{} } | ConvertTo-Json -Depth 5 | Set-Content $cacheIdxPath -Encoding UTF8
    }
    $idx = Get-Content $cacheIdxPath -Raw | ConvertFrom-Json
    if (-not $idx.entries) { $idx | Add-Member -NotePropertyName entries -NotePropertyValue @{} -Force }

    # Detect arch and read manifest from real scoop's buckets
    $m = $null
    if ($scoopReal) {
        $realBuckets = Join-Path $scoopReal 'buckets'
        $manifestFile = Get-ChildItem $realBuckets -Recurse -Filter "$($parsed.Name).json" -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($manifestFile) { $m = Get-Content $manifestFile.FullName -Raw | ConvertFrom-Json }
    }
    if ($arch -eq 'unknown' -and $m) { $arch = Detect-Arch -Manifest $m }

    # Determine version for hash: @latest uses manifest version, specific version uses that, no version stays null
    $hashVersion = $parsed.Version
    if ((-not $hashVersion) -and $m -and $m.version) {
        if ($PkgSpec -match '@latest$') { $hashVersion = $m.version }
    }

    # Recalculate hash with resolved arch and version
    $hash = Get-CacheDirHash -Package $parsed.Name -PackageVersion $hashVersion -Arch $arch
    $cacheDir = Join-Path $SCOOPX_DATA "cache\$hash"

    # Check cache hit (skip when --isolated to force fresh install).
    # The cached copy must actually contain the package, otherwise a previous
    # failed or partial install is retried instead of reused.
    $cachedPkgDir = Join-Path (Join-Path $cacheDir 'apps') $parsed.Name
    $cacheHit = (-not $ISOLATED) -and (Test-Path $cacheDir) -and (-not $NO_CACHE) -and (Test-PackageInstalled -PkgDir $cachedPkgDir)

    # The key is a hash of the name/version/arch, so a root can exist under a key
    # this run would not compute: older keys kept the package's on-disk casing
    # (`Aria2` vs `aria2`) and index.json may drift. A root on disk that really
    # holds the package wins over creating a second copy of it.
    if (-not $cacheHit -and -not $ISOLATED -and -not $NO_CACHE) {
        $existingKey = Resolve-ExistingCacheRoot -Package $parsed.Name -Version $hashVersion -Arch $arch
        if ($existingKey -and ($existingKey -ne $hash)) {
            $existingDir = Join-Path $SCOOPX_DATA "cache\$existingKey"
            if (Test-PackageInstalled -PkgDir (Join-Path (Join-Path $existingDir 'apps') $parsed.Name)) {
                if ($VERBOSE) { Write-Host "[verbose] Reusing existing cache root $existingKey for $($parsed.Name) (key would be $hash)" -ForegroundColor Cyan }
                $hash = $existingKey
                $cacheDir = $existingDir
                $cachedPkgDir = Join-Path (Join-Path $cacheDir 'apps') $parsed.Name
                $cacheHit = $true
            }
        }
    }

    if ($VERBOSE -and (Test-Path $cacheDir) -and -not $cacheHit) {
        Write-Host "[verbose] Cache entry exists but package is missing/incomplete: $cachedPkgDir (reinstalling)" -ForegroundColor Yellow
    }

    # Now that the final root and key are known, fill in the journal. Everything
    # below runs inside the transaction opened at the top of this function.
    # A root that did not exist when the run started is the only one rollback
    # may delete: an existing root can hold a working install of its own.
    $cacheDirExisted = Test-Path -LiteralPath $cacheDir
    $cacheJournal.CacheDir = $cacheDir
    $cacheJournal.CreatedRoot = -not $cacheDirExisted
    $cacheJournal.DestDir = Join-Path $cacheDir 'shortcuts'



    # Junction real scoop's apps/persist/cache (unless --isolated)
    $cacheApps = Join-Path $cacheDir 'apps'
    $cachePersist = Join-Path $cacheDir 'persist'
    $cacheDownloads = Join-Path $cacheDir 'cache'

    # Always ensure apps dir exists as a plain directory (not junction)
    if (Test-Path $cacheApps) {
        if ((Get-Item $cacheApps).Attributes -band [IO.FileAttributes]::ReparsePoint) {
            Remove-Junction -Path $cacheApps
            New-Item -ItemType Directory -Path $cacheApps -Force -ErrorAction SilentlyContinue | Out-Null
            if ($VERBOSE) { Write-Host "[verbose] Removed apps junction" }
        }
    } else {
        New-Item -ItemType Directory -Path $cacheApps -Force -ErrorAction SilentlyContinue | Out-Null
    }

    if ($ISOLATED) {
        if ((Test-Path $cachePersist) -and ((Get-Item $cachePersist).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            Remove-Junction -Path $cachePersist
            New-Item -ItemType Directory -Path $cachePersist -Force -ErrorAction SilentlyContinue | Out-Null
            if ($VERBOSE) { Write-Host "[verbose] Removed persist junction (isolated)" }
        }
        if ((Test-Path $cacheDownloads) -and ((Get-Item $cacheDownloads).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            Remove-Junction -Path $cacheDownloads
            New-Item -ItemType Directory -Path $cacheDownloads -Force -ErrorAction SilentlyContinue | Out-Null
            if ($VERBOSE) { Write-Host "[verbose] Removed cache junction (isolated)" }
        }
    } else {
        $realPersist = Join-Path $scoopReal 'persist'
        $cachePersist = Join-Path $cacheDir 'persist'
        if ((Test-Path $realPersist) -and (-not (Test-Path $cachePersist))) {
            New-Item -ItemType Junction -Path $cachePersist -Target $realPersist -Force -ErrorAction SilentlyContinue | Out-Null
            if ($VERBOSE) { Write-Host "[verbose] Junctioned persist -> $realPersist" }
        }
        if ($realCache -and (Test-Path $realCache) -and (-not (Test-Path $cacheDownloads))) {
            New-Item -ItemType Junction -Path $cacheDownloads -Target $realCache -Force -ErrorAction SilentlyContinue | Out-Null
            if ($VERBOSE) { Write-Host "[verbose] Junctioned cache -> $realCache" }
        }
    }

    if ($cacheHit) {
        if ($VERBOSE) { Write-Host "[verbose] Cache hit: $hash ($($parsed.Name) $arch)" }

        # A hit can come from a root index.json has not recorded yet (adopted by
        # Resolve-ExistingCacheRoot, or an old unindexed root). The disk is the
        # truth, so write the derived metadata back instead of leaving the index
        # blind to a root `cache purge`/`verify` would then report as unknown.
        $diskMeta = Get-CacheRootMetadata -Root $cacheDir -Package $parsed.Name
        $idxEntry = $idx.entries.PSObject.Properties[$hash]
        if (-not $idxEntry -or -not $idxEntry.Value.version -or -not $idxEntry.Value.arch) {
            $entry = [ordered]@{
                package   = $parsed.Name
                version   = $(if ($diskMeta.Version) { $diskMeta.Version } else { $hashVersion })
                arch      = $(if ($diskMeta.Arch) { $diskMeta.Arch } else { $(if ($arch -ne 'unknown') { $arch } else { $null }) })
                installed = $(if ($diskMeta.Installed) { $diskMeta.Installed } else { (Get-Date -Format o) })
            }
            if ($diskMeta.Bucket) { $entry.bucket = $diskMeta.Bucket }
            $idx.entries | Add-Member -NotePropertyName $hash -NotePropertyValue $entry -Force
            $idx | ConvertTo-Json -Depth 5 | Set-Content $cacheIdxPath -Encoding UTF8
            if ($VERBOSE) { Write-Host "[verbose] Indexed existing root $hash ($($entry.version) $($entry.arch))" }
        }

        $pkgDir = Join-Path (Join-Path $cacheDir 'apps') $parsed.Name
        $current = Join-Path $pkgDir 'current'
        if (Test-Path $current) {
            $curItem = Get-Item $current -Force -ErrorAction SilentlyContinue
            if ($curItem -and ($curItem.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                if (-not (Test-Path $current -ErrorAction SilentlyContinue)) {
                    Remove-Junction -Path $current
                    $current = $null
                }
            }
        } else {
            $current = $null
        }
        if (-not $current -and (Test-Path $pkgDir)) {
            $verDir = Get-ChildItem $pkgDir -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'current' } | Select-Object -First 1
            if ($verDir) {
                New-Item -ItemType Junction -Path (Join-Path $pkgDir 'current') -Target $verDir.FullName -Force -ErrorAction SilentlyContinue | Out-Null
            }
        }

        # m is already loaded from real scoop's buckets earlier
    }
    else {
        if ($VERBOSE) { Write-Host "[verbose] Cache miss: $hash ($($parsed.Name) $arch)" }

        # Clean stale package dirs
        $stalePkg = Join-Path $cacheApps $parsed.Name
        if (Test-Path $stalePkg) {
            Remove-Item $stalePkg -Recurse -Force -ErrorAction SilentlyContinue
            if (Test-Path $stalePkg) { cmd /c rmdir /s /q $stalePkg 2>$null }
            if ($VERBOSE) { Write-Host "[verbose] Cleaned stale package dir" }
        }

        # Junction real buckets (for manifest resolution)
        Connect-CacheRootBuckets -CacheDir $cacheDir

        # Remove apps junction before scoop install so it installs locally
        if ((Test-Path $cacheApps) -and ((Get-Item $cacheApps).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            Remove-Junction -Path $cacheApps
            New-Item -ItemType Directory -Path $cacheApps -Force -ErrorAction SilentlyContinue | Out-Null
        }

        # Flatten dependencies: pre-place already-installed copies in apps\ as
        # junctions, so `scoop install` sees them as installed and skips its own
        # duplicate copies (see Add-ReusedDependencies).
        if (-not $SCOOP_INDEP -and ($DEPS_MODE -ne 'none')) {
            $reused = Add-ReusedDependencies -CacheDir $cacheDir -PkgSpec $PkgSpec -PackageName $parsed.Name -Mode $DEPS_MODE -ScoopRoot $scoopReal
            if ($reused.Count -gt 0 -and -not $SILENT) {
                Write-Host "`r[scoopx] Reusing $($reused.Count) installed dependenc$(if ($reused.Count -eq 1) {'y'} else {'ies'}): $($reused -join ', ')              "
            }
        }
        # Check if package already installed in real scoop — copy instead of re-downloading
        $realPkgDir = Join-Path (Join-Path $scoopReal 'apps') $parsed.Name
        if (Test-Path $realPkgDir) {
            $hasContent = Get-ChildItem $realPkgDir -Directory -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -ne 'current' } |
                Select-Object -First 1
            if ($hasContent) {
                if ($VERBOSE) { Write-Host "[verbose] Found in real scoop, will copy to cache dir" }
                $alreadyInstalled = $true
                $LASTEXITCODE = 0
            }
        }
        if (-not $alreadyInstalled) {
            # Build scoop install command
            $scoopArgs = @('install')
            if ($SCOOP_INDEP) { $scoopArgs += '--independent' }
            if ($SCOOP_SKIP_HASH) { $scoopArgs += '--skip-hash-check' }
            if ($SCOOP_NO_UPDATE) { $scoopArgs += '--no-update-scoop' }
            if ($SCOOP_ARCH) { $scoopArgs += '--arch'; $scoopArgs += $SCOOP_ARCH }
            if ($PkgSpec) { $scoopArgs += $PkgSpec } else { $scoopArgs += $PkgName }

            # Everything Scoop does to the root happens inside the shared
            # helper, which also holds the Start Menu/env isolation, so the
            # upgrade path (`scoop update`) reuses exactly this code.
            $downloadCacheDir = if ($ISOLATED) { Join-Path $cacheDir 'cache' } else { if ($realCache) { $realCache } else { Join-Path $SCOOPX_DATA 'cache' } }
            $run = Invoke-ScoopInCacheRoot -CacheDir $cacheDir -ScoopArgs $scoopArgs -Journal $cacheJournal `
                -PkgSpec $PkgSpec -PkgName $PkgName -Arch $SCOOP_ARCH -DownloadCache $downloadCacheDir -Predownload
            $scoopOutput = @($run.Output)
            $LASTEXITCODE = $run.ExitCode

            # If scoop says already installed, note that the cached copy comes from real scoop
            $alreadyInstalled = $scoopOutput | Where-Object { $_ -match 'already installed' }
            if ($alreadyInstalled -and $scoopReal) {
                $realPkgDir = Join-Path (Join-Path $scoopReal 'apps') $parsed.Name
                if (Test-Path $realPkgDir -and $VERBOSE) {
                    Write-Host "[verbose] Scoop says already installed, will copy from real scoop" -ForegroundColor Cyan
                }
            }
        }

        if ($LASTEXITCODE -eq 0) {
            if ($arch -eq 'unknown' -and $m) { $arch = Detect-Arch -Manifest $m }

            # Update hashVersion from manifest if it was resolved during install
            if ((-not $hashVersion) -and $m -and $m.version) {
                if ($PkgSpec -match '@latest$') { $hashVersion = $m.version }
            }

            $hash = Get-CacheDirHash -Package $parsed.Name -PackageVersion $hashVersion -Arch $arch
            $correctCacheDir = Join-Path $SCOOPX_DATA "cache\$hash"

            if ($correctCacheDir -ne $cacheDir) {
                if (Test-Path $correctCacheDir) {
                    Remove-Item $cacheDir -Recurse -Force -ErrorAction SilentlyContinue
                    if (Test-Path $cacheDir) { cmd /c rmdir /s /q $cacheDir 2>$null }
                } else {
                    Move-Item $cacheDir $correctCacheDir -Force -ErrorAction SilentlyContinue
                }
                $cacheDir = $correctCacheDir
                $cacheApps = Join-Path $cacheDir 'apps'
                if (-not (Test-Path $cacheApps)) {
                    New-Item -ItemType Directory -Path $cacheApps -Force -ErrorAction SilentlyContinue | Out-Null
                }
            }

            # Record the real installed version/arch read from the disk, not just
            # whatever the spec resolved to: the key deliberately ignores the
            # version, so index.json is the only place the version is kept.
            $diskMeta = Get-CacheRootMetadata -Root $cacheDir -Package $parsed.Name
            $entry = [ordered]@{
                package   = $parsed.Name
                version   = $(if ($diskMeta.Version) { $diskMeta.Version } else { $hashVersion })
                arch      = $(if ($diskMeta.Arch) { $diskMeta.Arch } else { $(if ($arch -ne 'unknown') { $arch } else { $null }) })
                installed = $(if ($diskMeta.Installed) { $diskMeta.Installed } else { (Get-Date -Format o) })
            }
            if ($diskMeta.Bucket) { $entry.bucket = $diskMeta.Bucket }
            $idx.entries | Add-Member -NotePropertyName $hash -NotePropertyValue $entry -Force
            $idx | ConvertTo-Json -Depth 5 | Set-Content $cacheIdxPath -Encoding UTF8
            if ($VERBOSE) { Write-Host "[verbose] Cached: $hash ($($parsed.Name) $($entry.version) $($entry.arch))" }
        } elseif (-not $alreadyInstalled) {
            # scoop install failed (download timeout, hash mismatch, ...): show
            # scoop's own error instead of pretending the install succeeded
            Write-Host ""
            Write-Host "[scoopx] ERROR: scoop failed to install '$PkgSpec'." -ForegroundColor Red
            foreach ($line in $scoopOutput) { if ($line) { Write-Host "  $line" } }
            Write-Host "[scoopx] Nothing was installed. Fix the problem above and run again." -ForegroundColor Red
            # The finally rolls the run back; do not also delete the root here.
            return $null
        }
    }

    # Record env_add
    $envAddPath = Join-Path $cacheDir 'env_add.json'
    if ($m -and $m.env_add) {
        $envAdd = @{}
        foreach ($prop in $m.env_add.PSObject.Properties) { $envAdd[$prop.Name] = $prop.Value }
        $envAdd | ConvertTo-Json -Depth 3 | Set-Content $envAddPath -Encoding UTF8
        if ($VERBOSE) { Write-Host "[verbose] Recorded env_add: $($envAdd.Keys -join ', ')" }
    }

    # If scoop said already installed, copy from real scoop (after all hash calculations)
    if ($alreadyInstalled -and $scoopReal) {
        $realPkgDir = Join-Path (Join-Path $scoopReal 'apps') $parsed.Name
        if (Test-Path $realPkgDir) {
            $currentApps = Join-Path $cacheDir 'apps'
            if (-not (Test-Path $currentApps)) {
                New-Item -ItemType Directory -Path $currentApps -Force -ErrorAction SilentlyContinue | Out-Null
            }
            $destPkgDir = Join-Path $currentApps $parsed.Name
            if (-not (Test-Path $destPkgDir)) {
                Copy-Item $realPkgDir $destPkgDir -Recurse -Force -ErrorAction SilentlyContinue
                $current = Join-Path $destPkgDir 'current'
                $verDir = Get-ChildItem $destPkgDir -Directory | Where-Object { $_.Name -ne 'current' } | Select-Object -First 1
                if ($verDir -and -not (Test-Path $current)) {
                    New-Item -ItemType Junction -Path $current -Target $verDir.FullName -Force -ErrorAction SilentlyContinue | Out-Null
                }
                # Create shims from THIS package's manifest (not a random bucket manifest)
                $finalBuckets = Join-Path $cacheDir 'buckets'
                $manifest = Get-ChildItem $finalBuckets -Recurse -Filter "$($parsed.Name).json" -ErrorAction SilentlyContinue | Select-Object -First 1
                if ($manifest) { $m = Get-Content $manifest.FullName -Raw | ConvertFrom-Json }
                $shimDir = Join-Path $cacheDir 'shims'
                if ($m -and $m.bin) {
                    foreach ($binDef in (Get-ManifestBins -Manifest $m)) {
                        $src = Join-Path (Join-Path $destPkgDir 'current') $binDef.Exe
                        if (-not (Test-Path -LiteralPath $src)) {
                            $stem = (Get-PathLeafParts -Path $binDef.Exe).Stem
                            foreach ($c in @(
                                (Join-Path (Join-Path $destPkgDir 'current') "$stem.exe"),
                                (Join-Path (Join-Path $destPkgDir 'current') "$stem.cmd")
                            )) {
                                if (Test-Path -LiteralPath $c) { $src = $c; break }
                            }
                        }
                        if (Test-Path $src) {
                            if (-not (Test-Path $shimDir)) { New-Item -ItemType Directory -Path $shimDir -Force -ErrorAction SilentlyContinue | Out-Null }
                            $shimContent = "@echo off", "`"$src`" %*"
                            Set-Content (Join-Path $shimDir "$($binDef.Label).cmd") $shimContent -Encoding ASCII
                        }
                    }
                }
                if ($VERBOSE) { Write-Host "[verbose] Copied from real scoop to cache dir" }
            }
        }
    }

    # Only claim success when the package is actually present in the cache dir
    $finalPkgDir = Join-Path (Join-Path $cacheDir 'apps') $parsed.Name
    if (-not (Test-PackageInstalled -PkgDir $finalPkgDir)) {
        Write-Host ""
        Write-Host "[scoopx] ERROR: '$($parsed.Name)' was not installed into the cache:" -ForegroundColor Red
        Write-Host "  $finalPkgDir" -ForegroundColor Red
        if ($scoopOutput) {
            Write-Host "[scoopx] scoop reported:"
            foreach ($line in $scoopOutput) { if ($line) { Write-Host "  $line" } }
        }
        return $null
    }

    if (-not $SILENT -and -not $JSON_OUT) { Write-Host -NoNewline "`r[scoopx] Package installed.                                                   " }
    $installCompleted = $true
    return $cacheDir
    } finally {
        # Any exit that did not reach the success mark - scoop's own failure,
        # a partial unpack, an exception thrown by any step above - undoes the
        # run: shortcuts moved back out of the menus, shortcuts the install
        # overwrote restored from the snapshot, persistent env/PATH reverted,
        # temp files removed and a root this run created deleted.
        if (-not $installCompleted) { Rollback-InstallJournal -Journal $cacheJournal }
        Exit-ScoopxLock
    }
}

function Run-WithEnv {
    param(
        [string]$CacheDir,
        [scriptblock]$ScriptBlock
    )

    $env:SCOOP = $CacheDir
    $realCache = $null
    $scoopReal = if ($env:SCOOP_REAL) { $env:SCOOP_REAL } else { $null }
    if (-not $scoopReal) {
        $scoopCfgPath = Join-Path $env:USERPROFILE '.config\scoop\config.json'
        if (Test-Path $scoopCfgPath) {
            try {
                $scoopCfg = Get-Content $scoopCfgPath -Raw -ErrorAction SilentlyContinue | ConvertFrom-Json
                if ($scoopCfg.cache_path) { $realCache = $scoopCfg.cache_path }
                if ($scoopCfg.root_path) { $scoopReal = $scoopCfg.root_path }
            } catch {}
        }
    }
    if (-not $realCache -and $scoopReal) {
        $candidateCache = Join-Path $scoopReal 'cache'
        if (Test-Path $candidateCache) { $realCache = $candidateCache }
    }
    if (-not $realCache) {
        $userScoopCache = Join-Path $env:USERPROFILE 'scoop\cache'
        if (Test-Path $userScoopCache) { $realCache = $userScoopCache }
    }
    if ($ISOLATED) {
        $env:SCOOP_CACHE = Join-Path $CacheDir 'cache'
        $env:SCOOP_CACHE_DIR = Join-Path $CacheDir 'cache'
    } else {
        $downloadCacheDir = if ($realCache) { $realCache } else { Join-Path $SCOOPX_DATA 'cache' }
        $env:SCOOP_CACHE = $downloadCacheDir
        $env:SCOOP_CACHE_DIR = $downloadCacheDir
    }

    $envAddPath = Join-Path $CacheDir 'env_add.json'
    if (Test-Path $envAddPath) {
        $envAdd = Get-Content $envAddPath -Raw | ConvertFrom-Json
        foreach ($k in $envAdd.PSObject.Properties.Name) {
            $val = $envAdd.$k
            if ($val -is [array]) { $val = $val -join ';' }
            [Environment]::SetEnvironmentVariable($k, $val, 'Process')
        }
    }

    if ($VERBOSE) { Write-Host "[verbose] Run-WithEnv: Executing scriptblock" -ForegroundColor Yellow }
    & $ScriptBlock
    if ($VERBOSE) { Write-Host "[verbose] Run-WithEnv: Scriptblock completed, exit: $LASTEXITCODE" -ForegroundColor Yellow }
}

function Invoke-Default {
    if ($script:SCOOP_FROM) {
        if ($SHORTCUT) { Invoke-Shortcut; return }
        Invoke-InstallRun
        return
    }

    # Parse name@version from BIN
    $binName = $BIN
    $pkgSpec = $BIN
    if ($BIN -match '^(.+)@(.+)$') {
        $binName = $Matches[1]
        $pkgSpec = $BIN
    }

    # Try BIN as system command first (only if no @version)
    if (-not ($BIN -match '@')) {
        if ($VERBOSE) { Write-Host "[verbose] Trying Get-Command for '$BIN'" -ForegroundColor Yellow }
        $found = Get-Command $BIN -ErrorAction SilentlyContinue
        if ($found) {
            if ($VERBOSE) { Write-Host "[verbose] Found system cmd: $($found.Source)" -ForegroundColor Yellow }
            if ($VERBOSE) { Write-Host "[verbose] Invoking: & $BIN @BIN_ARGS ($($BIN_ARGS.Count) args)" -ForegroundColor Yellow }
            # A name found on PATH may be a Scoop shim, and a shim is itself a
            # console program that waits for the real exe - detaching it would
            # only hide the waiting in another console. So look at what it
            # points to before deciding. When the decision is to wait (a
            # console target, or --wait), the plain invocation is kept and the
            # shim can do its own job, environment included.
            $shim = $null
            $candidate = $null
            if ($found.CommandType -eq 'Application' -and $found.Source) {
                $shim = Resolve-ShimTarget -Path $found.Source
                $candidate = if ($shim) { $shim.Path } else { $found.Source }
            }
            # `scoopx <package> <bin> ...` also lands here whenever the package
            # name is itself on PATH (a Scoop shim), which is exactly the shape
            # that silently forwards <bin> to the program.
            Show-PackageBinMisreadHint -Name $BIN -Leading $BIN_ARGS -ExePath $candidate
            $launchPath = $null
            $launchArgs = $BIN_ARGS
            if ($LAUNCH_MODE -ne 'wait' -and $candidate) {
                # Same decision as Invoke-PackageBinary, so a shim that points at
                # `mpv.com` (a console wrapper of the GUI `mpv.exe`) behaves like
                # the cache path does.
                if (Test-DetachDecision -Path $candidate -Arguments $BIN_ARGS) {
                    $launchPath = $candidate
                    if ($shim) { $launchArgs = @($shim.Args) + $BIN_ARGS }
                    if ($VERBOSE) { Write-Host "[verbose] Launching detached: $candidate" -ForegroundColor Yellow }
                }
            }
            if ($launchPath) { Invoke-PackageBinary -Path $launchPath -Arguments $launchArgs }
            else { & $BIN @BIN_ARGS }
            if ($VERBOSE) { Write-Host "[verbose] Exit code: $LASTEXITCODE" -ForegroundColor Yellow }
            exit $LASTEXITCODE
        } else {
            if ($VERBOSE) { Write-Host "[verbose] Not found as system command" -ForegroundColor Yellow }
        }
    }

    # Not found as system command: treat as package name, run BIN from package

    # --cached-only never installs, so a bin name that is not a package name has
    # to resolve inside the cache instead of reaching `scoop install` (which is
    # what `scoopx aria2c` used to do: "Couldn't find manifest for 'aria2c'").
    # This is also what lets a launcher call `scoopx --cached-only <name>` with
    # the name it showed the user.
    if ($CACHED_ONLY) {
        $cachedPoint = Find-CachedEntryPoint -Name $binName
        if ($cachedPoint) {
            if ($VERBOSE) { Write-Host "[verbose] --cached-only: $binName -> $($cachedPoint.Path) ($($cachedPoint.Package))" -ForegroundColor Cyan }
            if (-not $SILENT) { Write-Host "`r[scoopx] Running $($cachedPoint.Name)...                                                   " }
            $pointArgs = @($cachedPoint.Args) + $BIN_ARGS
            Run-WithEnv -CacheDir $cachedPoint.Root -ScriptBlock { Invoke-PackageBinary -Path $cachedPoint.Path -Arguments $pointArgs }
            exit $LASTEXITCODE
        }
    }
    $script:SCOOP_FROM = $pkgSpec
    $pkg = $pkgSpec
    $binToRun = $binName

    $cacheDir = Install-Package -PkgSpec $pkg -PkgName $binName
    if (-not $cacheDir) { exit 1 }

    # Resolve the binary the same way --from does (manifest bin, shims, apps).
    # Use the parsed package name: $pkgName was never defined here, so the
    # manifest lookup and app dir resolution ran against $null and only worked
    # by falling back to a scan of every apps\ directory.
    $pkgName = (Get-PackageSpec -Spec $pkg).Name
    $manifest = Get-PackageManifest -PkgName $pkgName -CacheDir $cacheDir
    $appDir = Join-Path (Join-Path $cacheDir 'apps') $pkgName
    # The first word was taken as the package instead of as a bin (`scoopx 7zip
    # 7zfm ...`): the second word, which the caller meant as the bin, is about
    # to be handed to the package's sole entry as an argument.
    Show-PackageBinMisreadHint -Name $pkgName -Leading $BIN_ARGS -Manifest $manifest
    $resolved = Resolve-BinEntry -CacheDir $cacheDir -PkgName $pkgName -BinName $binToRun -Manifest $manifest

    if ($resolved) {
        $binPath = $resolved.Path
        $allArgs = @($resolved.Args) + $BIN_ARGS
        if ($VERBOSE) { Write-Host "[verbose] Binary: $binPath" -ForegroundColor Yellow }
        if ($VERBOSE) { Write-Host "[verbose] BIN_ARGS count: $($BIN_ARGS.Count)" -ForegroundColor Yellow }
        if ($VERBOSE) { Write-Host "[verbose] BIN_ARGS values: $($BIN_ARGS -join '|')" -ForegroundColor Yellow }
        if (-not $SILENT) { Write-Host "`r[scoopx] Running $binToRun...                                                   " }
        if ($VERBOSE) { Write-Host "[verbose] Calling Run-WithEnv with scriptblock" -ForegroundColor Yellow }
        Run-WithEnv -CacheDir $cacheDir -ScriptBlock { Invoke-PackageBinary -Path $binPath -Arguments $allArgs }
        if ($VERBOSE) { Write-Host "[verbose] Exit code: $LASTEXITCODE" -ForegroundColor Yellow }
        exit $LASTEXITCODE
    }

    # No such bin: the name may be a shortcut the package installs (an exact
    # label/exe match with an optional '.lnk' extension), e.g.
    # `scoopx '7-Zip File Manager.lnk'`.
    $items = @(Get-PackageItems -Manifest $manifest -AppDir $appDir)
    $scItem = Find-ShortcutItem -Items $items -Shortcut $binToRun -ExactOnly
    if ($scItem) {
        if (-not $SILENT) { Write-Host "`r[scoopx] Running shortcut $($scItem.Label)...                                                   " }
        Invoke-PackageItem -CacheDir $cacheDir -AppDir $appDir -Item $scItem -ExtraArgs $BIN_ARGS
        exit $LASTEXITCODE
    }

    # When the package exposes exactly one runnable entry (e.g. 'aria2' ships
    # only aria2c.exe) just run it instead of prompting; only ambiguous
    # packages fall back to interactive selection.
    $sole = Select-SoleEntry -Items $items
    if ($sole) {
        if ($VERBOSE) { Write-Host "[verbose] Only one runnable entry ('$($sole.Label)'), running it directly" -ForegroundColor Yellow }
        if (-not $SILENT) { Write-Host "`r[scoopx] Running $($sole.Label)...                                                   " }
        Invoke-PackageItem -CacheDir $cacheDir -AppDir $appDir -Item $sole -ExtraArgs $BIN_ARGS
        exit $LASTEXITCODE
    }

    # Still nothing exact: accept a loose shortcut match (substring of the
    # label or exe) rather than asking.
    $scItem = Find-ShortcutItem -Items $items -Shortcut $binToRun
    if ($scItem) {
        if (-not $SILENT) { Write-Host "`r[scoopx] Running shortcut $($scItem.Label)...                                                   " }
        Invoke-PackageItem -CacheDir $cacheDir -AppDir $appDir -Item $scItem -ExtraArgs $BIN_ARGS
        exit $LASTEXITCODE
    }

    # Binary not found: show list for selection
    Invoke-InstallList
}

function Invoke-InstallList {
    param([string]$PkgName)
    $pkg = if ($PkgName) { $PkgName } else { $script:SCOOP_FROM }

    $parsed = Get-PackageSpec -Spec $pkg
    $pkgName = $parsed.Name

    $cacheDir = Install-Package -PkgSpec $pkg -PkgName $pkgName
    if (-not $cacheDir) { exit 1 }

    $appDir = Join-Path (Join-Path $cacheDir 'apps') $pkgName
    $m = Get-PackageManifest -PkgName $pkgName -CacheDir $cacheDir
    $items = @(Get-PackageItems -Manifest $m -AppDir $appDir)

    if ($items.Count -eq 0) { Write-Host "No bins or shortcuts found for '$pkg'."; exit 1 }

    # Unambiguous package: run its only bin (or only shortcut) instead of asking.
    $sole = Select-SoleEntry -Items $items
    if ($sole) {
        if (-not $SILENT) { Write-Host "`r[scoopx] Running $($sole.Label)...                                                   " }
        Invoke-PackageItem -CacheDir $cacheDir -AppDir $appDir -Item $sole -ExtraArgs $BIN_ARGS
        exit $LASTEXITCODE
    }

    Write-Host ""
    Write-Host "Contents of ${pkg}:"
    Write-Host ""
    for ($i = 0; $i -lt $items.Count; $i++) {
        $tag = if ($items[$i].Type -eq 'bin') { 'bin' } else { 'shortcut' }
        Write-Host "  [$($i+1)] $($items[$i].Label)  ($($items[$i].Exe)) [$tag]"
    }
    Write-Host ""

    do { $choice = Read-Host 'Select (number or name)' } while (-not $choice)

    $selected = $null
    if ($choice -match '^\d+$' -and [int]$choice -ge 1 -and [int]$choice -le $items.Count) {
        $selected = $items[[int]$choice - 1]
    } else {
        $selected = $items | Where-Object { $_.Label -like "*$choice*" -or $_.Exe -like "*$choice*" } | Select-Object -First 1
    }
    if (-not $selected) { Write-Host "Invalid selection."; exit 1 }

    Invoke-PackageItem -CacheDir $cacheDir -AppDir $appDir -Item $selected -ExtraArgs $BIN_ARGS
    exit $LASTEXITCODE
}

function Invoke-InstallRun {
    $pkg = $script:SCOOP_FROM
    $binName = if ($BIN) { $BIN } elseif ($pkg -match '^(.+)@(.+)$') { $Matches[1] } else { $pkg }

    $parsed = Get-PackageSpec -Spec $pkg
    $pkgName = $parsed.Name

    $cacheDir = Install-Package -PkgSpec $pkg -PkgName $binName
    if (-not $cacheDir) { exit 1 }

    # Read manifest to resolve the binary properly
    $m = Get-PackageManifest -PkgName $pkgName -CacheDir $cacheDir
    $appDir = Join-Path (Join-Path $cacheDir 'apps') $pkgName

    $resolved = Resolve-BinEntry -CacheDir $cacheDir -PkgName $pkgName -BinName $binName -Manifest $m
    $binPath = if ($resolved) { $resolved.Path } else { $null }
    $binArgs = if ($resolved) { @($resolved.Args) } else { @() }

    # Still not found: a package with exactly one runnable entry runs it
    # directly, otherwise fall back to interactive selection.
    if (-not $binPath) {
        $manifest = if ($m) { $m } else { Get-PackageManifest -PkgName $pkgName -CacheDir $cacheDir }
        $items = @(Get-PackageItems -Manifest $manifest -AppDir $appDir)
        # The name may be a shortcut the package installs (an exact label/exe
        # match, optional '.lnk'), tried before a loose bin lookup.
        $scItem = Find-ShortcutItem -Items $items -Shortcut $binName -ExactOnly
        if ($scItem) {
            if (-not $SILENT) { Write-Host "`r[scoopx] Running shortcut $($scItem.Label)...                                                   " }
            Invoke-PackageItem -CacheDir $cacheDir -AppDir $appDir -Item $scItem -ExtraArgs $BIN_ARGS
            exit $LASTEXITCODE
        }
        $sole = Select-SoleEntry -Items $items
        if ($sole) {
            if (-not $SILENT) { Write-Host "`r[scoopx] Running $($sole.Label)...                                                   " }
            Invoke-PackageItem -CacheDir $cacheDir -AppDir $appDir -Item $sole -ExtraArgs $BIN_ARGS
            exit $LASTEXITCODE
        }
        $scItem = Find-ShortcutItem -Items $items -Shortcut $binName
        if ($scItem) {
            if (-not $SILENT) { Write-Host "`r[scoopx] Running shortcut $($scItem.Label)...                                                   " }
            Invoke-PackageItem -CacheDir $cacheDir -AppDir $appDir -Item $scItem -ExtraArgs $BIN_ARGS
            exit $LASTEXITCODE
        }
        Invoke-InstallList -PkgName $pkgName
        return
    }

    $allArgs = $binArgs + $BIN_ARGS
    if ($VERBOSE) { Write-Host "[verbose] Binary: $binPath" }
    if (-not $SILENT) { Write-Host "`r[scoopx] Running $binName...                                                   " }

    Run-WithEnv -CacheDir $cacheDir -ScriptBlock { Invoke-PackageBinary -Path $binPath -Arguments $allArgs }
    exit $LASTEXITCODE
}

function Invoke-Shortcut {
    $pkg = $script:SCOOP_FROM
    if (-not $pkg) { $pkg = $BIN }
    if (-not $pkg) { Write-Host "ERROR: Usage: scoopx shortcut <package>"; exit 1 }

    $parsed = Get-PackageSpec -Spec $pkg
    $pkgName = $parsed.Name

    # `scoopx shortcut <pkg> <shortcut>` / `scoopx --from <pkg> <shortcut>`:
    # run a named shortcut instead of prompting. For the plain `shortcut`
    # subcommand the package is in $BIN and the shortcut name in $SHORTCUT.
    $wantShortcut = $SHORTCUT

    $cacheDir = Install-Package -PkgSpec $pkg -PkgName $pkgName
    if (-not $cacheDir) { exit 1 }

    $appDir = Join-Path (Join-Path $cacheDir 'apps') $pkgName
    $m = Get-PackageManifest -PkgName $pkgName -CacheDir $cacheDir
    $allItems = @(Get-PackageItems -Manifest $m -AppDir $appDir)
    $items = @($allItems | Where-Object { $_.Type -eq 'shortcut' })
    if ($items.Count -eq 0) {
        Write-Host "No shortcuts found for '$pkg'. Use 'scoopx listbin $pkgName' to see its binaries."
        exit 1
    }

    if ($wantShortcut) {
        $selected = Find-ShortcutItem -Items $items -Shortcut $wantShortcut
        if ($selected) {
            if (-not $SILENT) { Write-Host "`r[scoopx] Running shortcut $($selected.Label)...                                                   " }
            Invoke-PackageItem -CacheDir $cacheDir -AppDir $appDir -Item $selected -ExtraArgs $BIN_ARGS
            exit $LASTEXITCODE
        }
        # `--from <pkg> <bin>` may name a bin rather than a shortcut; when it
        # does, fall through to the normal bin resolution in Invoke-InstallRun.
        if ($script:SCOOP_FROM -and $wantShortcut) {
            $binItem = @($allItems | Where-Object {
                $_.Type -eq 'bin' -and (
                    $_.Label -ieq $wantShortcut -or
                    $_.Exe -ieq $wantShortcut -or
                    (Get-PathLeafParts -Path $_.Exe).Stem -ieq $wantShortcut -or
                    (Get-PathLeafParts -Path $_.Exe).Leaf -ieq $wantShortcut
                )
            }) | Select-Object -First 1
            if ($binItem) { Invoke-InstallRun; return }
        }
        Write-Host "No shortcut matching '$wantShortcut' in ${pkgName}.`n"
        Write-Host "Available shortcuts:"
        foreach ($it in $items) { Write-Host "  $($it.Label)  ($($it.Exe))" }
        exit 1
    }

    if ($items.Count -eq 1) {
        Invoke-PackageItem -CacheDir $cacheDir -AppDir $appDir -Item $items[0] -ExtraArgs $BIN_ARGS
        exit $LASTEXITCODE
    }

    Write-Host "`nShortcuts in ${pkg}:`n"
    for ($i = 0; $i -lt $items.Count; $i++) {
        Write-Host "  [$($i+1)] $($items[$i].Label)  ($($items[$i].Exe))"
    }
    Write-Host ""

    do { $choice = Read-Host 'Select (number or name)' } while (-not $choice)

    $selected = $null
    if ($choice -match '^\d+$' -and [int]$choice -ge 1 -and [int]$choice -le $items.Count) {
        $selected = $items[[int]$choice - 1]
    } else {
        $selected = $items | Where-Object { $_.Label -like "*$choice*" -or $_.Exe -like "*$choice*" } | Select-Object -First 1
    }
    if (-not $selected) { Write-Host "Invalid selection."; exit 1 }

    Invoke-PackageItem -CacheDir $cacheDir -AppDir $appDir -Item $selected -ExtraArgs $BIN_ARGS
    exit $LASTEXITCODE
}

function Invoke-BinPath {
    # Print the resolved path (and manifest args) of a bin inside a package.
    # The package is installed into the cache first (and reused afterwards);
    # nothing is executed.
    $pkg = $script:SCOOP_FROM
    $wantBin = $null
    if ($pkg) {
        # `scoopx binpath --from <package> [bin]`
        $wantBin = $BIN
    } elseif ($BIN) {
        # `scoopx binpath <package> [bin]`
        $pkg = $BIN
        if ($BIN_ARGS.Count -gt 0) { $wantBin = $BIN_ARGS[0] }
    }
    if (-not $pkg) { Write-Host "ERROR: Usage: scoopx binpath <package> [bin]"; exit 1 }

    $parsed = Get-PackageSpec -Spec $pkg
    $pkgName = $parsed.Name

    $cacheDir = Install-Package -PkgSpec $pkg -PkgName $pkgName
    if (-not $cacheDir) { exit 1 }

    # Clear the progress line so the path is machine-readable on its own line.
    if (-not $SILENT -and -not $JSON_OUT) { Write-Host "`r                                                                                 `r" -NoNewline }

    $manifest = Get-PackageManifest -PkgName $pkgName -CacheDir $cacheDir
    $appDir = Join-Path (Join-Path $cacheDir 'apps') $pkgName

    $entry = $null
    if ($wantBin) {
        $entry = Resolve-BinEntry -CacheDir $cacheDir -PkgName $pkgName -BinName $wantBin -Manifest $manifest
    } else {
        # No bin named: accept a package with exactly one bin.
        $bins = @(Get-ManifestBins -Manifest $manifest)
        if ($bins.Count -eq 1) {
            $entry = Resolve-BinEntry -CacheDir $cacheDir -PkgName $pkgName -BinName $bins[0].Exe -Manifest $manifest
        }
    }

    if (-not $entry) {
        if ($wantBin) {
            Write-Host "ERROR: '$wantBin' not found in '$pkgName'." -ForegroundColor Red
        } else {
            Write-Host "ERROR: '$pkgName' does not ship exactly one bin; name one explicitly." -ForegroundColor Red
        }
        $bins = @(Get-ManifestBins -Manifest $manifest)
        if ($bins.Count -gt 0) {
            Write-Host "Available bins:"
            foreach ($b in $bins) { Write-Host "  $($b.Label)  ($($b.Exe))" }
        } else {
            Write-Host "No bin entries in the manifest. Use 'scoopx listbin $pkgName' on a package that has them."
        }
        exit 1
    }

    if ($JSON_OUT) {
        [PSCustomObject]@{
            package = $pkgName
            bin     = $wantBin
            path    = $entry.Path
            args    = @($entry.Args)
            cached  = $cacheDir
        } | ConvertTo-Json -Depth 4
    } else {
        Write-Output $entry.Path
    }
    exit 0
}

function Invoke-ListBin {
    $pkg = $script:SCOOP_FROM
    if (-not $pkg) { $pkg = $BIN }
    if (-not $pkg) { Write-Host "ERROR: Usage: scoopx listbin <package> [--json]"; exit 1 }

    $parsed = Get-PackageSpec -Spec $pkg
    $pkgName = $parsed.Name

    # Nothing is installed here, but a cached copy is the better source: the
    # manifest saved next to the app survives bucket changes, and the buckets
    # junction inside the cache can be the only copy left.
    $m = $null
    $cacheRoot = Resolve-CachedPackageRoot -Package $pkgName
    if ($cacheRoot) { $m = Get-PackageManifest -PkgName $pkgName -CacheDir $cacheRoot }
    if (-not $m) { $m = Get-PackageManifest -PkgName $pkgName }
    if (-not $m) { Write-Host "ERROR: Package '$pkg' not found in scoop buckets or the cache."; exit 1 }

    $bins = @(Get-ManifestBins -Manifest $m)
    if ($JSON_OUT) {
        $payload = @($bins | ForEach-Object {
            [ordered]@{ label = $_.Label; exe = $_.Exe; args = @($_.Args) }
        })
        # Always an array: a single element must not become a bare object, or a
        # consumer cannot tell one bin from many.
        if ($payload.Count -eq 0) { Write-Output '[]' }
        elseif ($payload.Count -eq 1) { Write-Output ('[' + ($payload[0] | ConvertTo-Json -Depth 4) + ']') }
        else { Write-Output (@($payload) | ConvertTo-Json -Depth 4) }
        exit 0
    }

    if ($bins.Count -gt 0) {
        foreach ($binDef in $bins) {
            $argStr = if ($binDef.Args.Count -gt 0) { " " + ($binDef.Args -join ' ') } else { '' }
            Write-Host "  $($binDef.Label)  ($($binDef.Exe))$argStr"
        }
    } else {
        Write-Host "No bin entries found for '$pkg'."
    }
    exit 0
}

function Invoke-HasBin {
    $target = $BIN
    $found = $false
    $detail = ''

    if ($script:SCOOP_FROM) {
        # Package mode: check the manifest (no installation performed)
        $pkg = $script:SCOOP_FROM
        $parsed = Get-PackageSpec -Spec $pkg
        $pkgName = $parsed.Name

        $m = Get-PackageManifest -PkgName $pkgName
        if (-not $m) {
            if (-not $SILENT) { Write-Host "${pkgName}: package not found in scoop buckets" -ForegroundColor Red }
            exit 1
        }

        if (-not $target) {
            if (-not $SILENT) { Write-Host "${pkgName}: found (package)" }
            exit 0
        }

        # Use the same matcher as binpath/run so 'bin\XXX.exe', 'XXX.exe' and
        # 'XXX' all answer the same question.
        if (Find-ManifestBin -Manifest $m -BinName $target) {
            $found = $true
            $detail = "package $pkgName"
        } elseif ($m.shortcuts) {
            $items = @(Get-PackageItems -Manifest $m -AppDir '')
            if (Find-ShortcutItem -Items $items -Shortcut $target -ExactOnly) {
                $found = $true
                $detail = "package $pkgName (shortcut)"
            }
        }
    }
    else {
        # System mode: search PATH
        if (-not $target) { Write-Host "ERROR: Usage: scoopx hasbin <binary>"; exit 1 }
        $cmd = Get-Command $target -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($cmd) {
            $found = $true
            $detail = if ($cmd.Source) { $cmd.Source } elseif ($cmd.Path) { $cmd.Path } else { 'system' }
        }
    }

    if ($found) {
        if (-not $SILENT) { Write-Host "${target}: found ($detail)" }
        exit 0
    }
    if (-not $SILENT) { Write-Host "${target}: not found" -ForegroundColor Red }
    exit 1
}

function Get-ShortcutLinkInfo {
    # Decode a .lnk into scoopx terms: which cache root it points at, which
    # package lives there and which file inside <root>\apps\<pkg>\current it
    # targets. Returns $null for links that do not point into the scoopx cache.
    param(
        [string]$LinkPath,
        [string]$CacheRoot
    )
    $shell = New-Object -ComObject WScript.Shell -ErrorAction SilentlyContinue
    if (-not $shell) { return $null }
    $sc = $null
    try { $sc = $shell.CreateShortcut($LinkPath) } catch { return $null }
    if (-not $sc) { return $null }

    $target = $sc.TargetPath
    if (-not $target) { return $null }

    $ci = [StringComparison]::OrdinalIgnoreCase
    $root = $null
    if ($target.StartsWith($CacheRoot, $ci)) {
        $root = $CacheRoot
    } elseif ($sc.WorkingDirectory -and $sc.WorkingDirectory.StartsWith($CacheRoot, $ci)) {
        $root = $CacheRoot
    } else {
        return $null
    }

    # Layout of a cache root: <hash>\{apps,shims,buckets,persist,cache}...
    $inCache = $target
    if (-not $inCache.StartsWith($CacheRoot, $ci)) { $inCache = $sc.WorkingDirectory }
    $rel = $inCache.Substring($CacheRoot.Length).TrimStart('\', '/')
    $parts = @($rel -split '[\\/]')

    $hash = if ($parts.Count -ge 1) { $parts[0] } else { $null }
    $pkg = $null
    $tail = $null
    if ($parts.Count -ge 3 -and $parts[1] -eq 'apps') {
        $pkg = $parts[2]
        if ($parts.Count -ge 4) {
            $after = ($parts[3..($parts.Count - 1)] -join '\')
            # strip the 'current\' hop so the tail is package-relative
            if ($after -like 'current\*') { $tail = $after.Substring(8) }
            elseif ($after -eq 'current') { $tail = '' }
            else { $tail = $after }
        }
    }

    return [PSCustomObject]@{
        Link             = $LinkPath
        Shortcut         = $sc
        Target           = $target
        Arguments        = $sc.Arguments
        WorkingDirectory = $sc.WorkingDirectory
        IconLocation     = $sc.IconLocation
        Hash             = $hash
        Package          = $pkg
        Tail             = $tail
    }
}

function Get-CanonicalCacheRoot {
    # The cache root a package "should" live in: <hash> for package//<arch>.
    # Only roots that actually exist and contain the installed package qualify.
    param([string]$Package)
    if (-not $Package) { return $null }

    $cacheRoot = Join-Path $SCOOPX_DATA 'cache'
    $preferred = @()
    foreach ($arch in @('64bit', '32bit', 'arm64')) {
        $h = Get-CacheDirHash -Package $Package -PackageVersion $null -Arch $arch
        $dir = Join-Path $cacheRoot $h
        if ((Test-Path $dir) -and (Test-PackageInstalled -PkgDir (Join-Path (Join-Path $dir 'apps') $Package))) {
            $preferred += $dir
        }
    }
    if ($preferred.Count -gt 0) { return $preferred[0] }

    # No canonical root: fall back to any cache root holding this package.
    $idxPath = Join-Path $SCOOPX_DATA 'index.json'
    if (Test-Path $idxPath) {
        try {
            $idx = Get-Content $idxPath -Raw | ConvertFrom-Json
            $match = @($idx.entries.PSObject.Properties | Where-Object {
                $_.Value.package -and ($_.Value.package -ieq $Package)
            } | Sort-Object { $_.Value.installed } -Descending)
            foreach ($p in $match) {
                $dir = Join-Path $cacheRoot $p.Name
                if ((Test-Path $dir) -and (Test-PackageInstalled -PkgDir (Join-Path (Join-Path $dir 'apps') $Package))) {
                    return $dir
                }
            }
        } catch {}
    }
    return $null
}

function Resolve-TargetInCacheRoot {
    # Map a package-relative tail (e.g. '7zFM.exe', 'NirSoft\x64\iepv.exe') onto
    # an existing file inside the given cache root. Falls back to finding the
    # leaf anywhere under <root>\apps\<pkg>\current.
    param(
        [string]$Root,
        [string]$Package,
        [string]$Tail
    )
    if (-not $Root -or -not $Package) { return $null }
    $current = Join-Path $Root ('apps' + [IO.Path]::DirectorySeparatorChar + $Package + [IO.Path]::DirectorySeparatorChar + 'current')
    if (-not (Test-Path $current)) { return $null }

    if ($Tail) {
        $candidate = Join-Path $current $Tail
        if (Test-Path -LiteralPath $candidate) { return $candidate }
        $leaf = (Get-PathLeafParts -Path $Tail).Leaf
    } else {
        $leaf = $null
    }
    if ($leaf) {
        $found = Get-ChildItem $current -Recurse -File -Filter $leaf -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if ($found) { return $found.FullName }
    }
    return $null
}

function Invoke-Repair {
    # Manual entry point for the one side effect a crash can leave behind: the real
    # "Start Menu\Programs\Scoop Apps" folder renamed aside (or replaced by a
    # junction into a cache root) by a run that died before it could restore it.
    #
    # Every install calls Repair-ScoopAppsFolder before it starts, so this is only
    # needed when the Start Menu lost its Scoop entries and no install has run
    # since. It is deliberately a read-only check until it knows there is
    # something to fix.
    param([bool]$AsJson)

    $folder = Get-ScoopAppsFolder
    if (-not $folder) {
        [Console]::Error.WriteLine("[scoopx] Cannot locate the Start Menu 'Scoop Apps' folder.")
        exit 1
    }

    $before = Get-ScoopAppsState -Folder $folder
    if ($before.HasProblem) {
        # Same lock as an install: this moves a real folder around.
        $null = Enter-ScoopxLock
        try { Repair-ScoopAppsFolder -Folder $folder } finally { Exit-ScoopxLock }
    }
    $after = Get-ScoopAppsState -Folder $folder

    $status = if ($after.IsJunction) { 'still-redirected' }
              elseif (-not $after.Exists) { 'missing' }
              elseif ($before.HasProblem) { 'repaired' }
              else { 'ok' }

    if ($AsJson) {
        $doc = [ordered]@{
            folder    = $folder
            status    = $status
            repaired  = ($before.HasProblem -and -not $after.HasProblem)
            junction  = $after.IsJunction
            exists    = $after.Exists
            backups   = @($after.Backups | ForEach-Object { $_.FullName })
            leftovers = @($after.Leftovers | ForEach-Object { $_.FullName })
        }
        Write-Output ($doc | ConvertTo-Json -Depth 4)
    } else {
        switch ($status) {
            'ok'       { Write-Host "Scoop Apps folder is intact: $folder" }
            'repaired' { Write-Host "Repaired: $folder" }
            'missing'  { Write-Host "Missing and nothing to restore from: $folder" -ForegroundColor Red }
            default    {
                Write-Host "Still redirected (a run is in progress?): $folder" -ForegroundColor Yellow
                Write-Host "Run 'scoopx repair' again once no scoopx process is running."
            }
        }
        foreach ($leftover in @($after.Leftovers)) {
            Write-Host "  aside copy kept: $($leftover.FullName)" -ForegroundColor Yellow
        }
        if ($after.Backups.Count -gt 0 -and $after.Exists -and -not $after.IsJunction) {
            foreach ($backup in @($after.Backups)) {
                Write-Host "  stale copy (safe to delete): $($backup.FullName)" -ForegroundColor DarkGray
            }
        }
    }

    if ($status -eq 'missing' -or $status -eq 'still-redirected') { exit 1 }
    exit 0
}

function Invoke-Links {
    # Audit the .lnk files scoopx owns (plus, with --system, the real Start Menu /
    # Desktop) and report links whose target is gone or which point at a cache
    # root belonging to another package. 'fix' rewrites them to the canonical
    # cache root and moves stray links out of the real shell folders.
    param(
        [string]$Mode = 'check',
        [bool]$DryRun = $false
    )

    $cacheRoot = Join-Path $SCOOPX_DATA 'cache'
    $storeRoot = Join-Path $SCOOPX_DATA 'shortcuts'

    # Every .lnk this touches lives in a shared folder (the store, or the real
    # Start Menu with --system) - the same places an install moves files in and
    # out of. Only "fix" writes, so only it takes the lock.
    $linksLocked = $false
    if ($Mode -eq 'fix' -and -not $DryRun) { $null = Enter-ScoopxLock; $linksLocked = $true }

    if ($Mode -and ($Mode -notin @('check', 'fix'))) {
        Write-Host "Unknown links subcommand: $Mode"
        Write-Host "Usage: scoopx links [check|fix] [--dry-run] [--json] [--system]"
        exit 1
    }

    if (-not (Test-Path $cacheRoot)) { Write-Host "No scoopx cache found at $cacheRoot."; exit 0 }
    if (-not (Test-Path $storeRoot) -and -not $SYSTEM_LINKS) {
        Write-Host "No scoopx shortcut store found at $storeRoot."
        Write-Host "Nothing to check. (Links created before 426836e live in the real Start Menu; run with --system to include those.)"
        exit 0
    }

    # Collect the .lnk files to inspect.
    $links = @()
    if ($SYSTEM_LINKS) {
        foreach ($root in (Get-ShortcutFolders)) {
            $links += @(Get-ChildItem $root -Recurse -File -Filter '*.lnk' -Force -ErrorAction SilentlyContinue |
                ForEach-Object { [PSCustomObject]@{ Path = $_.FullName; InStore = $false } })
        }
    }
    if (Test-Path $storeRoot) {
        $links += @(Get-ChildItem $storeRoot -Recurse -File -Filter '*.lnk' -Force -ErrorAction SilentlyContinue |
            ForEach-Object { [PSCustomObject]@{ Path = $_.FullName; InStore = $true } })
    }

    $rows = @()
    foreach ($l in $links) {
        $info = Get-ShortcutLinkInfo -LinkPath $l.Path -CacheRoot $cacheRoot
        if (-not $info) { continue }   # not a scoopx link

        $canonical = if ($info.Package) { Get-CanonicalCacheRoot -Package $info.Package } else { $null }
        $canonicalHash = if ($canonical) { Split-Path -Leaf $canonical } else { $null }
        $targetAlive = Test-Path -LiteralPath $info.Target
        $wdAlive = if ($info.WorkingDirectory) { Test-Path -LiteralPath $info.WorkingDirectory } else { $true }

        $row = [PSCustomObject]@{
            Path        = $l.Path
            Name        = [IO.Path]::GetFileName($l.Path)
            InStore     = $l.InStore
            Package     = $info.Package
            Hash        = $info.Hash
            Canonical   = $canonicalHash
            Target      = $info.Target
            NewTarget   = $null
            Status      = 'ok'
            Note        = ''
        }

        if (-not $info.Package) {
            $row.Status = 'unknown'
            $row.Note = 'not under apps<sep><pkg> - leaving alone'
        } elseif (-not $l.InStore) {
            # A scoopx link still visible in the real Start Menu / Desktop: it
            # belongs in the scoopx store, not in the user's menus.
            $row.Status = 'stray'
            $row.Note = 'lives in the real Start Menu/Desktop; move it into the scoopx store'
            if ($targetAlive -and $canonical -and ($info.Hash -ne $canonicalHash)) {
                $row.NewTarget = Resolve-TargetInCacheRoot -Root $canonical -Package $info.Package -Tail $info.Tail
            }
        } elseif (-not $targetAlive -or -not $wdAlive) {
            # Target gone: try to relocate it inside the canonical root.
            $relocated = Resolve-TargetInCacheRoot -Root $canonical -Package $info.Package -Tail $info.Tail
            if ($relocated) {
                $row.Status = 'relocate'
                $row.NewTarget = $relocated
                $row.Note = 'target missing, found the same file in the canonical root'
            } else {
                $row.Status = 'dead'
                $row.Note = "target missing: run 'scoopx binpath $($info.Package) $((Get-PathLeafParts -Path $info.Tail).Stem)'"
            }
        } elseif ($canonical -and ($info.Hash -ne $canonicalHash)) {
            # File exists but under a root that belongs to another package.
            $relocated = Resolve-TargetInCacheRoot -Root $canonical -Package $info.Package -Tail $info.Tail
            if ($relocated) {
                $row.Status = 'drift'
                $row.NewTarget = $relocated
                $row.Note = "points into another package's cache root; canonical is $canonicalHash"
            } else {
                $row.Status = 'drift'
                $row.Note = "points into another package's cache root ($canonicalHash) but the file is not there"
            }
        }

        $rows += $row
    }

    if ($rows.Count -eq 0) {
        if ($JSON_OUT) { Write-Output '[]' } else { Write-Host "No scoopx shortcuts found to check." }
        exit 0
    }

    $bad = @($rows | Where-Object { $_.Status -ne 'ok' })

    if ($JSON_OUT) {
        $payload = @($rows | Select-Object Name, Path, InStore, Package, Hash, Canonical, Status, Target, NewTarget, Note)
        if ($payload.Count -eq 1) { Write-Output ('[' + ($payload[0] | ConvertTo-Json -Depth 4) + ']') }
        else { $payload | ConvertTo-Json -Depth 4 }
    } else {
        Write-Host "Scoopx shortcuts: $($rows.Count) checked"
        Write-Host ""
        foreach ($r in @($rows | Sort-Object @{ Expression = { if ($_.Status -eq 'ok') { 1 } else { 0 } } }, Package, Name)) {
            $colour = switch ($r.Status) {
                'ok'       { 'DarkGray' }
                'drift'    { 'Yellow' }
                'relocate' { 'Yellow' }
                'stray'    { 'Magenta' }
                'dead'     { 'Red' }
                default    { 'DarkYellow' }
            }
            Write-Host ("  {0,-9} {1,-40} {2}" -f $r.Status, $r.Name, $r.Package) -ForegroundColor $colour
            if ($r.Status -ne 'ok' -and $r.Note) { Write-Host "            $($r.Note)" -ForegroundColor $colour }
        }
        Write-Host ""
        Write-Host "Result: $($rows.Count) checked, $($bad.Count) need attention"
    }

    if ($Mode -ne 'fix') {
        if ($bad.Count -gt 0 -and -not $JSON_OUT) {
            Write-Host "`nRun 'scoopx links fix' to rewrite them (add --dry-run to preview)."
        }
        exit $(if ($bad.Count -gt 0) { 1 } else { 0 })
    }

    # ---- fix ----
    if ($bad.Count -eq 0) {
        Write-Host "Nothing to fix."
        exit 0
    }

    $logPath = Join-Path $SCOOPX_DATA 'links-fix.tsv'
    $logLines = @()
    if (-not (Test-Path $logPath)) { $logLines += "time`tlink`told target`tnew target`tstatus" }
    $fixed = 0; $moved = 0; $failed = 0

    if (-not $DryRun) { Write-Host "" }

    foreach ($r in $bad) {
        if ($r.InStore -eq $false) {
            # A link still sitting in the real Start Menu / Desktop: move it
            # into the scoopx store instead of leaving it there (same policy as
            # the 426836e rollback).
            $relPath = $r.Path
            foreach ($root in (Get-ShortcutFolders)) {
                if ($relPath.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) {
                    $relPath = $relPath.Substring($root.Length).TrimStart('\', '/')
                    break
                }
            }
            if ($relPath -like 'Programs\*') { $relPath = $relPath.Substring(9) }
            $dest = Join-Path (Join-Path $storeRoot 'Programs') $relPath
            $destDir = Split-Path -Parent $dest
            if ($DryRun) {
                Write-Host "  would move  $($r.Name)"
                Write-Host "          -> $dest"
                continue
            }
            try {
                if ($destDir -and -not (Test-Path $destDir)) { New-Item -ItemType Directory -Path $destDir -Force | Out-Null }
                if (Test-Path -LiteralPath $dest) {
                    $dest = Join-Path $destDir ("{0}-{1}.lnk" -f [IO.Path]::GetFileNameWithoutExtension($dest), [guid]::NewGuid().ToString('N').Substring(0, 8))
                }
                Move-Item -LiteralPath $r.Path -Destination $dest -Force -ErrorAction Stop
                $logLines += "$((Get-Date -Format o))`t$($r.Path)`t$($r.Target)`t$dest`tmoved"
                $moved++
                Write-Host "  moved       $($r.Name) -> $dest"
            } catch {
                $failed++
                Write-Host "  FAILED move $($r.Name): $($_.Exception.Message)" -ForegroundColor Red
            }
            continue
        }

        if (-not $r.NewTarget) {
            $failed++
            Write-Host "  LEAVE       $($r.Name) -- $($r.Note)" -ForegroundColor Red
            continue
        }

        if ($DryRun) {
            Write-Host "  would rewrite $($r.Name)"
            Write-Host "          from $($r.Target)"
            Write-Host "          to   $($r.NewTarget)"
            continue
        }

        try {
            $info = Get-ShortcutLinkInfo -LinkPath $r.Path -CacheRoot $cacheRoot
            $sc = $info.Shortcut
            $oldTarget = $sc.TargetPath
            $oldRoot = $cacheRoot + [IO.Path]::DirectorySeparatorChar + $info.Hash
            $newRoot = $null
            $appsIdx = $r.NewTarget.IndexOf([IO.Path]::DirectorySeparatorChar + 'apps' + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)
            if ($appsIdx -gt 0) { $newRoot = $r.NewTarget.Substring(0, $appsIdx) }
            $sc.TargetPath = $r.NewTarget

            # Working directory: move it from the old root to the new one while
            # keeping its position below <root>\apps\<pkg>, so 'current' stays
            # 'current' and 'current\sub' stays 'current\sub'.
            $wd = $sc.WorkingDirectory
            if ($newRoot -and $wd -and $wd.StartsWith($oldRoot, [StringComparison]::OrdinalIgnoreCase)) {
                $wdTail = $wd.Substring($oldRoot.Length).TrimStart('\', '/')
                $sc.WorkingDirectory = $newRoot + [IO.Path]::DirectorySeparatorChar + $wdTail
            } elseif (-not $wd) {
                # No working directory recorded: derive it from the target.
                $sc.WorkingDirectory = Split-Path -Parent $r.NewTarget
            }
            # Icon: keep an explicit icon file, otherwise leave ',0' alone so
            # the icon follows the new target automatically.
            $sc.Save()
            $logLines += "$((Get-Date -Format o))`t$($r.Path)`t$oldTarget`t$($r.NewTarget)`t$($r.Status)"
            $fixed++
            Write-Host "  fixed       $($r.Name) [$($r.Status)] -> $($r.NewTarget)"
        } catch {
            $failed++
            Write-Host "  FAILED      $($r.Name): $($_.Exception.Message)" -ForegroundColor Red
        }
    }

    if ($DryRun) {
        Write-Host "`nDry run: $($bad.Count) link(s) would be touched. Re-run without --dry-run to apply."
        exit 0
    }

    if ($fixed -gt 0 -or $moved -gt 0) { Add-Content -LiteralPath $logPath -Value $logLines -Encoding UTF8 }
    Write-Host ""
    Write-Host "Rewritten: $fixed, moved: $moved, left alone: $failed"
    if ($moved -gt 0 -or $fixed -gt 0) { Write-Host "Log: $logPath" }
    if ($linksLocked) { Exit-ScoopxLock }
    exit $(if ($failed -gt 0) { 1 } else { 0 })
}

function Get-CacheEntries {
    # Normalised view of the cache for humans and for `cache verify`. The
    # directories on disk are the source of truth; index.json is derived
    # metadata (package/version/arch/date) that can drift, because a failed
    # install is never recorded and a lost index loses everything.
    # Every on-disk root is returned. A root missing from the index gets
    # Indexed = $false and its metadata read back from the disk.
    $entries = @()
    $idxPath = Join-Path $SCOOPX_DATA 'index.json'

    if (Test-Path -LiteralPath $idxPath) {
        try {
            $idx = Get-Content -LiteralPath $idxPath -Raw -ErrorAction Stop | ConvertFrom-Json
            if ($idx.entries) {
                foreach ($key in $idx.entries.PSObject.Properties.Name) {
                    $e = $idx.entries.$key
                    $entries += [PSCustomObject]@{
                        Key       = $key
                        Package   = $(if ($e.package) { [string]$e.package } else { $null })
                        Version   = $(if ($e.version) { [string]$e.version } else { $null })
                        Arch      = $(if ($e.arch) { [string]$e.arch } else { $null })
                        Installed = $(if ($e.installed) { [string]$e.installed } else { $null })
                        Indexed   = $true
                        Path      = (Join-Path $SCOOPX_DATA "cache\$key")
                    }
                }
            }
        } catch {
            # stderr, not stdout: `cache list --json` / `cache export` must stay
            # parseable even when the derived index cannot be read.
            [Console]::Error.WriteLine("Warning: could not read cache index: $($_.Exception.Message)")
        }
    }

    $cacheRoot = Join-Path $SCOOPX_DATA 'cache'
    if (Test-Path -LiteralPath $cacheRoot) {
        $known = @($entries | ForEach-Object { $_.Key })
        foreach ($dir in Get-ChildItem -LiteralPath $cacheRoot -Directory -Force -ErrorAction SilentlyContinue) {
            if ($known -contains $dir.Name) { continue }
            $pkg = Get-RootOwnPackage -RootKey $dir.Name -RootPath $dir.FullName -IndexPackage $null
            $meta = if ($pkg) { Get-CacheRootMetadata -Root $dir.FullName -Package $pkg } else { $null }
            $entries += [PSCustomObject]@{
                Key       = $dir.Name
                Package   = $pkg
                Version   = $(if ($meta) { $meta.Version } else { $null })
                Arch      = $(if ($meta) { $meta.Arch } else { $null })
                Installed = $(if ($meta) { $meta.Installed } else { $null })
                Indexed   = $false
                Path      = $dir.FullName
            }
        }
    }

    return @($entries)
}

function Get-CacheDirSize {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return 0 }
    # -Recurse follows junctions, which would count the reused dependencies in
    # the real Scoop (and the shared persist/cache roots) as part of the cache.
    $sum = (Get-ChildItem -LiteralPath $Path -Recurse -File -Force -ErrorAction SilentlyContinue |
        Where-Object { -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) } |
        Measure-Object -Property Length -Sum).Sum
    if (-not $sum) { return 0 }
    return $sum
}

function Set-JsonOutputEncoding {
    # JSON is UTF-8 on the wire. When stdout is redirected, Windows PowerShell
    # encodes with the console code page (GBK on a Chinese system), which turns
    # every non-ASCII description into mojibake for the consumer reading the
    # file. Set it explicitly; the JSON views print a document and exit.
    try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { }
}

function Resolve-ScoopManifestValue {
    # Substitute the variables a Scoop manifest is allowed to use in env_set /
    # env_add_path, so a consumer can use the value without re-implementing
    # Scoop's own substitution. Nothing else is touched: the string is otherwise
    # returned verbatim, because guessing would be worse than reporting it.
    param(
        [string]$Value,
        [string]$AppDir,
        [string]$Version,
        [string]$PersistDir,
        [string]$BucketsDir,
        [string]$ScoopDir
    )
    if (-not $Value) { return $Value }
    $out = [string]$Value
    # Longest first: '$persist_dir' must win over '$dir'.
    $map = [ordered]@{
        '$original_dir' = $AppDir
        '$persist_dir'  = $PersistDir
        '$bucketsdir'   = $BucketsDir
        '$scoopdir'     = $ScoopDir
        '$global'       = ''
        '$dir'          = $AppDir
        '$version'      = $Version
    }
    foreach ($token in $map.Keys) {
        $replacement = $map[$token]
        if (-not $replacement) { continue }
        $out = $out.Replace($token, [string]$replacement)
    }
    $out = [Environment]::ExpandEnvironmentVariables($out)
    return $out
}

function Get-ShimTarget {
    # Read the target out of a shim scoopx found on disk. Two shapes exist:
    #   shims\aria2c.shim  ->  path = "C:\...\aria2c.exe"
    #   shims\7z.cmd       ->  @echo off / "C:\...\7z.exe" %*
    # The .cmd form is what the copy-from-real-scoop path leaves behind, and the
    # .shim form is what this script writes, so both have to be understood.
    param([string]$Path)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return $null }
    $text = $null
    try { $text = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop } catch { return $null }
    if (-not $text) { return $null }
    if ($text -match '(?im)^\s*path\s*=\s*"([^"]+)"') { return $Matches[1] }
    if ($text -match '"([A-Za-z]:\\[^"]+?)"') { return $Matches[1] }
    return $null
}

function Get-CacheEntryInventory {
    # Everything a launcher needs to offer one cached package: its runnable entry
    # points (manifest bins, manifest shortcuts, shims left on disk), the
    # environment it expects, and whether those targets really exist.
    #
    # The manifest is read from the cache root first
    # (<root>\apps\<pkg>\current\manifest.json) and only then from the buckets:
    # the buckets junction can be gone after a bucket change, and a consumer has
    # no other way to learn what a cached package can run.
    #
    # 'Entry points' are deduplicated by absolute path, and a bin wins over a
    # shortcut and a shim with the same target, so a consumer does not show the
    # same executable three times.
    # [bool], not [switch]: `-WithSize $false` on a switch binds as $true in
    # Windows PowerShell 5.1 (the $false becomes a positional argument), which
    # once made `cache find` print JSON in its human view.
    param(
        $Entry,
        [bool]$WithSize
    )
    $root = $Entry.Path
    $key = $Entry.Key
    $pkg = $Entry.Package
    if (-not $pkg -and $root) { $pkg = Get-RootOwnPackage -RootKey $key -RootPath $root -IndexPackage $null }

    $version = $Entry.Version
    $arch = $Entry.Arch
    $bucket = $null
    $installed = $Entry.Installed
    $appRoot = $null
    $currentDir = $null
    $installedOk = $false
    if ($pkg -and $root) {
        $appRoot = Join-Path (Join-Path $root 'apps') $pkg
        $currentDir = Join-Path $appRoot 'current'
        $installedOk = Test-PackageInstalled -PkgDir $appRoot
    }
    # Anything the index does not know (an unindexed or adopted root) is read
    # back from the disk, because index.json is derived metadata.
    if ($pkg -and $root -and ((-not $version) -or (-not $arch))) {
        $meta = Get-CacheRootMetadata -Root $root -Package $pkg
        if (-not $version) { $version = $meta.Version }
        if (-not $arch) { $arch = $meta.Arch }
        if (-not $bucket) { $bucket = $meta.Bucket }
        if (-not $installed) { $installed = $meta.Installed }
    }
    # ConvertFrom-Json turns index.json's ISO date into a [datetime], whose
    # [string] form is culture-dependent. Consumers get one format.
    $installedText = $null
    if ($installed) {
        try { $installedText = ([datetime]$installed).ToString('o') } catch { $installedText = [string]$installed }
    }

    $manifest = $null
    if ($currentDir) {
        $localManifest = Join-Path $currentDir 'manifest.json'
        if (Test-Path -LiteralPath $localManifest) {
            try { $manifest = Get-Content -LiteralPath $localManifest -Raw -ErrorAction Stop | ConvertFrom-Json } catch { $manifest = $null }
        }
        if (-not $manifest) { $manifest = Get-PackageManifest -PkgName $pkg -CacheDir $root }
        # The cached manifest.json is the bucket file, not scoop's merged copy, so
        # a package that declares its bin/shortcut per architecture (IrfanView)
        # would otherwise come out with nothing to run.
        $manifest = Merge-ArchManifest -Manifest $manifest -PkgName $pkg -CacheDir $root -Arch $arch
    }

    $bins = @()
    $shortcuts = @()
    $shims = @()
    $points = @()
    $seen = @{}

    if ($manifest -and $appRoot) {
        foreach ($binDef in (Get-ManifestBins -Manifest $manifest)) {
            $src = Resolve-PackageBinary -AppDir $appRoot -CacheDir $root -ExePath $binDef.Exe -Label $binDef.Label
            $bins += [ordered]@{
                label  = $binDef.Label
                exe    = $binDef.Exe
                path   = $src
                args   = @($binDef.Args)
                exists = [bool]$src
            }
            if (-not $src) { continue }
            $dedupe = $src.ToLowerInvariant()
            if ($seen.ContainsKey($dedupe)) { continue }
            $seen[$dedupe] = $true
            $points += [ordered]@{ label = $binDef.Label; kind = 'bin'; path = $src; args = @($binDef.Args) }
        }
        foreach ($sc in @($manifest.shortcuts)) {
            if (-not $sc -or @($sc).Count -lt 2) { continue }
            $scExe = [string]$sc[0]
            $scLabel = [string]$sc[1]
            if (-not $scLabel) { $scLabel = [IO.Path]::GetFileNameWithoutExtension($scExe) }
            $src = Resolve-PackageBinary -AppDir $appRoot -CacheDir $root -ExePath $scExe -Label $null
            $lnk = Join-Path (Join-Path $root 'shortcuts') ($scLabel + '.lnk')
            if (-not (Test-Path -LiteralPath $lnk)) { $lnk = $null }
            $shortcuts += [ordered]@{
                label  = $scLabel
                exe    = $scExe
                path   = $src
                lnk    = $lnk
                exists = [bool]$src
            }
            if (-not $src) { continue }
            $dedupe = $src.ToLowerInvariant()
            if ($seen.ContainsKey($dedupe)) { continue }
            $seen[$dedupe] = $true
            $points += [ordered]@{ label = $scLabel; kind = 'shortcut'; path = $src; args = @() }
        }
    }

    # Shims are a third source of runnable names (a package can ship a shim for a
    # binary that is not in its manifest bin list). They only add entries; the
    # manifest stays authoritative.
    $shimDir = if ($root) { Join-Path $root 'shims' } else { $null }
    if ($shimDir -and (Test-Path -LiteralPath $shimDir)) {
        foreach ($f in @(Get-ChildItem -LiteralPath $shimDir -File -Force -ErrorAction SilentlyContinue)) {
            if ($f.Extension -notin @('.shim', '.cmd', '.bat', '.exe', '.ps1')) { continue }
            $target = if ($f.Extension -in @('.shim', '.cmd', '.bat')) { Get-ShimTarget -Path $f.FullName } else { $f.FullName }
            $label = $f.BaseName
            $targetExists = if ($target) { [bool](Test-Path -LiteralPath $target) } else { $false }
            $shims += [ordered]@{
                label  = $label
                path   = $f.FullName
                target = $target
                exists = $targetExists
            }
            # A shim whose target is gone cannot be launched directly, and a
            # consumer must not be handed the .shim/.cmd file as if it were an
            # executable. It stays in `shims` as information only.
            if (-not $targetExists) { continue }
            $dedupe = ([string]$target).ToLowerInvariant()
            if ($seen.ContainsKey($dedupe)) { continue }
            $seen[$dedupe] = $true
            $points += [ordered]@{ label = $label; kind = 'shim'; path = $target; args = @() }
        }
    }

    # The environment the package expects. Scoop records env_add in
    # <root>\env_add.json during the install; env_add_path and env_set are still
    # only in the manifest, with Scoop's own $dir/$version/$persist_dir tokens.
    $envAddPath = @()
    $envSet = [ordered]@{}
    $persistDir = if ($root -and $pkg) { Join-Path (Join-Path $root 'persist') $pkg } else { $null }
    $bucketsDir = if ($root) { Join-Path $root 'buckets' } else { $null }
    if ($manifest) {
        foreach ($p in @($manifest.env_add_path)) {
            if (-not $p) { continue }
            $resolved = Resolve-ScoopManifestValue -Value ([string]$p) -AppDir $currentDir -Version $version `
                -PersistDir $persistDir -BucketsDir $bucketsDir -ScoopDir $root
            if (-not $resolved) { continue }
            if (-not [IO.Path]::IsPathRooted($resolved) -and $currentDir) { $resolved = Join-Path $currentDir $resolved }
            # 'env_add_path: "."' is a real idiom (mpv): keep the value a consumer
            # can put on PATH, not '<current>\.'.
            try { $resolved = [IO.Path]::GetFullPath($resolved) } catch { }
            if ($envAddPath -notcontains $resolved) { $envAddPath += $resolved }
        }
        foreach ($block in @('env_set', 'env_add')) {
            $values = $manifest.$block
            if (-not $values) { continue }
            foreach ($prop in @($values.PSObject.Properties)) {
                if (-not $prop.Name) { continue }
                $envSet[$prop.Name] = Resolve-ScoopManifestValue -Value ([string]$prop.Value) -AppDir $currentDir -Version $version `
                    -PersistDir $persistDir -BucketsDir $bucketsDir -ScoopDir $root
            }
        }
    }
    $rootEnvAdd = if ($root) { Join-Path $root 'env_add.json' } else { $null }
    if ($rootEnvAdd -and (Test-Path -LiteralPath $rootEnvAdd)) {
        try {
            $recorded = Get-Content -LiteralPath $rootEnvAdd -Raw -ErrorAction Stop | ConvertFrom-Json
            foreach ($prop in @($recorded.PSObject.Properties)) {
                if (-not $prop.Name) { continue }
                $value = if ($prop.Value -is [array]) { @($prop.Value) -join ';' } else { [string]$prop.Value }
                $envSet[$prop.Name] = Resolve-ScoopManifestValue -Value $value -AppDir $currentDir -Version $version `
                    -PersistDir $persistDir -BucketsDir $bucketsDir -ScoopDir $root
            }
        } catch { }
    }
    # A persisted PATH entry is only useful when it exists.
    $envAddPath = @($envAddPath | Where-Object { Test-Path -LiteralPath $_ })

    $description = $null
    if ($manifest -and $manifest.description) { $description = [string]$manifest.description }

    $inventory = [ordered]@{
        key          = $key
        package      = $pkg
        version      = $version
        arch         = $arch
        bucket       = $bucket
        installed    = $installedText
        path         = $root
        app_dir      = $currentDir
        installed_ok = $installedOk
        description  = $description
        bins         = @($bins)
        shortcuts    = @($shortcuts)
        shims        = @($shims)
        entry_points = @($points)
        env_add_path = @($envAddPath)
        env_set      = $envSet
    }
    if ($WithSize) { $inventory['size'] = (Get-CacheDirSize -Path $root) }
    return $inventory
}

function Get-CachedEntryPoints {
    # Flattened, filterable view of every runnable entry point in the cache.
    # Used by `cache find` and by --cached-only runs that were given a bin name
    # rather than a package name (`scoopx --cached-only aria2c`).
    param([string]$Filter)
    $points = @()
    foreach ($en in @(Get-CacheEntries)) {
        if (-not (Test-Path -LiteralPath $en.Path)) { continue }
        if ($Filter -and ($en.Package -notlike "*$Filter*") -and ($en.Key -notlike "*$Filter*")) { continue }
        $inv = Get-CacheEntryInventory -Entry $en
        if (-not $inv.installed_ok) { continue }
        foreach ($p in @($inv.entry_points)) {
            $points += [PSCustomObject]@{
                Name    = [string]$p.label
                Kind    = [string]$p.kind
                Path    = [string]$p.path
                Args    = @($p.args)
                Package = $inv.package
                Version = $inv.version
                Arch    = $inv.arch
                Key     = $inv.key
                Root    = $inv.path
            }
        }
    }
    return $points
}

function Find-CachedEntryPoint {
    # Match a bin/shim/shortcut name against the cache. Exact label, exact file
    # name with or without its extension, and exact stem; nothing fuzzy, because
    # this decides what `--cached-only <name>` runs. Newest root wins when the
    # same package was cached twice.
    param([string]$Name)
    if (-not $Name) { return $null }
    $want = $Name
    if ($want.EndsWith('.lnk', [StringComparison]::OrdinalIgnoreCase)) { $want = $want.Substring(0, $want.Length - 4) }
    $wantExe = if ($want.EndsWith('.exe', [StringComparison]::OrdinalIgnoreCase)) { $want } else { "$want.exe" }
    $wantStem = [IO.Path]::GetFileNameWithoutExtension($want)

    $hits = @(Get-CachedEntryPoints | Where-Object {
        ($_.Name -ieq $want) -or
        ([IO.Path]::GetFileName($_.Path) -ieq $wantExe) -or
        ([IO.Path]::GetFileNameWithoutExtension($_.Path) -ieq $wantStem) -or
        ($_.Name -ieq $wantStem)
    })
    if ($hits.Count -eq 0) { return $null }
    # Prefer a real bin, then a shortcut, then a shim: the same executable can
    # be exposed by all three.
    $rank = @{ 'bin' = 0; 'shortcut' = 1; 'shim' = 2 }
    $sorted = @($hits | Sort-Object @{ Expression = { $rank[$_.Kind] } }, Package)
    return $sorted[0]
}

function Invoke-CacheExport {
    # One read-only call that returns everything the cache can run, for
    # consumers that are not scoopx (DoRun's launcher).
    #
    # `cache list` has no paths, `listbin` reads the buckets instead of the cache
    # and prints text, and `binpath` installs (lock, possible download) - none of
    # them can be used to index the cache without re-implementing the layout:
    # helper directories (7zip/lessmsi) inside apps\, reused-dependency
    # junctions, and the two shim styles all need the same heuristics this
    # script already owns.
    #
    # Size is opt-in: measuring the cache recursively costs ~600 ms for 6.7 GB,
    # which is unacceptable for something a launcher calls on every rescan.
    param([string]$Filter, [bool]$WithSize, [bool]$Compress)

    Set-JsonOutputEncoding
    $cacheRoot = Join-Path $SCOOPX_DATA 'cache'
    $rows = @()
    foreach ($en in @(Get-CacheEntries)) {
        $exists = Test-Path -LiteralPath $en.Path
        if (-not $exists) { continue }
        if ($Filter) {
            $keyMatch = $en.Key -like "*$Filter*"
            $pkgMatch = $en.Package -and ($en.Package -like "*$Filter*")
            if (-not ($keyMatch -or $pkgMatch)) { continue }
        }
        $inv = Get-CacheEntryInventory -Entry $en -WithSize:$WithSize
        $pointCount = @($inv.entry_points).Count
        $status = if (-not $inv.installed_ok) { 'incomplete' }
                  elseif (-not $en.Indexed) { 'unindexed' }
                  elseif ($pointCount -eq 0) { 'no-entry-point' }
                  else { 'cached' }
        $row = [ordered]@{
            key          = $inv.key
            package      = $inv.package
            version      = $inv.version
            arch         = $inv.arch
            bucket       = $inv.bucket
            status       = $status
            indexed      = [bool]$en.Indexed
            installed    = $inv.installed
            path         = $inv.path
            app_dir      = $inv.app_dir
            description  = $inv.description
            bins         = @($inv.bins)
            shortcuts    = @($inv.shortcuts)
            shims        = @($inv.shims)
            entry_points = @($inv.entry_points)
            env_add_path = @($inv.env_add_path)
            env_set      = $inv.env_set
        }
        if ($WithSize) { $row['size'] = $inv.size }
        $rows += $row
    }
    $rows = @($rows | Sort-Object { $_.package }, { $_.version })

    $binCount = 0; $shortcutCount = 0; $pointCount = 0
    foreach ($r in $rows) {
        $binCount += @($r.bins).Count
        $shortcutCount += @($r.shortcuts).Count
        $pointCount += @($r.entry_points).Count
    }

    $doc = [ordered]@{
        version      = 1
        tool         = 'scoopx'
        tool_version = $VERSION
        generated    = (Get-Date).ToString('o')
        data_root    = $SCOOPX_DATA
        cache_root   = $cacheRoot
        counts       = [ordered]@{
            entries      = @($rows).Count
            bins         = $binCount
            shortcuts    = $shortcutCount
            entry_points = $pointCount
        }
        entries      = @($rows)
    }
    Write-Output ($doc | ConvertTo-Json -Depth 10 -Compress:$Compress)
}

function Invoke-CacheFind {
    # `scoopx cache find <name> [--json]`: which cached package provides this
    # bin/shim/shortcut? The answer is what makes
    # `scoopx --cached-only <name>` possible without knowing the package.
    param([string]$Name, [bool]$AsJson)
    if (-not $Name) {
        Write-Host "Usage: scoopx cache find <name> [--json]"
        exit 1
    }
    if ($AsJson) { Set-JsonOutputEncoding }
    $all = @(Get-CachedEntryPoints)
    $want = $Name
    if ($want.EndsWith('.exe', [StringComparison]::OrdinalIgnoreCase)) { $want = $want.Substring(0, $want.Length - 4) }
    $hits = @($all | Where-Object {
        ($_.Name -ieq $Name) -or ($_.Name -ieq $want) -or
        ([IO.Path]::GetFileNameWithoutExtension($_.Path) -ieq $want)
    })

    if ($AsJson) {
        $payload = @($hits | Select-Object Name, Kind, Path, @{ Name = 'Args'; Expression = { @($_.Args) } },
            Package, Version, Arch, Key, Root)
        if ($payload.Count -eq 0) { Write-Output '[]' }
        elseif ($payload.Count -eq 1) { Write-Output ('[' + ($payload[0] | ConvertTo-Json -Depth 5) + ']') }
        else { $payload | ConvertTo-Json -Depth 5 }
    } elseif ($hits.Count -eq 0) {
        Write-Host "Not found in cache: $Name"
    } else {
        foreach ($h in @($hits | Sort-Object Package, Name)) {
            Write-Host ("  {0}  [{1}]  {2} {3}" -f $h.Path, $h.Kind, $h.Package, $h.Version)
        }
    }
    if ($hits.Count -eq 0) { exit 1 }
    exit 0
}

function Invoke-CacheList {
    # The single listing renderer for every cache view: `scoopx cache` (no
    # subcommand) and `scoopx cache list [pkg]`. There used to be two (`cached`
    # and `cache info`) with different column layouts; one is enough.
    param([string]$Filter, [bool]$AsJson)

    $entries = Get-CacheEntries
    $cacheRoot = Join-Path $SCOOPX_DATA 'cache'

    $rows = @()
    foreach ($en in $entries) {
        $exists = Test-Path -LiteralPath $en.Path
        $installed = $false
        if ($exists -and $en.Package) {
            $installed = Test-PackageInstalled -PkgDir (Join-Path (Join-Path $en.Path 'apps') $en.Package)
        }
        # 'unindexed' = usable root that index.json does not know about;
        # 'incomplete' = residue the next run will reinstall over.
        $status = if (-not $exists) { 'missing' }
                  elseif (-not $installed) { 'incomplete' }
                  elseif (-not $en.Indexed) { 'unindexed' }
                  else { 'cached' }
        $installedStr = '?'
        if ($en.Installed) {
            try { $installedStr = ([datetime]$en.Installed).ToString('yyyy-MM-dd') }
            catch { $installedStr = $en.Installed }
        }
        $rows += [PSCustomObject]@{
            package   = $(if ($en.Package) { $en.Package } else { '?' })
            version   = $(if ($en.Version) { $en.Version } else { '?' })
            arch      = $(if ($en.Arch) { $en.Arch } else { '?' })
            # Measuring a root walks it recursively (~600 ms for a 6.7 GB cache),
            # so --no-size exists for callers that poll this list.
            size      = $(if ($NO_SIZE) { $null } else { (Get-CacheDirSize -Path $en.Path) })
            status    = $status
            installed = $installedStr
            key       = $en.Key
        }
    }

    if ($Filter) {
        $rows = @($rows | Where-Object {
            $_.package -like "*$Filter*" -or $_.version -like "*$Filter*" -or $_.key -like "*$Filter*"
        })
    }

    if ($AsJson) {
        Set-JsonOutputEncoding
        $payload = @($rows | Sort-Object package, version, arch |
            Select-Object package, version, arch, size, status, installed, key)
        # Windows PowerShell 5.1 turns single-element arrays into bare objects,
        # so build the JSON array explicitly.
        if ($payload.Count -eq 0) { Write-Output '[]' }
        elseif ($payload.Count -eq 1) { Write-Output ('[' + ($payload[0] | ConvertTo-Json -Depth 4) + ']') }
        else { $payload | ConvertTo-Json -Depth 4 }
        # Same exit code as the human view: a filter that matched nothing is a
        # miss in both, otherwise a script cannot tell the two apart.
        if ($Filter -and $payload.Count -eq 0) { exit 1 }
        return
    }

    Write-Host "Scoopx cache: $cacheRoot`n"
    if ($rows.Count -eq 0) {
        if ($Filter) { Write-Host "  (no cached packages matching '$Filter')"; exit 1 }
        Write-Host "  (no cached packages)"
        return
    }

    Write-Host ("  {0,-22} {1,-14} {2,-7} {3,8}  {4,-10} {5,-13} {6}" -f 'PACKAGE', 'VERSION', 'ARCH', 'SIZE', 'STATUS', 'CACHED', 'KEY')
    foreach ($r in @($rows | Sort-Object package, version, arch)) {
        $sizeText = if ($null -eq $r.size) { '?' } else { "$([math]::Round($r.size/1MB,1)) MB" }
        Write-Host ("  {0,-22} {1,-14} {2,-7} {3,8}  {4,-10} {5,-13} {6}" -f $r.package, $r.version, $r.arch, $sizeText, $r.status, $r.installed, $r.key)
    }

    $cachedCount = @($rows | Where-Object { $_.status -eq 'cached' }).Count
    if ($NO_SIZE) {
        Write-Host "`nTotal: $cachedCount cached, $($rows.Count) entries (size not measured)"
        return
    }
    $totalSize = ($rows | Measure-Object -Property size -Sum).Sum
    Write-Host "`nTotal: $cachedCount cached, $($rows.Count) entries, $([math]::Round($totalSize/1MB,1)) MB"
}

function Verify-Cache {
    param([bool]$Fix)

    # The roots on disk are the source of truth; index.json is derived metadata
    # that can be rebuilt from them. Verify therefore walks the disk (not just
    # the index) and reports:
    #   FAIL  root gone, package incomplete/missing (failed install) or broken
    #         junction                 -> --fix removes the root
    #   ADOPT usable root absent from index.json or with stale metadata
    #                                  -> --fix re-indexes it from disk
    #   DUPE  two roots for the same package+version (older keys kept the
    #         package's on-disk casing) -> --fix keeps the newest
    $idxPath = Join-Path $SCOOPX_DATA 'index.json'

    $entries = @(Get-CacheEntries)
    if ($entries.Count -eq 0) { Write-Host "No cache found."; return }

    $idx = $null
    if (Test-Path -LiteralPath $idxPath) {
        try { $idx = Get-Content -LiteralPath $idxPath -Raw -ErrorAction Stop | ConvertFrom-Json } catch { $idx = $null }
    }
    if (-not $idx) { $idx = [PSCustomObject]@{ version = 1; entries = [PSCustomObject]@{} } }
    if (-not $idx.entries) { $idx | Add-Member -NotePropertyName entries -NotePropertyValue ([PSCustomObject]@{}) -Force }

    $broken = @(); $adopt = @(); $healthy = @(); $total = 0
    foreach ($en in $entries) {
        $key = $en.Key
        $cp = $en.Path
        $issues = @()
        $notes = @()
        $total++

        $appsDir = Join-Path $cp 'apps'
        $appsItems = @()
        if (Test-Path -LiteralPath $appsDir) {
            $appsItem = Get-Item -LiteralPath $appsDir -Force
            if ($appsItem.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                $issues += "apps is a junction into the real Scoop (must be a plain directory)"
            } else {
                $appsItems = @(Get-ChildItem -LiteralPath $appsDir -Directory -Force -ErrorAction SilentlyContinue)
            }
        }
        # A root may hold more than one real directory: older installs unpacked
        # Scoop's helpers (7zip/lessmsi/innounp/dark) next to the package, so
        # `apps\` alone is ambiguous. Get-RootOwnPackage prefers the name that
        # reproduces the root's key, then the indexed one, then a non-helper.
        $ownPkgs = @($appsItems | Where-Object { -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) })
        $pkg = Get-RootOwnPackage -RootKey $key -RootPath $cp -IndexPackage $en.Package

        if (-not (Test-Path -LiteralPath $cp)) {
            $issues += "cache dir missing (index entry without a directory)"
        } else {
            # 1. Top-level persist/cache junctions must resolve.
            foreach ($sub in @('persist', 'cache')) {
                $subPath = Join-Path $cp $sub
                if (-not (Test-Path -LiteralPath $subPath)) { continue }
                $subItem = Get-Item -LiteralPath $subPath -Force
                if ($subItem.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                    $subTarget = @($subItem.Target)[0]
                    if (-not $subTarget -or -not (Test-Path -LiteralPath $subTarget)) { $issues += "$sub junction broken -> $subTarget" }
                }
            }

            # 2. Reused dependencies (--deps real/scoopx) are junctions in apps\
            #    pointing at the real Scoop; they dangle if it was uninstalled.
            foreach ($dep in $appsItems) {
                if (-not ($dep.Attributes -band [IO.FileAttributes]::ReparsePoint)) { continue }
                if ($pkg -and ($dep.Name -ieq $pkg)) { continue }
                $depTarget = @($dep.Target)[0]
                if ($depTarget -and -not (Test-Path -LiteralPath $depTarget)) { $issues += "reused dependency '$($dep.Name)' dangles -> $depTarget" }
            }

            # 3. The package itself: an empty `current` is failed-install residue,
            #    exactly the state that made `scoopx XXX` report "Not found".
            if (-not $pkg) {
                $issues += "no package directory in apps\ (residue of a failed install)"
            } elseif (-not @($ownPkgs | Where-Object { $_.Name -ieq $pkg })) {
                $issues += "package '$pkg' missing from apps\ (only reused dependency links)"
            } elseif (-not (Test-PackageInstalled -PkgDir (Join-Path $appsDir $pkg))) {
                $issues += "package '$pkg' is incomplete (empty current / no files) - failed install residue"
            } else {
                # Manifest: <buckets>\<bucket>\bucket\<pkg>.json (PowerShell does not
                # recurse into the buckets junctions, so look inside them explicitly),
                # falling back to the manifest scoop saved next to the app.
                $manifest = $null
                $bucketsDir = Join-Path $cp 'buckets'
                if (Test-Path -LiteralPath $bucketsDir) {
                    foreach ($b in (Get-ChildItem -LiteralPath $bucketsDir -Directory -Force -ErrorAction SilentlyContinue)) {
                        $hit = Get-ChildItem (Join-Path $b.FullName 'bucket') -Filter "$pkg.json" -File -Force -ErrorAction SilentlyContinue |
                            Select-Object -First 1
                        if ($hit) { $manifest = $hit; break }
                    }
                }
                if (-not $manifest) {
                    $appManifest = Join-Path (Join-Path (Join-Path $cp 'apps') $pkg) 'current\manifest.json'
                    if (Test-Path -LiteralPath $appManifest) { $manifest = Get-Item -LiteralPath $appManifest -Force }
                }
                if (-not $manifest) {
                    # Not fatal: minifests are copied for info only. Missing
                    # means the buckets junction is gone; bins still resolve by
                    # name under current\. Deleting a working install over this
                    # would be worse than leaving it alone.
                    $notes += "manifest missing (buckets junction gone; bins resolve by file name)"
                } else {
                    try { Get-Content -LiteralPath $manifest.FullName -Raw | ConvertFrom-Json | Out-Null }
                    catch { $issues += "manifest corrupt: $($_.Exception.Message)" }
                }
            }

            # 4. env_add.json parseable
            $envAdd = Join-Path $cp 'env_add.json'
            if (Test-Path -LiteralPath $envAdd) {
                try { Get-Content -LiteralPath $envAdd -Raw | ConvertFrom-Json | Out-Null }
                catch { $issues += "env_add.json corrupt" }
            }
        }

        if ($issues.Count -gt 0) {
            $verStr = $(if ($en.Version) { $en.Version } else { '?' })
            $label = $(if ($pkg) { $pkg } elseif ($en.Package) { $en.Package } else { '?' })
            Write-Host "  FAIL  $label $verStr [$key]" -ForegroundColor Red
            foreach ($i in $issues) { Write-Host "        - $i" -ForegroundColor Yellow }
            $broken += @{ Key = $key; Path = $cp; Package = $pkg; Issues = $issues }
        } else {
            $meta = Get-CacheRootMetadata -Root $cp -Package $pkg
            $rec = @{ Key = $key; Path = $cp; Package = $pkg; Meta = $meta; Indexed = $en.Indexed }
            $healthy += $rec
            # Any disagreement between the derived metadata and the disk counts as
            # stale: an unindexed root, a missing or different version/arch, or a
            # package name that no longer matches the directory.
            $stale = (-not $en.Indexed) -or
                ($en.Version -cne $meta.Version) -or
                ($en.Arch -cne $meta.Arch) -or
                ($en.Package -cne $meta.Package)
            if ($stale) {
                # Show why: the index says something other than the disk does.
                $was = @()
                if (-not $en.Indexed) { $was += 'not in index.json' }
                else {
                    if ($en.Package -cne $meta.Package) { $was += "package=$($en.Package)" }
                    if ($en.Version -cne $meta.Version) { $was += "version=$($en.Version)" }
                    if ($en.Arch -cne $meta.Arch) { $was += "arch=$($en.Arch)" }
                }
                Write-Host "  ADOPT $pkg $($meta.Version) $($meta.Arch) [$key]  (index: $($was -join ', '))" -ForegroundColor Cyan
                $adopt += $rec
            } else {
                Write-Host "  OK    $pkg $verStr [$key]"
            }
            foreach ($n in $notes) { Write-Host "        - $n" -ForegroundColor Yellow }
        }
    }

    # Duplicate roots: the key ignores the version and older keys kept the
    # package's on-disk casing, so `aria2` and `Aria2` can own two roots holding
    # the same files. Keep the newest.
    $groups = @{}
    foreach ($rec in $healthy) {
        if (-not $rec.Package) { continue }
        $g = $rec.Package.ToLowerInvariant() + '/' + $rec.Meta.Version + '/' + $rec.Meta.Arch
        if (-not $groups.ContainsKey($g)) { $groups[$g] = @() }
        $groups[$g] = @($groups[$g]) + $rec
    }
    $dupes = @()
    foreach ($g in @($groups.Keys)) {
        $recs = @($groups[$g])
        if ($recs.Count -lt 2) { continue }
        $sorted = @($recs | Sort-Object {
            if ($_.Meta.Installed) { [datetime]$_.Meta.Installed } else { (Get-Item -LiteralPath $_.Path -Force).LastWriteTime }
        } -Descending)
        $keep = $sorted[0]
        for ($n = 1; $n -lt $sorted.Count; $n++) {
            $dup = $sorted[$n]
            Write-Host "  DUPE  $($dup.Package) [$($dup.Key)] duplicate of [$($keep.Key)]" -ForegroundColor Yellow
            $dupes += @{ Key = $dup.Key; Path = $dup.Path; Package = $dup.Package; Issues = @("duplicate of [$($keep.Key)]") }
        }
    }

    $removable = @($broken) + @($dupes)

    # A healthy root can still be wasting space: `upgrade` keeps the version it
    # replaced until something removes it, and nothing does unless `cache clean`
    # is run. Report it here so the pile-up shows up in a health check instead of
    # being discovered by hand.
    $staleVersions = 0
    $staleBytes = 0
    foreach ($rec in $healthy) {
        $state = Get-SupersededVersionDirs -PkgDir (Join-Path (Join-Path $rec.Path 'apps') $rec.Package)
        $staleVersions += $state.Superseded.Count
        $staleBytes += $state.Bytes
    }

    Write-Host ""
    Write-Host ("Result: {0} checked, {1} broken, {2} to adopt, {3} duplicate" -f $total, $broken.Count, $adopt.Count, $dupes.Count)
    if ($staleVersions -gt 0) {
        Write-Host ("Note: {0} superseded version director{1} inside healthy roots, {2} MB reclaimable - run 'scoopx cache clean'." -f $staleVersions, $(if ($staleVersions -eq 1) { 'y' } else { 'ies' }), ([math]::Round($staleBytes/1MB, 1)))
    }

    if (-not $Fix) {
        if ($removable.Count -gt 0 -or $adopt.Count -gt 0) {
            Write-Host "Run 'scoopx cache verify --fix' to remove broken roots and re-index usable ones."
        }
        return
    }
    if ($removable.Count -eq 0 -and $adopt.Count -eq 0) { Write-Host "Nothing to fix."; return }

    # --fix deletes roots and rewrites index.json: shared writes.
    $null = Enter-ScoopxLock
    try {
    Write-Host "`nFixing..."
    $removed = @{}
    foreach ($r in $removable) {
        if (Test-Path -LiteralPath $r.Path) { Remove-CacheRoot -Path $r.Path }
        if ($idx.entries.PSObject.Properties[$r.Key]) { $idx.entries.PSObject.Properties.Remove($r.Key) }
        $removed[$r.Key] = $true
        $label = if ($r.Package) { $r.Package } else { '?' }
        Write-Host "  Removed:     $($r.Key)  $label"
    }
    foreach ($a in $adopt) {
        if ($removed.ContainsKey($a.Key)) { continue }
        $entry = [ordered]@{
            package   = $a.Meta.Package
            version   = $a.Meta.Version
            arch      = $a.Meta.Arch
            installed = $a.Meta.Installed
        }
        if ($a.Meta.Bucket) { $entry.bucket = $a.Meta.Bucket }
        $idx.entries | Add-Member -NotePropertyName $a.Key -NotePropertyValue $entry -Force
        Write-Host "  Re-indexed:  $($a.Key)  $($a.Meta.Package) $($a.Meta.Version) $($a.Meta.Arch)"
    }
    $idx.version = 1
    $idx | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $idxPath -Encoding UTF8
    Write-Host "Fixed: $($removable.Count) removed, $($adopt.Count) re-indexed."
    } finally { Exit-ScoopxLock }
}

function Invoke-Cache {
    # One entry point for every cache view, with exactly one spelling per action:
    #   scoopx cache                -> list (the default view)
    #   scoopx cache list [pkg]     -> same list, optionally filtered
    #   scoopx cache export [pkg]   -> JSON inventory with paths, args and env
    #   scoopx cache find <name>    -> which cached package provides this bin
    #   scoopx cache verify [--fix] -> diff the roots on disk against index.json
    #   scoopx cache purge [pkg]    -> delete a root (or all of them)
    # There is no `cache <pkg>` shorthand: a bare package name used to mean
    # `purge`, which silently deleted a cache root.
    param([string]$Subcommand, [string]$Target)

    if (-not $Subcommand -or $Subcommand -eq 'list') {
        # The listing is the default; `cache info` was a second renderer of the
        # same data with a different layout, so it is gone.
        Invoke-CacheList -Filter $Target -AsJson $JSON_OUT
        return
    }

    if ($Subcommand -eq 'export') {
        Invoke-CacheExport -Filter $Target -WithSize:$SIZE_REQUESTED -Compress:$JSON_COMPRESS
        return
    }

    if ($Subcommand -eq 'find') {
        Invoke-CacheFind -Name $Target -AsJson $JSON_OUT
        return
    }

    if ($Subcommand -eq 'purge') {
        # Purging deletes roots another run may be installing into, and a
        # concurrent `verify --fix` re-indexes the same ones. Serialise.
        $null = Enter-ScoopxLock
        try { Invoke-CachePurge -Target $Target } finally { Exit-ScoopxLock }
        return
    }

    Write-Host "Unknown subcommand: $Subcommand"
    Write-Host "Usage: scoopx cache [list|clean|export|find|purge|verify] [package]"
    exit 1
}

function Get-SupersededVersionDirs {
    # Version directories inside apps\<pkg>\ that the current install no longer
    # needs. Scoop keeps the version it replaced after `scoop update`, and only
    # `scoop cleanup` removes it; scoopx runs the update but never the cleanup,
    # so every upgrade leaves the old version behind.
    #
    # Covers both layouts Scoop produces:
    #   normal  : `current` is a junction -> <version dir>
    #   reverse : <version dir> is a link -> `current`   (what these roots use)
    # Returns Current = the version name that must be kept, Superseded = the
    # directories that can go, Bytes = their size.
    param([string]$PkgDir)

    $result = [PSCustomObject]@{ Current = $null; Superseded = @(); Bytes = 0 }
    if (-not $PkgDir -or -not (Test-Path -LiteralPath $PkgDir)) { return $result }

    $currentDir = Join-Path $PkgDir 'current'
    $vers = @(Get-ChildItem -LiteralPath $PkgDir -Directory -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -ne 'current' })
    if ($vers.Count -eq 0) { return $result }

    $curName = $null
    if (Test-Path -LiteralPath $currentDir) {
        $curItem = Get-Item -LiteralPath $currentDir -Force -ErrorAction SilentlyContinue
        if ($curItem -and ($curItem.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            $target = @($curItem.Target)[0]
            if ($target) { $curName = Split-Path -Leaf $target }
        } else {
            # Reverse mode: the current version is the link that points at 'current'.
            foreach ($v in $vers) {
                $vi = Get-Item -LiteralPath $v.FullName -Force -ErrorAction SilentlyContinue
                if (-not ($vi -and ($vi.Attributes -band [IO.FileAttributes]::ReparsePoint))) { continue }
                $vt = @($vi.Target)[0]
                if ($vt -and ((Split-Path -Leaf $vt) -eq 'current')) { $curName = $v.Name; break }
            }
        }
    }
    if (-not $curName) {
        # No current link to follow: treat the newest version as current, the same
        # fallback Scoop uses.
        $curName = @($vers | Sort-Object Name -Descending)[0].Name
    }

    $result.Current = $curName
    $result.Superseded = @($vers | Where-Object { $_.Name -ne $curName })
    foreach ($d in $result.Superseded) { $result.Bytes += (Get-CacheDirSize -Path $d.FullName) }
    return $result
}

function Invoke-CacheClean {
    # `scoopx cache clean [pkg...] [--dry-run]`: delete the version directories
    # a previous upgrade left behind, inside the roots - not the roots
    # themselves, which is `cache purge`.
    #
    # Native rather than delegating to `scoop cleanup`: one Scoop process per
    # package is not worth it, and `scoop cleanup -k` deletes from the download
    # cache, which belongs to the real Scoop and is deliberately never touched.
    # Remove-CacheRoot is reused so a junction inside a version directory is
    # unlinked, never followed.
    param([string[]]$Packages, [bool]$DryRun)

    $names = @($Packages | Where-Object { $_ -and ($_ -notlike '-*') })
    $entries = @(Get-CacheEntries)
    if ($entries.Count -eq 0) { Write-Host "No cache found."; return 0 }

    $rows = @()
    $totalBytes = 0
    foreach ($en in $entries) {
        if (-not $en.Package) { continue }
        if ($names.Count -gt 0 -and
            -not @($names | Where-Object { ($_ -ieq $en.Package) -or ($_ -ieq $en.Key) }).Count) { continue }
        $pkgDir = Join-Path (Join-Path $en.Path 'apps') $en.Package
        $state = Get-SupersededVersionDirs -PkgDir $pkgDir
        if ($state.Superseded.Count -eq 0) { continue }
        $totalBytes += $state.Bytes
        $rows += [PSCustomObject]@{
            Package = $en.Package
            Current = $state.Current
            Dirs    = $state.Superseded
            Bytes   = $state.Bytes
        }
    }

    if ($rows.Count -eq 0) {
        if ($names.Count -gt 0) {
            foreach ($n in $names) {
                if (-not @($entries | Where-Object { $_.Package -and ($_.Package -ieq $n) }).Count) {
                    Write-Host "  $n : not in the scoopx cache" -ForegroundColor Red
                } else { Write-Host "  $n : nothing to clean (only its current version is present)" }
            }
            return 1
        }
        Write-Host "Nothing to clean: every cached package keeps only its current version."
        return 0
    }

    $removed = 0
    $freedBytes = 0
    $planned = 0
    foreach ($r in $rows) {
        $wouldGo = @($r.Dirs | ForEach-Object { $_.Name })
        if ($DryRun) {
            $planned += $wouldGo.Count
            Write-Host ("  {0,-16} keeps {1,-16} would remove [{2}]  {3} MB" -f $r.Package, $r.Current, ($wouldGo -join ', '), ([math]::Round($r.Bytes/1MB, 1)))
            continue
        }
        $gone = @()
        foreach ($d in $r.Dirs) {
            $size = Get-CacheDirSize -Path $d.FullName
            Remove-CacheRoot -Path $d.FullName
            if (Test-Path -LiteralPath $d.FullName) {
                if ($VERBOSE) { Write-Host "  could not remove $($d.FullName)" -ForegroundColor Yellow }
                continue
            }
            $gone += $d.Name
            $removed++
            $freedBytes += $size
        }
        Write-Host ("  {0,-16} kept {1,-16} removed [{2}]" -f $r.Package, $r.Current, ($gone -join ', '))
    }

    if ($DryRun) {
        $mb = [math]::Round($totalBytes/1MB, 1)
        Write-Host "`nDry run: $planned version director$(if ($planned -eq 1) { 'y' } else { 'ies' }) would be removed, $mb MB freed. Re-run without --dry-run to apply."
    } else {
        $mb = [math]::Round($freedBytes/1MB, 1)
        Write-Host "`nClean: $removed version director$(if ($removed -eq 1) { 'y' } else { 'ies' }) removed, $mb MB freed."
    }
    return 0
}

function Invoke-CachePurge {
    param([string]$Target)

    $idxPath = Join-Path $SCOOPX_DATA 'index.json'
    $cacheDir = Join-Path $SCOOPX_DATA 'cache'
    if (-not (Test-Path -LiteralPath $cacheDir)) { Write-Host "No cache found."; return }

    if ($Target) {
        # Match index entries AND roots on disk. index.json only lists
        # successful installs, so a failed install must still be purgeable.
        $keys = @()
        $idx = $null
        if (Test-Path -LiteralPath $idxPath) {
            try {
                $idx = Get-Content -LiteralPath $idxPath -Raw | ConvertFrom-Json
                foreach ($k in @($idx.entries.PSObject.Properties.Name)) {
                    $e = $idx.entries.$k
                    if (($k -ieq $Target) -or ($e.package -and ($e.package -ieq $Target))) { $keys += $k }
                }
            } catch { $idx = $null }
        }
        foreach ($k in (Find-CacheRootsForPackage -Package $Target)) {
            if ($keys -notcontains $k) { $keys += $k }
        }
        if ($keys.Count -eq 0) { Write-Host "Package '$Target' not found in cache."; exit 1 }

        foreach ($k in $keys) {
            $cp = Join-Path $cacheDir $k
            if (Test-Path -LiteralPath $cp) {
                $size = Get-CacheDirSize -Path $cp
                Remove-CacheRoot -Path $cp
                if (Test-Path -LiteralPath $cp) {
                    Write-Host "  Could not remove $k ($cp)" -ForegroundColor Red
                    continue
                }
                Write-Host "  Removed $Target ($k)  ($([math]::Round($size/1MB,1)) MB)"
            } else {
                Write-Host "  $k ($Target)  (already missing)"
            }
            if ($idx -and $idx.entries.PSObject.Properties[$k]) {
                $idx.entries.PSObject.Properties.Remove($k)
            }
        }
        if ($idx) { $idx | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $idxPath -Encoding UTF8 }
    } else {
        Write-Host "Purging scoopx cache..."
        $totalSize = 0; $count = 0
        foreach ($dir in @(Get-ChildItem -LiteralPath $cacheDir -Directory -Force -ErrorAction SilentlyContinue)) {
            $size = Get-CacheDirSize -Path $dir.FullName
            $totalSize += $size; $count++
            Write-Host "  $($dir.Name)  ($([math]::Round($size/1MB,1)) MB)"
            # Remove-CacheRoot unlinks the junctions into the real Scoop first,
            # so a purge can never delete the real persist/ or the reused
            # dependency copies living in the real apps\.
            Remove-CacheRoot -Path $dir.FullName
            if (Test-Path -LiteralPath $dir.FullName) {
                Write-Host "  Could not remove $($dir.Name)" -ForegroundColor Red
            }
        }
        @{ version = 1; entries = @{} } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $idxPath -Encoding UTF8
        Write-Host "Purged $count entries ($([math]::Round($totalSize/1MB,1)) MB freed)"
    }
}

# ============================================================================
# Upgrade: move cache roots to the current manifest version
# ============================================================================

function Set-CacheIndexEntry {
    # Rewrite one root's row in index.json from the metadata read off the disk.
    # Needed after an upgrade: the key is a hash of package//arch (deliberately
    # version-less), so the version only exists in the index and in the root.
    param([string]$Key, $Meta)
    if (-not $Key -or -not $Meta) { return }
    $idxPath = Join-Path $SCOOPX_DATA 'index.json'
    $idx = $null
    if (Test-Path -LiteralPath $idxPath) {
        try { $idx = Get-Content -LiteralPath $idxPath -Raw -ErrorAction Stop | ConvertFrom-Json } catch { $idx = $null }
    }
    if (-not $idx) { $idx = [PSCustomObject]@{ version = 1; entries = [PSCustomObject]@{} } }
    if (-not $idx.entries) { $idx | Add-Member -NotePropertyName entries -NotePropertyValue ([PSCustomObject]@{}) -Force }
    if (-not $idx.version) { $idx | Add-Member -NotePropertyName version -NotePropertyValue 1 -Force }
    $entry = [ordered]@{
        package   = $Meta.Package
        version   = $Meta.Version
        arch      = $Meta.Arch
        installed = $Meta.Installed
    }
    if ($Meta.Bucket) { $entry.bucket = $Meta.Bucket }
    $idx.entries | Add-Member -NotePropertyName $Key -NotePropertyValue $entry -Force
    $idx | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $idxPath -Encoding UTF8
}

function Get-CacheRootKeyKind {
    # Whether a root's key is the version-less one (`scoopx pkg`, the root an
    # upgrade may replace) or a pinned one (`scoopx pkg@1.2`, `pkg@latest`,
    # which were asked for exactly that version). The key is a hash, so the only
    # way to tell is to reproduce it for every architecture the key could use.
    param([string]$Key, [string]$Package, [string]$Version, [string]$Arch)
    if (-not $Key -or -not $Package) { return 'unknown' }
    $arches = @()
    if ($Arch) { $arches += $Arch }
    foreach ($a in @('64bit', '32bit', 'arm64', 'unknown')) {
        if ($arches -notcontains $a) { $arches += $a }
    }
    foreach ($a in $arches) {
        if ((Get-CacheDirHash -Package $Package -PackageVersion $null -Arch $a) -eq $Key) { return 'unpinned' }
    }
    if ($Version) {
        foreach ($a in $arches) {
            if ((Get-CacheDirHash -Package $Package -PackageVersion $Version -Arch $a) -eq $Key) { return 'pinned' }
        }
    }
    return 'unknown'
}

function New-ScoopConfigHome {
    # `scoop update <pkg>` also checks Scoop's own LAST_UPDATE stamp and, when it
    # is older than three hours, runs a full Scoop self-update plus bucket sync
    # before touching the app. In a throwaway root that would git-clone Scoop
    # into `<cache>\apps\scoop` and rewrite the user's config.json. Point Scoop
    # at a copy of the real config with LAST_UPDATE set to now instead: proxy,
    # aria2 and every other setting survive, the self-update is skipped, and any
    # config write lands in the copy.
    #
    # Returns a directory to use as XDG_CONFIG_HOME ("<dir>\scoop\config.json"
    # is what Scoop reads), or $null when no copy could be prepared.
    $realConfigHome = if ($env:XDG_CONFIG_HOME) { $env:XDG_CONFIG_HOME } else { Join-Path $env:USERPROFILE '.config' }
    $realConfig = Join-Path (Join-Path $realConfigHome 'scoop') 'config.json'

    $temp = Join-Path $env:TEMP "scoopx_cfg_$([guid]::NewGuid().ToString('N').Substring(0,8))"
    $dir = Join-Path $temp 'scoop'
    try {
        New-Item -ItemType Directory -Path $dir -Force -ErrorAction Stop | Out-Null
        $cfg = $null
        if (Test-Path -LiteralPath $realConfig) {
            try { $cfg = Get-Content -LiteralPath $realConfig -Raw -ErrorAction Stop | ConvertFrom-Json } catch { $cfg = $null }
        }
        if (-not $cfg) { $cfg = [PSCustomObject]@{} }
        $cfg | Add-Member -NotePropertyName last_update -NotePropertyValue ((Get-Date).ToString('o')) -Force
        $cfg | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $dir 'config.json') -Encoding UTF8
        if ($VERBOSE) { Write-Host "[verbose] Scoop config redirected to $temp (LAST_UPDATE=now, no self-update)" }
        return $temp
    } catch {
        if ($VERBOSE) { Write-Host "[verbose] Could not prepare a throwaway Scoop config: $($_.Exception.Message)" -ForegroundColor Yellow }
        try { Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue } catch { }
        return $null
    }
}

function ConvertTo-PsSingleQuoted {
    # A value as a PowerShell single-quoted literal, for building the -Command
    # text a parallel worker runs. Single quotes only: Start-Process quotes the
    # whole -Command argument, so double quotes inside it would be mangled.
    param([string]$Value)
    if ($null -eq $Value) { return "''" }
    return "'" + ([string]$Value).Replace("'", "''") + "'"
}

function Report-UpgradeFailure {
    param($Target, [string]$Message, [array]$Output)
    if ($Message) {
        Write-Host "  $($Target.Package) : upgrade failed: $Message" -ForegroundColor Red
        return
    }
    Write-Host "  $($Target.Package) : scoop update failed" -ForegroundColor Red
    foreach ($line in @($Output)) { if ($line) { Write-Host "    $line" } }
}

function Report-UpgradeInUse {
    param($Target)
    # Scoop refuses to touch an app that is running (a detached scoopx run may
    # still hold it); nothing was changed.
    Write-Host "  $($Target.Package) : in use by a running process, skipped" -ForegroundColor Yellow
}

function Complete-UpgradeTarget {
    # After a successful `scoop update`: refresh index.json and env_add.json from
    # the new install, and report what happened. Returns 'upgraded' or 'current'.
    param($Target, $Manifest)
    $after = Get-CacheRootMetadata -Root $Target.Root -Package $Target.Package
    Set-CacheIndexEntry -Key $Target.Key -Meta $after

    # A new version may change the manifest's env_add; Run-WithEnv replays it
    # from this file, so it is refreshed (or dropped when the new manifest no
    # longer declares one).
    $envAddPath = Join-Path $Target.Root 'env_add.json'
    if ($Manifest.env_add) {
        $envAdd = @{}
        foreach ($prop in $Manifest.env_add.PSObject.Properties) { $envAdd[$prop.Name] = $prop.Value }
        $envAdd | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath $envAddPath -Encoding UTF8
    } else {
        Remove-Item -LiteralPath $envAddPath -Force -ErrorAction SilentlyContinue
    }

    $now = if ($after -and $after.Version) { [string]$after.Version } else { [string]$Manifest.version }
    if ($now -eq [string]$Target.Version) {
        Write-Host "  $($Target.Package) $now : already current (scoop changed nothing)"
        return 'current'
    }
    Write-Host "  $($Target.Package) : $($Target.Version) -> $now" -ForegroundColor Green
    return 'upgraded'
}

function Remove-EmptyScoopAppsFolders {
    # Drop the now-empty folders Scoop leaves behind in
    # "Start Menu\Programs\Scoop Apps" once its shortcuts were moved out.
    foreach ($name in @('StartMenu', 'CommonStartMenu')) {
        try {
            $root = [Environment]::GetFolderPath($name)
            if (-not $root) { continue }
            $scoopApps = Join-Path (Join-Path $root 'Programs') 'Scoop Apps'
            if (-not (Test-Path $scoopApps)) { continue }
            for ($i = 0; $i -lt 5; $i++) {
                $empty = @(Get-ChildItem $scoopApps -Recurse -Directory -Force -ErrorAction SilentlyContinue |
                    Sort-Object { $_.FullName.Length } -Descending |
                    Where-Object { -not (Get-ChildItem $_.FullName -Force -ErrorAction SilentlyContinue) })
                if ($empty.Count -eq 0) { break }
                foreach ($d in $empty) { Remove-Item -LiteralPath $d.FullName -Force -Recurse -ErrorAction SilentlyContinue }
            }
        } catch {}
    }
}

function Restore-BatchShortcuts {
    # Undo the shortcuts a parallel upgrade batch left in the real Start
    # Menu/Desktop. A pre-existing link that was overwritten is restored from
    # the snapshot; a new link is moved into the `shortcuts` store of the cache
    # root it points at (the same store an install uses); a link that points
    # nowhere in the cache is removed, never left in the user's menus.
    # Returns the number of links that were affected.
    param(
        $Before,
        [string]$CacheRoot
    )
    if ($null -eq $Before) { return 0 }
    $affected = 0

    foreach ($root in (Get-ShortcutFolders)) {
        $files = @(Get-ChildItem $root -Recurse -File -Filter '*.lnk' -Force -ErrorAction SilentlyContinue |
            ForEach-Object { $_.FullName })
        foreach ($f in $files) {
            $hash = Get-FileHashString -Path $f
            if ($Before.ContainsKey($f)) {
                if (-not $hash -or $hash -eq $Before[$f].Hash) { continue }
                $backup = $Before[$f].Backup
                if ($backup -and (Test-Path -LiteralPath $backup)) {
                    try {
                        Copy-Item -LiteralPath $backup -Destination $f -Force -ErrorAction Stop
                        $affected++
                        if ($VERBOSE) { Write-Host "[verbose] Restored pre-existing shortcut: $f" }
                        continue
                    } catch {}
                }
            }

            $affected++
            $info = Get-ShortcutLinkInfo -LinkPath $f -CacheRoot $CacheRoot
            $owner = $null
            if ($info -and $info.Hash) {
                $candidate = Join-Path $CacheRoot $info.Hash
                if (Test-Path -LiteralPath (Join-Path $candidate 'apps')) { $owner = $candidate }
            }
            if (-not $owner) {
                Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue
                if ($VERBOSE) { Write-Host "[verbose] Removed shortcut from real menus: $f" }
                continue
            }
            $destDir = Join-Path $owner 'shortcuts'
            New-Item -ItemType Directory -Path $destDir -Force -ErrorAction SilentlyContinue | Out-Null
            $leaf = [IO.Path]::GetFileName($f)
            $dest = Join-Path $destDir $leaf
            if (Test-Path -LiteralPath $dest) {
                # Name already in the store: it is the previous version's link
                # for the same package, so it is replaced; anything else keeps
                # both, like Restore-ShortcutsAfterInstall does.
                $old = Get-ShortcutLinkInfo -LinkPath $dest -CacheRoot $CacheRoot
                $samePackage = $old -and $info -and ($old.Package -ieq $info.Package)
                if (-not $samePackage) {
                    $dest = Join-Path $destDir ("{0}-{1}.lnk" -f [IO.Path]::GetFileNameWithoutExtension($leaf), [guid]::NewGuid().ToString('N').Substring(0, 8))
                }
            }
            try {
                Move-Item -LiteralPath $f -Destination $dest -Force -ErrorAction Stop
                if ($VERBOSE) { Write-Host "[verbose] Moved shortcut to $dest" }
            } catch {
                Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue
            }
        }
    }

    Remove-EmptyScoopAppsFolders
    return $affected
}

function Start-ScoopUpdateWorker {
    # One `scoop update <pkg>` in its own process, with its cache root, download
    # cache and config home in the child's environment. Setting them per child
    # is what lets several roots be upgraded at the same time: the parent's
    # process environment is never repointed.
    param(
        $Target,
        [string]$DownloadCache,
        [string]$ConfigHome,
        [string]$OutPath
    )
    $code = @(
        ('$env:SCOOP = ' + (ConvertTo-PsSingleQuoted $Target.Root)),
        ('$env:SCOOP_CACHE = ' + (ConvertTo-PsSingleQuoted $DownloadCache)),
        ('$env:SCOOP_CACHE_DIR = ' + (ConvertTo-PsSingleQuoted $DownloadCache))
    )
    if ($ConfigHome) { $code += ('$env:XDG_CONFIG_HOME = ' + (ConvertTo-PsSingleQuoted $ConfigHome)) }
    $code += ('scoop update ' + (ConvertTo-PsSingleQuoted $Target.Package))
    return (Start-Process -FilePath (Get-ShellExe) `
        -ArgumentList @('-NoProfile', '-Command', ($code -join '; ')) `
        -NoNewWindow -RedirectStandardOutput $OutPath -RedirectStandardError "$OutPath.err" -PassThru)
}

function Invoke-UpgradeSerialTarget {
    # Upgrade one root through the per-package isolation path: its own Start
    # Menu redirect, its own journal, its own rollback. Used when --jobs is 1.
    # Returns 'upgraded', 'current' or 'failed'.
    param($Pending, [string]$DownloadCache, [string]$ConfigHome)
    $t = $Pending.Target
    if (-not $SILENT) { Write-Host "`r[scoopx] Upgrading $($t.Package) $($t.Version) -> $($Pending.Latest)...                    " }
    $journal = New-InstallJournal -CacheDir $t.Root -CreatedRoot $false -DestDir (Join-Path $t.Root 'shortcuts')
    $run = $null
    try {
        $run = Invoke-ScoopInCacheRoot -CacheDir $t.Root -ScoopArgs @('update', $t.Package) -Journal $journal `
            -PkgName $t.Package -Arch $t.Arch -DownloadCache $DownloadCache -ConfigHome $ConfigHome -Predownload
    } catch {
        Rollback-InstallJournal -Journal $journal
        Report-UpgradeFailure -Target $t -Message $_.Exception.Message
        return 'failed'
    }
    if (-not $run -or $run.ExitCode -ne 0) {
        # The same rollback as a failed install: new shortcuts leave the real
        # menus, the previous env/PATH comes back, temp files go. Files Scoop
        # already unpacked under the root stay - it pre-existed, so it is never
        # deleted here.
        Rollback-InstallJournal -Journal $journal
        Report-UpgradeFailure -Target $t -Output $(if ($run) { @($run.Output) } else { @() })
        return 'failed'
    }
    if (@($run.Output | Where-Object { $_ -match 'Running process detected' }).Count -gt 0) {
        Report-UpgradeInUse -Target $t
        return 'failed'
    }
    return (Complete-UpgradeTarget -Target $t -Manifest $Pending.Manifest)
}

function Invoke-UpgradeParallel {
    # Upgrade several roots at once. The shared shell state is handled once for
    # the whole batch: HKCU\Environment and the machine PATH are snapshotted
    # before the first child and restored after the last, and every .lnk the
    # children/installers leave in the real menus is routed back into the store
    # of the cache root it points at afterwards. The real "Scoop Apps" folder is
    # not moved during a parallel batch: with several Scoop processes writing
    # shortcuts at once it would have to stay hidden for the whole run, so the
    # snapshot/rollback pass covers them instead (the same trade-off an install
    # makes when its pre-download fails).
    # A worker that fails is retried once, serially, before the batch state is
    # restored: two workers fetching archives with the same file name share one
    # `.download` temp file in the download cache, so a collision shows up as a
    # failed worker rather than as a broken archive.
    # Returns @{ Upgraded; Current; Failed }.
    param($Pending, [int]$Jobs, [string]$DownloadCache, [string]$ConfigHome)

    $result = [PSCustomObject]@{ Upgraded = 0; Current = 0; Failed = 0 }
    $workDir = Join-Path $env:TEMP "scoopx_upgrade_$([guid]::NewGuid().ToString('N').Substring(0,8))"
    New-Item -ItemType Directory -Path $workDir -Force -ErrorAction SilentlyContinue | Out-Null

    $state = [PSCustomObject]@{
        UserEnvBefore  = (Get-UserEnvSnapshot)
        MachinePath    = [Environment]::GetEnvironmentVariable('Path', 'Machine')
        ShortcutBefore = (Get-ShortcutSnapshot -BackupDir (Join-Path $workDir 'shortcuts-backup'))
    }

    $running = @()
    $retry = @()
    $next = 0
    try {
        if (-not $SILENT) {
            Write-Host "`r[scoopx] Upgrading $($Pending.Count) packages, $Jobs at a time...                    "
        }
        while ($next -lt $Pending.Count -or $running.Count -gt 0) {
            while ($running.Count -lt $Jobs -and $next -lt $Pending.Count) {
                $p = $Pending[$next]; $next++
                $outPath = Join-Path $workDir ("out-{0}.txt" -f $p.Target.Key)
                if ($VERBOSE) { Write-Host "[verbose] Upgrading $($p.Target.Package) $($p.Target.Version) -> $($p.Latest)" }
                try {
                    $proc = Start-ScoopUpdateWorker -Target $p.Target -DownloadCache $DownloadCache -ConfigHome $ConfigHome -OutPath $outPath
                } catch {
                    Report-UpgradeFailure -Target $p.Target -Message $_.Exception.Message
                    $result.Failed++
                    $retry += $p
                    continue
                }
                $running += [PSCustomObject]@{ Pending = $p; Process = $proc; OutPath = $outPath }
            }
            if ($running.Count -eq 0) { continue }

            # Poll instead of WaitAny: a Process handle is not a WaitHandle, and
            # the counts here are small.
            $done = @($running | Where-Object { $_.Process -and $_.Process.HasExited })
            if ($done.Count -eq 0) { Start-Sleep -Milliseconds 150; continue }

            foreach ($w in $done) {
                $running = @($running | Where-Object { -not ($_.Process -and $w.Process -and ($_.Process.Id -eq $w.Process.Id)) })
                $exitCode = 1
                try { $w.Process.WaitForExit(); $exitCode = $w.Process.ExitCode } catch { $exitCode = 1 }
                $output = @()
                if (Test-Path -LiteralPath $w.OutPath) { $output += @(Get-Content -LiteralPath $w.OutPath -ErrorAction SilentlyContinue) }
                if (Test-Path -LiteralPath "$($w.OutPath).err") { $output += @(Get-Content -LiteralPath "$($w.OutPath).err" -ErrorAction SilentlyContinue) }
                Remove-Item $w.OutPath, "$($w.OutPath).err" -Force -ErrorAction SilentlyContinue
                if ($exitCode -ne 0) { Report-UpgradeFailure -Target $w.Pending.Target -Output $output; $result.Failed++; $retry += $w.Pending; continue }
                if (@($output | Where-Object { $_ -match 'Running process detected' }).Count -gt 0) {
                    Report-UpgradeInUse -Target $w.Pending.Target
                    $result.Failed++
                    continue
                }
                if ((Complete-UpgradeTarget -Target $w.Pending.Target -Manifest $w.Pending.Manifest) -eq 'upgraded') {
                    $result.Upgraded++
                } else {
                    $result.Current++
                }
            }
        }

        # A failure in a parallel batch is often a transient one - two workers
        # fetching archives with the same file name share one `.download` temp
        # file, and a slow mirror can time out. Retry those one at a time
        # (per-package isolation, no other worker running) instead of leaving
        # the user to re-run the whole batch. A target that fails again stays
        # counted as failed.
        if ($retry.Count -gt 0) {
            if (-not $SILENT) { Write-Host "`r[scoopx] Retrying $($retry.Count) failed upgrade(s) one at a time...                    " }
            foreach ($p in $retry) {
                $status = Invoke-UpgradeSerialTarget -Pending $p -DownloadCache $DownloadCache -ConfigHome $ConfigHome
                if ($status -eq 'failed') { continue }
                $result.Failed--
                if ($status -eq 'upgraded') { $result.Upgraded++ } else { $result.Current++ }
            }
        }
    } finally {
        try {
            $n = Restore-UserEnvFromSnapshot -Snapshot $state.UserEnvBefore
            if ($n -gt 0 -and $VERBOSE) { Write-Host "[verbose] Restored $n persistent environment value(s) after the batch" }
        } catch {}
        if ($null -ne $state.MachinePath) {
            try {
                $cur = [Environment]::GetEnvironmentVariable('Path', 'Machine')
                if ($cur -ne $state.MachinePath) {
                    [Environment]::SetEnvironmentVariable('Path', $state.MachinePath, 'Machine')
                    if ($VERBOSE) { Write-Host "[verbose] Restored machine PATH after the batch" }
                }
            } catch {}
        }
        try {
            $n = Restore-BatchShortcuts -Before $state.ShortcutBefore -CacheRoot (Join-Path $SCOOPX_DATA 'cache')
            if ($n -gt 0 -and -not $SILENT) { Write-Host "[scoopx] Moved $n Start Menu/Desktop shortcut(s) into the cache." }
        } catch {}
        Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    return $result
}

function Invoke-Upgrade {
    # `scoopx upgrade [package...]`: move cached packages to the version their
    # bucket manifest now names, by running Scoop's own `scoop update <package>`
    # inside the cache root. Scoop's download, unpack, current-junction, shim and
    # manifest-env logic is reused - not reimplemented - and
    # Invoke-ScoopInCacheRoot keeps the run's Start Menu/env side effects out of
    # the real system exactly like an install.
    #
    # Without a package every root is considered; only version-less roots are
    # upgraded, because `pkg@1.2` / `pkg@latest` were asked for a version.
    # -Jobs > 1 runs that many `scoop update` processes at once; -Jobs 1 keeps
    # the per-package isolation (own Start Menu redirect and rollback).
    # -Clean deletes the versions the update superseded (what `scoop cleanup`
    # does for the real installation); without it those directories stay behind.
    # Returns the process exit code (0 = nothing failed).
    param([string[]]$Packages, [bool]$DryRun, [int]$Jobs = 4, [bool]$Clean)

    $scoopReal = Get-RealScoopRoot
    if (-not $scoopReal) {
        Write-Host "ERROR: scoop not found. Install: https://scoop.sh"
        return 1
    }

    # `main/7zip` and `7zip@1.2` are accepted as names; the package is what
    # identifies a root, the version part only documents the intent.
    $names = @()
    foreach ($p in @($Packages)) {
        if (-not $p -or $p -like '-*') { continue }
        $parsed = Get-PackageSpec -Spec $p
        if ($parsed.Name) { $names += $parsed.Name }
    }

    $entries = @(Get-CacheEntries)
    if ($entries.Count -eq 0) { Write-Host "No cache found."; return 0 }

    $targets = @()
    $unmatched = @()
    foreach ($name in $names) {
        if (-not @($entries | Where-Object { $_.Package -and ($_.Package -ieq $name) }).Count) { $unmatched += $name }
    }
    foreach ($en in $entries) {
        if (-not $en.Package) { continue }
        if ($names.Count -gt 0 -and -not @($names | Where-Object { $_ -ieq $en.Package }).Count) { continue }
        $exists = Test-Path -LiteralPath $en.Path
        $meta = if ($exists) { Get-CacheRootMetadata -Root $en.Path -Package $en.Package } else { $null }
        $current = if ($meta -and $meta.Version) { $meta.Version } else { $en.Version }
        $arch = if ($meta -and $meta.Arch) { $meta.Arch } else { $en.Arch }
        $targets += [PSCustomObject]@{
            Package = $en.Package
            Key     = $en.Key
            Root    = $en.Path
            Version = $current
            Arch    = $arch
            Kind    = (Get-CacheRootKeyKind -Key $en.Key -Package $en.Package -Version $current -Arch $arch)
            Exists  = $exists
        }
    }

    $failed = $unmatched.Count + @($targets | Where-Object { -not $_.Exists }).Count
    foreach ($name in $unmatched) { Write-Host "  $name : not in the scoopx cache" -ForegroundColor Red }
    if ($names.Count -gt 0 -and $targets.Count -eq 0) {
        Write-Host "Nothing to upgrade."
        return 1
    }

    $downloadCache = Get-RealScoopDownloadCache -ScoopRoot $scoopReal
    if (-not $downloadCache) { $downloadCache = Join-Path $SCOOPX_DATA 'cache' }
    # One throwaway config copy for the whole run: it stops `scoop update` from
    # self-updating Scoop / syncing buckets and keeps the user's config.json
    # untouched.
    $configHome = $null
    $upgraded = 0; $current = 0; $skipped = 0
    $pending = @()

    $null = Enter-ScoopxLock
    try {
        if (-not $DryRun) { $configHome = New-ScoopConfigHome }
        Repair-ScoopAppsFolder -Folder (Get-ScoopAppsFolder)

        foreach ($t in $targets) {
            if (-not $t.Exists) {
                Write-Host "  $($t.Package) : cache root missing (run 'scoopx cache verify --fix')" -ForegroundColor Red
                continue
            }
            $pkgDir = Join-Path (Join-Path $t.Root 'apps') $t.Package
            # An old scoopx junctioned `apps\` into the real Scoop; running
            # `scoop update` through it would modify the real installation
            # instead of the cache. Never touch such a root.
            $appsItem = Get-Item -LiteralPath (Join-Path $t.Root 'apps') -Force -ErrorAction SilentlyContinue
            if ($appsItem -and ($appsItem.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                $msg = "apps\ is a junction into the real Scoop - re-cache it before upgrading"
                if ($names.Count -gt 0) { Write-Host "  $($t.Package) : $msg" -ForegroundColor Red; $failed++ }
                else { $skipped++; if ($VERBOSE) { Write-Host "  $($t.Package) : $msg" -ForegroundColor Yellow } }
                continue
            }
            if (-not (Test-PackageInstalled -PkgDir $pkgDir)) {
                # Failed-install residue: `scoop update` has no version to
                # replace here, so it is not an upgrade candidate.
                $msg = "incomplete cache root - re-cache it with 'scoopx --from $($t.Package) <bin>'"
                if ($names.Count -gt 0) { Write-Host "  $($t.Package) : $msg" -ForegroundColor Red; $failed++ }
                else { $skipped++; if ($VERBOSE) { Write-Host "  $($t.Package) : $msg" -ForegroundColor Yellow } }
                continue
            }
            if ($t.Kind -ne 'unpinned') {
                $why = if ($t.Kind -eq 'pinned') { 'pinned version, left alone' } else { 'cache key does not track the latest version, left alone' }
                if ($VERBOSE -or $names.Count -gt 0) { Write-Host "  $($t.Package) $($t.Version) : $why" -ForegroundColor Yellow }
                $skipped++
                continue
            }

            $manifest = Get-PackageManifest -PkgName $t.Package -CacheDir $t.Root
            if (-not $manifest -or -not $manifest.version) {
                # Roots cached from a manifest URL or a local app.json have no
                # bucket entry (and nothing to compare against); only a named
                # package is reported as an error.
                $msg = "no manifest in your buckets (run 'scoop update'?)"
                if ($names.Count -gt 0) { Write-Host "  $($t.Package) : $msg" -ForegroundColor Red; $failed++ }
                else { $skipped++; if ($VERBOSE) { Write-Host "  $($t.Package) : $msg" -ForegroundColor Yellow } }
                continue
            }
            $latest = [string]$manifest.version
            if ($latest -eq [string]$t.Version) {
                if ($VERBOSE -or $names.Count -gt 0) { Write-Host "  $($t.Package) $($t.Version) : already current" }
                $current++
                continue
            }
            if ($DryRun) {
                Write-Host "  $($t.Package) : would upgrade $($t.Version) -> $latest"
                $upgraded++
                continue
            }

            # `scoop update` resolves the manifest from <root>\buckets, which a
            # root adopted from drift or copied from the real Scoop may miss.
            Connect-CacheRootBuckets -CacheDir $t.Root
            $pending += [PSCustomObject]@{ Target = $t; Manifest = $manifest; Latest = $latest }
        }

        if ($pending.Count -gt 0) {
            # --jobs 0 = auto: one worker per CPU, capped, and never more
            # workers than packages.
            $workers = $Jobs
            if ($workers -le 0) {
                $workers = [Environment]::ProcessorCount
                if ($workers -gt 8) { $workers = 8 }
            }
            if ($workers -gt $pending.Count) { $workers = $pending.Count }
            if ($workers -lt 1) { $workers = 1 }
            if ($VERBOSE) { Write-Host "[verbose] $($pending.Count) package(s), up to $workers at a time" }

            if ($workers -eq 1) {
                # One at a time: each run gets its own Start Menu redirect and
                # its own journal, so a failure is rolled back per package.
                foreach ($p in $pending) {
                    $status = Invoke-UpgradeSerialTarget -Pending $p -DownloadCache $downloadCache -ConfigHome $configHome
                    if ($status -eq 'upgraded') { $upgraded++ }
                    elseif ($status -eq 'current') { $current++ }
                    else { $failed++ }
                }
            } else {
                # Several Scoop processes at once: the shell state is
                # snapshotted once for the batch and shortcuts are routed
                # afterwards (see Invoke-UpgradeParallel).
                $batch = Invoke-UpgradeParallel -Pending $pending -Jobs $workers -DownloadCache $downloadCache -ConfigHome $configHome
                $upgraded += $batch.Upgraded
                $current += $batch.Current
                $failed += $batch.Failed
            }
        }

        # `--clean`: the versions these updates superseded are dead weight the
        # moment the new one is in place, and scoopx has no rollback to the old
        # one (`scoopx pkg@1.2` re-caches a pinned root instead), so the removal
        # Scoop would do with `scoop cleanup` is done here, still under the lock.
        # Never during --dry-run: $upgraded counts the plan there, not successes.
        if ($Clean -and -not $DryRun -and $upgraded -gt 0) { $null = Invoke-CacheClean -Packages @() -DryRun $false }
    } finally {
        Exit-ScoopxLock
        if ($configHome) { Remove-Item -LiteralPath $configHome -Recurse -Force -ErrorAction SilentlyContinue }
    }

    Write-Host ""
    if ($DryRun) {
        Write-Host ("Dry run: {0} would be upgraded, {1} already current, {2} skipped, {3} failed" -f $upgraded, $current, $skipped, $failed)
        return $(if ($failed -gt 0) { 1 } else { 0 })
    }
    Write-Host ("Upgrade: {0} upgraded, {1} already current, {2} skipped, {3} failed" -f $upgraded, $current, $skipped, $failed)
    if (-not $Clean -and $upgraded -gt 0) {
        Write-Host "The previous version of each upgraded package is still in its root; 'scoopx cache clean' removes it (or pass --clean next time)."
    }
    return $(if ($failed -gt 0) { 1 } else { 0 })
}

# ============================================================================
# Main entry point
# ============================================================================

# A run that dies without releasing the mutex would block every later scoopx for
# the full 120 s timeout, so the release is also wired into the exit path.
Register-EngineEvent -SourceIdentifier PowerShell.Exiting -Action { if ($script:SCOOPX_LOCK_HELD -gt 0) { Exit-ScoopxLock } } | Out-Null

# Parse arguments
$SILENT = $false; $NO_CLEANUP = $false; $NO_CACHE = $false
$VERBOSE = $false; $ISOLATED = $false; $CACHE_FIX = $false; $JSON_OUT = $false
# Launch mode for the program: 'auto' (default: a GUI image is detached, a
# console image is waited for, and a console wrapper with a GUI sibling counts
# as GUI for a GUI invocation), 'async' (--async / --gui: always detach) or
# 'wait' (--wait: never detach).
$LAUNCH_MODE = 'auto'
$DEPS_MODE = 'real'; $DEPS_EXPLICIT = $false
$script:SCOOP_FROM = $null; $SCOOP_INDEP = $false; $SCOOP_SKIP_HASH = $false
$SCOOP_NO_UPDATE = $true; $SCOOP_ARCH = $null
$PACKAGE = $null; $BIN = $null; $BIN_ARGS = @(); $SHORTCUT = $null
$SYSTEM_LINKS = $false; $DRY_RUN = $false
# --jobs: how many `scoop update` processes `upgrade` may run at once.
# 0 = one per CPU (capped), 1 = strictly one at a time.
$UPGRADE_JOBS = 4
# --clean: also delete the version a successful `upgrade` superseded.
$UPGRADE_CLEAN = $false
$SUBCOMMAND = $null; $SUBCOMMAND_ARG = $null; $SUBCOMMAND_ARG2 = $null
# --cached-only: answer from the cache or fail; never install, never download.
# --no-size / --size: measuring a root is a recursive walk, opt-in for export.
# --compress: single-line JSON, for consumers that do not pretty-print it.
$CACHED_ONLY = $false; $NO_SIZE = $false; $SIZE_REQUESTED = $false; $JSON_COMPRESS = $false

$allArgs = $args
$i = 0
# Two ways out of the option parser, so the arguments after the binary are
# never mistaken for scoopx options:
#   `scoopx jq -- -n . --verbose`  everything after `--` is the bin's;
#   `scoopx jq -n . --verbose`     the same, because once the bin is known
#                                  nothing else on the line belongs to scoopx.
# scoopx's own options therefore go *before* the binary
# (`scoopx --verbose --from 7zip 7z ...`).
$argsOnly = $false
while ($i -lt $allArgs.Count) {
    $arg = $allArgs[$i]
    if ($argsOnly) { $BIN_ARGS += $arg; $i++; continue }
    if ($arg -eq '--') {
        # End of options: from here on every argument is the program's, even
        # one that looks like a subcommand or a scoopx flag.
        $argsOnly = $true; $i++; continue
    }
    if ($arg -eq 'cache') {
        $SUBCOMMAND = 'cache'; $i++
        if ($i -lt $allArgs.Count -and $allArgs[$i] -notlike '-*') {
            $SUBCOMMAND_ARG = $allArgs[$i]; $i++
            if ($SUBCOMMAND_ARG -eq 'info') {
                # `cache info` was a second renderer of the same listing.
                $SUBCOMMAND_ARG = 'list'
            } elseif ($SUBCOMMAND_ARG -notin @('list', 'clean', 'export', 'find', 'purge', 'verify')) {
                # No `cache <pkg>` shorthand: it used to mean `purge`, so
                # `scoopx cache 7zip` silently deleted the cache root.
                Write-Host "ERROR: unknown cache subcommand '$SUBCOMMAND_ARG'."
                Write-Host "Usage: scoopx cache [list|clean|export|find|purge|verify] [package]"
                exit 1
            } elseif ($i -lt $allArgs.Count -and $allArgs[$i] -notlike '-*') {
                $SUBCOMMAND_ARG2 = $allArgs[$i]; $i++
            }
        }
        continue
    }
    if ($arg -eq 'help') {
        $SUBCOMMAND = 'help'; $i++
        # `help <command> [<action>]` takes positionals only, never an option, so
        # `scoopx help --help` documents `help` instead of looking for a command
        # literally named "--help".
        if ($i -lt $allArgs.Count -and $allArgs[$i] -notlike '-*') { $SUBCOMMAND_ARG = $allArgs[$i]; $i++ }
        if ($i -lt $allArgs.Count -and $allArgs[$i] -notlike '-*') { $SUBCOMMAND_ARG2 = $allArgs[$i]; $i++ }
        continue
    }
    if ($arg -eq 'shortcut') { $SUBCOMMAND = 'shortcut'; $i++; continue }
    if ($arg -eq 'listbin') { $SUBCOMMAND = 'listbin'; $i++; continue }
    if ($arg -eq 'binpath') { $SUBCOMMAND = 'binpath'; $i++; continue }
    if ($arg -eq 'hasbin') { $SUBCOMMAND = 'hasbin'; $i++; continue }
    if ($arg -eq 'links') {
        $SUBCOMMAND = 'links'; $i++
        if ($i -lt $allArgs.Count -and $allArgs[$i] -notlike '-*') { $SUBCOMMAND_ARG = $allArgs[$i]; $i++ }
        continue
    }
    if ($arg -eq 'repair') { $SUBCOMMAND = 'repair'; $i++; continue }
    if ($arg -eq 'upgrade') { $SUBCOMMAND = 'upgrade'; $i++; continue }
    if ($arg -eq '--silent' -or $arg -eq '-q') { $SILENT = $true; $i++; continue }
    # --async is the honest name for "don't wait": it is about scoopx's
    # behaviour, not about the target being a GUI program. --gui stays as an
    # alias, because that is the spelling the flag was introduced under.
    if ($arg -eq '--async' -or $arg -eq '--gui') { $LAUNCH_MODE = 'async'; $i++; continue }
    if ($arg -eq '--wait') { $LAUNCH_MODE = 'wait'; $i++; continue }
    if ($arg -eq '--keep') { $NO_CLEANUP = $true; $i++; continue }
    if ($arg -eq '--no-cache' -or $arg -eq '-k') { $NO_CACHE = $true; $i++; continue }
    if ($arg -eq '--verbose') { $VERBOSE = $true; $i++; continue }
    if ($arg -eq '--isolated') { $ISOLATED = $true; $i++; continue }
    if ($arg -eq '--cached-only') { $CACHED_ONLY = $true; $i++; continue }
    if ($arg -eq '--version' -or $arg -eq '-V') { Show-Version; exit 0 }
    if ($arg -eq '--data-dir') {
        $i++
        if ($i -ge $allArgs.Count) { Write-Host "ERROR: --data-dir needs a path"; exit 1 }
        $SCOOPX_DATA = $allArgs[$i]; $i++; continue
    }
    if ($arg -like '--data-dir=*') { $SCOOPX_DATA = $arg.Substring(11); $i++; continue }
    if ($arg -eq '--deps') {
        $i++
        if ($i -lt $allArgs.Count -and ($allArgs[$i] -in @('real', 'none', 'scoopx'))) {
            $DEPS_MODE = $allArgs[$i]; $DEPS_EXPLICIT = $true; $i++
        } elseif ($i -lt $allArgs.Count) {
            Write-Host "ERROR: --deps expects 'real', 'none' or 'scoopx' (got '$($allArgs[$i])')"; exit 1
        } else {
            Write-Host "ERROR: --deps needs a value: real, none or scoopx"; exit 1
        }
        continue
    }
    if ($arg -like '--deps=*') {
        $val = $arg.Substring(7)
        if ($val -in @('real', 'none', 'scoopx')) { $DEPS_MODE = $val; $DEPS_EXPLICIT = $true; $i++; continue }
        Write-Host "ERROR: --deps expects 'real', 'none' or 'scoopx' (got '$val')"; exit 1
    }
    if ($arg -eq '--fix') { $CACHE_FIX = $true; $i++; continue }
    if ($arg -eq '--jobs' -or $arg -eq '-j') {
        $i++
        if ($i -ge $allArgs.Count) { Write-Host "ERROR: --jobs needs a number (0 = one per CPU)"; exit 1 }
        $n = 0
        if (-not [int]::TryParse($allArgs[$i], [ref]$n) -or $n -lt 0) {
            Write-Host "ERROR: --jobs expects a number >= 0 (0 = one per CPU)"; exit 1
        }
        $UPGRADE_JOBS = $n; $i++; continue
    }
    if ($arg -like '--jobs=*') {
        $n = 0
        if (-not [int]::TryParse($arg.Substring(7), [ref]$n) -or $n -lt 0) {
            Write-Host "ERROR: --jobs expects a number >= 0 (0 = one per CPU)"; exit 1
        }
        $UPGRADE_JOBS = $n; $i++; continue
    }
    if ($arg -eq '--json') { $JSON_OUT = $true; $i++; continue }
    if ($arg -eq '--compress') { $JSON_COMPRESS = $true; $i++; continue }
    if ($arg -eq '--no-size') { $NO_SIZE = $true; $i++; continue }
    if ($arg -eq '--size') { $SIZE_REQUESTED = $true; $i++; continue }
    if ($arg -eq '--system') { $SYSTEM_LINKS = $true; $i++; continue }
    if ($arg -eq '--dry-run') { $DRY_RUN = $true; $i++; continue }
    if ($arg -eq '--clean') { $UPGRADE_CLEAN = $true; $i++; continue }
    if ($arg -eq '--help' -or $arg -eq '-h') {
        # `scoopx <subcommand> --help` documents that subcommand. Anywhere else
        # the flag belongs to the thing being run - `scoopx jq --help` must reach
        # jq, not print scoopx's own banner - and with nothing given at all it is
        # the top-level help.
        if ($SUBCOMMAND) {
            $topic = $SUBCOMMAND
            # `cache list|purge|verify --help` documents that action, not the
            # whole cache namespace.
            if ($SUBCOMMAND -eq 'cache' -and ($SUBCOMMAND_ARG -in @('list', 'clean', 'export', 'find', 'purge', 'verify'))) { $topic = $SUBCOMMAND_ARG }
            Show-Help -Command $topic
            exit 0
        }
        if ($script:SCOOP_FROM -or $BIN) { $BIN_ARGS += $arg; $i++; continue }
        Show-Help
        exit 0
    }
    if ($arg -eq '--independent' -or $arg -eq '-i') { $SCOOP_INDEP = $true; $i++; continue }
    if ($arg -eq '--skip-hash-check' -or $arg -eq '-s') { $SCOOP_SKIP_HASH = $true; $i++; continue }
    if ($arg -eq '--no-update-scoop' -or $arg -eq '-u') { $SCOOP_NO_UPDATE = $true; $i++; continue }
    if ($arg -eq '--arch' -or $arg -eq '-a') { $i++; if ($i -lt $allArgs.Count) { $SCOOP_ARCH = $allArgs[$i]; $i++ }; continue }
    if ($arg -eq '--from') {
        $i++
        if ($i -ge $allArgs.Count) { Write-Host "ERROR: --from needs a package (name, name@version, manifest URL or path)"; exit 1 }
        $script:SCOOP_FROM = $allArgs[$i]; $i++; continue
    }
    if ($arg -eq '--shortcut') {
        $i++
        if ($i -ge $allArgs.Count) { Write-Host "ERROR: --shortcut needs a shortcut name (the .lnk extension is optional)"; exit 1 }
        $SHORTCUT = $allArgs[$i]; $i++; continue
    }
    # `scoopx shortcut <pkg> <shortcut> [args...]`: the second positional is the
    # shortcut name, everything after it is passed to the shortcut.
    if ($SUBCOMMAND -eq 'shortcut' -and $BIN -and -not $SHORTCUT) { $SHORTCUT = $arg; $i++; continue }
    if (-not $BIN) {
        # The first positional is the binary being run. From here on the line
        # belongs to it, so a later `cache`, `help` or `--verbose` reaches the
        # program instead of being taken as a scoopx keyword.
        # Subcommands are the exception: their positionals are scoopx's own, so
        # `scoopx binpath 7zip 7zfm --json` and `scoopx cache export 7zip --json`
        # keep parsing options after the package name.
        $BIN = $arg; $i++
        if (-not $SUBCOMMAND) { $argsOnly = $true }
        continue
    }
    $BIN_ARGS += $arg; $i++
}

# `scoopx cache --json export`: the action can arrive after the options, so it
# was collected as the "binary" instead of as the cache action.
if ($SUBCOMMAND -eq 'cache' -and -not $SUBCOMMAND_ARG -and $BIN -and
    ($BIN -in @('list', 'clean', 'export', 'find', 'purge', 'verify'))) {
    $SUBCOMMAND_ARG = $BIN; $BIN = $null; $BIN_ARGS = @()
}

if ($VERBOSE) { Write-Host "[verbose] BIN='$BIN'" -ForegroundColor Yellow }
if ($VERBOSE) { Write-Host "[verbose] BIN_ARGS count: $($BIN_ARGS.Count)" -ForegroundColor Yellow }
if ($VERBOSE) { Write-Host "[verbose] BIN_ARGS: $($BIN_ARGS -join '|')" -ForegroundColor Yellow }

# --isolated means "nothing from the real installation": it implies --deps none
# unless the caller asked for a specific dependency mode.
if ($ISOLATED -and -not $DEPS_EXPLICIT) { $DEPS_MODE = 'none' }
if ($VERBOSE) { Write-Host "[verbose] deps mode: $DEPS_MODE" -ForegroundColor Yellow }

# Dispatch
if (-not $SUBCOMMAND -and -not $BIN -and -not $script:SCOOP_FROM) { Show-Help; exit 0 }

switch ($SUBCOMMAND) {
    'cache'    {
        if ($SUBCOMMAND_ARG -eq 'verify') { Verify-Cache -Fix $CACHE_FIX }
        elseif ($SUBCOMMAND_ARG -eq 'clean') {
            # Deleting superseded version directories is a write inside roots
            # another run may be upgrading, so it takes the same lock as purge.
            # Unlike the other actions a package name here is not just a filter
            # the caller can repeat: every positional is a package.
            $targets = @()
            if ($SUBCOMMAND_ARG2) { $targets += $SUBCOMMAND_ARG2 }
            if ($BIN) { $targets += $BIN }
            if ($BIN_ARGS) { $targets += @($BIN_ARGS) }
            $null = Enter-ScoopxLock
            try { $code = Invoke-CacheClean -Packages $targets -DryRun $DRY_RUN }
            finally { Exit-ScoopxLock }
            exit $(if ($null -ne $code) { [int]$code } else { 0 })
        }
        else {
            # cache list --json 7zip: the options are consumed anywhere in the
            # line, so the filter can arrive after them in $BIN.
            $target = $SUBCOMMAND_ARG2
            if (-not $target -and ($SUBCOMMAND_ARG -in @('list', 'export', 'find')) -and $BIN) { $target = $BIN }
            Invoke-Cache -Subcommand $SUBCOMMAND_ARG -Target $target
        }
        exit $LASTEXITCODE
    }
    'help'     {
        # `help cache verify` documents that one cache action; plain
        # `help cache` documents the namespace.
        $topic = $SUBCOMMAND_ARG
        if (-not $topic -and $BIN) { $topic = $BIN }
        if ($topic -eq 'cache' -and $SUBCOMMAND_ARG2 -and ($SUBCOMMAND_ARG2 -in @('list', 'clean', 'export', 'find', 'purge', 'verify'))) { $topic = $SUBCOMMAND_ARG2 }
        Show-Help -Command $topic; exit 0
    }
    'shortcut' { Invoke-Shortcut; exit $LASTEXITCODE }
    'listbin'  { Invoke-ListBin; exit $LASTEXITCODE }
    'binpath'  { Invoke-BinPath; exit $LASTEXITCODE }
    'links'    { Invoke-Links -Mode $SUBCOMMAND_ARG -DryRun $DRY_RUN; exit $LASTEXITCODE }
    'repair'   { Invoke-Repair -AsJson $JSON_OUT; exit $LASTEXITCODE }
    'upgrade'  {
        # Positionals after `upgrade` are package names: the first lands in
        # $BIN (subcommands keep parsing options after it), the rest in
        # $BIN_ARGS. No name means every cached package.
        $targets = @()
        if ($BIN) { $targets += $BIN }
        if ($BIN_ARGS) { $targets += @($BIN_ARGS) }
        $code = Invoke-Upgrade -Packages $targets -DryRun $DRY_RUN -Jobs $UPGRADE_JOBS -Clean $UPGRADE_CLEAN
        exit $(if ($null -ne $code) { [int]$code } else { 0 })
    }
    'hasbin'   { Invoke-HasBin; exit $LASTEXITCODE }
}

Invoke-Default
