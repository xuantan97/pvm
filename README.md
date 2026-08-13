# pvm — PHP Version Manager for Windows

Install multiple PHP versions and switch between them instantly. Single PowerShell
script, no admin rights, no dependencies.

```powershell
pvm install 8.4        # grabs the latest 8.4.x
pvm install 7.4 -Flavor ts
pvm use 7.4            # switch
pvm use 8.4            # switch back
```

## Why another one

Switching is a **directory junction repoint**, not a PATH rewrite:

```
C:\php\current  ──junction──>  C:\php\versions\8.4.24
                               C:\php\versions\8.3.33
                               C:\php\versions\7.4.33-ts
```

`PATH` contains `C:\php\current` and is written exactly once, during `setup`. That gives:

- **No admin.** Junctions, unlike symlinks, need no elevation. Only `setup -System` does.
- **No shell restart.** Every open terminal, IDE and language server sees the new version
  immediately, because their `PATH` never changed — only what the junction points at did.
- **PATH stays clean.** It does not grow by one entry per switch.

## Install

```powershell
git clone https://github.com/xuantan97/pvm.git C:\php
C:\php\pvm.cmd setup
```

Open a new terminal once, then `pvm` is available everywhere.

`setup` writes to the **user** `PATH` — no elevation needed. Use `pvm setup -System` for a
machine-wide `PATH` instead; that one requires an elevated PowerShell.

Installing somewhere other than `C:\php`: set `PVM_ROOT` before running any command.

```powershell
$env:PVM_ROOT = 'D:\php'
```

## Commands

| Command | Notes |
|---|---|
| `pvm setup` | Create the layout, write the `pvm.cmd` shim, put `pvm` on `PATH`. Idempotent. |
| `pvm install <version>` | Download, verify, extract, generate `php.ini`. |
| `pvm use <version>` | Repoint the junction. |
| `pvm list` | Installed versions, `*` marks the active one. |
| `pvm available [series]` | Every build php.net offers, with its source. |
| `pvm uninstall <version>` | Refuses to remove the active version. |
| `pvm which` | Where the junction points, plus `php -v`. |
| `pvm doctor` | Diagnose why `php -v` disagrees with `pvm use`. |

Flags: `-Flavor nts|ts` (default `nts`), `-Arch x64|x86` (default `x64`), `-System` (setup only).

## Version shorthand

Any command taking a version accepts a prefix and resolves it to the **highest** match.

| Input | Resolves to |
|---|---|
| `8.4.24` | exactly that |
| `8.4` | latest installed/available 8.4.x |
| `8` | latest 8.x.x |

Comparison is numeric, so `8.3.10` correctly outranks `8.3.9`.

For `use` and `uninstall` the prefix is matched against what is installed; for `install`
it is matched against php.net. If you omit `-Flavor` and only the other flavour of that
series is installed, it is used rather than failing. State `-Flavor` explicitly to make it
strict.

## Thread-safe or not

`nts` (default) is right for CLI work and nginx + FPM. Use `-Flavor ts` for Apache
`mod_php`. Both can be installed side by side; TS versions get a `-ts` suffix in
`versions\`, so `8.4.24` and `8.4.24-ts` coexist.

## Where builds come from

Official php.net only — `windows.php.net/downloads/releases/` first, then
`downloads.php.net/~windows/releases/archives/` for superseded and EOL builds.

Filenames are **read from the directory index**, never constructed. This matters: the
compiler tag changes across branches (`vc15` for 7.x, `vs16` for 8.0–8.3, `vs17` for 8.4+)
and its casing is not consistent between the two locations. Tools that hardcode the tag
break every time a branch reaches EOL and its files are moved.

Downloads are checked against php.net's published `sha256sum.txt`. Archived builds have no
published checksum, so the hash is pinned to `hashes.json` on first download and verified
on every later one. A mismatch deletes the file and aborts.

After extraction, `php.ini` is generated from `php.ini-production` with `extension_dir`
pointed at the version's own `ext\`, and the common extensions enabled when their DLL is
actually present.

## Configuration

Each version gets its **own** `php.ini`, plus there is one **shared** `conf.d` applied to
all of them. Both, not either — sharing a single `php.ini` outright does not work.

```
C:\php\conf.d\                        shared by every version
C:\php\versions\8.4.24\php.ini        generated per version
C:\php\versions\8.4.24\conf.d\        overrides for this version only
```

`setup` sets `PHP_INI_SCAN_DIR` to `C:\php\conf.d;C:\php\current\conf.d`. PHP parses them
left to right and the last value of a directive wins, so precedence is:

```
version php.ini  <  shared conf.d  <  that version's conf.d
```

The second path goes through the junction, so it follows `pvm use` automatically.

**Why one shared `php.ini` is not an option.** A directive that is valid in one version can
be fatal in another. `track_errors` is fine in 7.4 and removed in PHP 8, and PHP 8 does not
ignore it:

```
PHP Fatal error: Directive 'track_errors' is no longer available in PHP
```

php.exe refuses to start at all. `extension_dir` is version-specific by definition, and
`extension=` lines belong in the per-version `php.ini` — repeating them in the shared
`conf.d` produces `Module already loaded` warnings, and which extensions exist differs
between versions anyway.

So keep the shared `conf.d` to directives that exist in every version you run —
`memory_limit`, `date.timezone`, `upload_max_filesize`, `max_execution_time`. Anything
version-specific goes in that version's own `conf.d`. The seeded `00-shared.ini` spells
this out.

`PHP_INI_SCAN_DIR` is a single machine-wide variable, so whoever writes it last wins.
scoop's PHP manifests set it too; `setup` replaces the value and prints the old one rather
than overwriting silently. If you keep a scoop PHP around, it will start reading pvm's
`conf.d` instead of its own.

`pvm doctor` prints the variable and then asks php.exe via `php --ini` which files it
actually parsed, so you can see the real result rather than the intended one.

## When `php -v` disagrees with `pvm use`

Almost always another `php.exe` earlier on `PATH` — a scoop shim, Laravel Herd, XAMPP or
WAMP. `pvm` switched correctly; `PATH` resolves someone else first.

```powershell
pvm doctor
```

It lists every reachable `php.exe` in resolution order and flags the winner if it is not
pvm's. Re-running `pvm setup` repairs the ordering by moving pvm's entries to the front.

The other cause is a terminal opened before `setup` ever ran, so its `PATH` has no
`C:\php\current` at all. `doctor` distinguishes the two.

## Layout

```
C:\php\
  pvm.ps1        the script
  pvm.cmd        shim, generated by setup
  current        junction -> versions\<active>
  versions\      one directory per installed version
  hashes.json    pinned checksums for archived builds
```

Everything except the two scripts is gitignored.

## Requirements

Windows 10/11, PowerShell 5.1 or later. Some builds need the Visual C++ redistributable;
install it with `scoop install extras/vcredist2022` or from Microsoft if `php -v` complains
about a missing DLL.

## License

MIT
