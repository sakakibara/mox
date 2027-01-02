# mox

A dotfiles manager that keeps your config files in their native format,
synced across machines, with per-axis overlays for per-OS, per-profile,
and per-machine differences.

Named for the mox: a small artifact that costs nothing to play and
powers everything else.

## Install

One command, depending on nothing a fresh machine lacks. It downloads the
release binary for your platform, verifies it against the release's
`SHA256SUMS`, and installs to `~/.local/bin` (override with `BINDIR`). The sh
forms need a shell, curl or wget, tar, and sha256sum, shasum or openssl; the
powershell form uses what Windows already ships:

### sh & curl

```sh
sh -c "$(curl -fsSL https://raw.githubusercontent.com/sakakibara/mox/main/install.sh)"
```

### sh & wget

```sh
sh -c "$(wget -qO- https://raw.githubusercontent.com/sakakibara/mox/main/install.sh)"
```

### powershell

```powershell
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/sakakibara/mox/main/install.ps1)))
```

mox is meant to be the *first* thing on a new machine -- it installs your
runtimes and packages from there. Any arguments after the script (after `--`
in the sh forms) are passed to the installed mox, so one line installs and
bootstraps:

```sh
sh -c "$(curl -fsSL https://raw.githubusercontent.com/sakakibara/mox/main/install.sh)" -- \
    init --clone <you> --apply
```

On a fresh Mac this asks once for your administrator password, which
installing the Xcode Command Line Tools (before the clone) and Homebrew (when
your repo bootstraps it) both need.

`--clone <you>` is shorthand for `https://github.com/<you>/dotfiles`;
`owner/repo`, `host/owner/repo`, full URLs, ssh remotes, and local paths
all work too. The powershell form takes the same arguments directly, no
`--`: `& ([scriptblock]::Create((irm .../install.ps1))) init --clone <you> --apply`.
For a non-interactive machine, add `--defaults`: the facts interview
then binds every unanswered fact to its declared default and declines
the rest, instead of prompting -- a zero-touch bootstrap.

`MOX_VERSION` pins a release tag; `MOX_BASE_URL` points at a mirror. Update in
place with `mox upgrade` (it verifies the download against `SHA256SUMS`).

To build from source instead (requires Zig 0.17.0): `zig build`.

## Compatibility

- **Zig:** mox builds with Zig 0.17 (`minimum_zig_version = 0.17.0`), and
  release binaries are built with Zig 0.17.1.
- **0.15.x:** security and data-loss fixes through 2027-04-02, released as
  patches from a `v0.15.x` branch.
- **0.14.x** (Zig 0.16): security and data-loss fixes through 2027-03-18,
  released as patches from a `v0.14.x` branch.
- **0.13.x:** security and data-loss fixes through 2027-01-20, released as
  patches from a `v0.13.x` branch.
- **0.12.x:** security and data-loss fixes through 2027-01-19, released as
  patches from a `v0.12.x` branch.
- Each date moves earlier only with 90 days' notice in this section.
- **Pull requests:** against `main`.
- **Versioning:** semantic versioning. Before 1.0, a minor release (0.y.0)
  may break and a patch (0.y.z) never does. Breaking changes are listed
  under **Upgrading** in the [CHANGELOG](CHANGELOG.md), and their commits
  are marked with `!` in the subject.

## Quickstart

Two motions cover everything:

- **Tweak a config**: edit the live file, where it lives, in its normal
  format -- then `mox commit` routes the change back into the right
  source, verified.
- **Change how a config varies**: per-OS overlays, gated regions, and the
  references to per-machine facts live in `src/` -- edit the source
  (`mox edit`) and `mox apply`.

```sh
mox init                              # a fresh repo (or: init --clone <url> --apply)
mox add ~/.config/fish/config.fish    # start managing an existing file
vim ~/.config/fish/config.fish        # keep editing it where it lives
mox commit                            # route the edits back into src/
```

`mox add` copies the file into your repo's `src/` under its normal name
(`src/.config/fish/config.fish`) -- no `dot_`/`executable_` prefixes, no
template language in the body.

## Day to day

| You want to... | Do this |
| --- | --- |
| Change a config | edit the live file, then `mox commit` |
| Make something Mac-only (or per-profile) | `mox edit <path>` (`--axis` for an overlay), add a `foo.toml.d/os=darwin.toml` overlay or a `# mox: when os=darwin` region, then `mox apply` |
| See what's managed and what changed | `mox status` (`mox diff` for the actual diff) |
| Manage a new file / a whole dir | `mox add <path>` / `mox add -r <dir>` |
| Preview before writing | `mox apply --dry-run` |
| Use a per-machine value (email, key) | a *fact* -- `mox facts`, referenced as `<machine.email>` |
| Share to another machine | `mox publish -m "..."` here, `mox update` there |
| Undo a bad apply | `mox rollback` (the newest snapshot; `mox snapshot` lists them) |
| Update mox itself | `mox upgrade` |

A step-by-step walkthrough of each task is in [docs/usage.md](docs/usage.md).

## How it works

mox composes each managed file from a **base** file in `src/` plus
**overlays** selected by *axes* -- the machine's own `os`, `arch`,
`machine` and `hostname`, plus any fact your source compares by value
(`profile`, say). How an overlay applies depends on the kind of file:

- **Structured files** (TOML, JSON, JSONC, YAML, INI, gitconfig): overlays
  are sibling files in a `<name>.d/` directory, named by the axis tuple they
  match (`config.toml.d/os=darwin.toml`). An overlay is a partial document
  that deep-merges into the base -- nested tables merge key by key, a
  scalar or array replaces -- and the most specific matching tuple wins.
  Every layer and every composed file is parsed in its format first, so a
  file its program cannot read never reaches it; a `.json` file is strict
  JSON, and `format = "jsonc"` in `.mox/attributes.toml` (or a `.jsonc`
  name) allows comments.
- **Text and code files** (`.zshrc`, a Lua config): per-axis content is
  selected *in place* by a small comment DSL -- a `# mox: when os=darwin`
  region, an `include` / `replace from` splice from the file's `.d/`
  directory, a `for` loop over data rows. The full DSL reference is
  [docs/dsl.md](docs/dsl.md).
- **Whole-file gating**, either kind: a leading `# mox: when <expr>`
  governs whether the file appears at all (strict JSON, which has no
  comments, takes it as a `when` attribute instead); a file with overlays
  and no base materializes only where an overlay matches.
- **Symlinks**, whatever the key, are composed as text: the base and each
  overlay are whole alternative link targets, and the most specific one
  that matches and whose own leading `when` holds is linked.

The rest of the model, briefly:

- **Facts** -- interpolated per-machine values (`<machine.email>`), kept
  in `$XDG_CONFIG_HOME/mox/facts.toml`, never in the repo. There is no
  schema file: `mox apply` discovers the questions to ask straight from
  your sources -- every fact a gate compares by value, a capture
  interpolates, or a script consumes -- and asks each only when the
  configuration it applies to is actually reachable. `# mox: default
  <name>="<value>"` declares a fact's interview default in the source
  that owns the concern. `data/facts.toml` rows can *derive* facts (an
  env override, then candidate dirs), and `tool=<name>` / `env=<name>`
  gates probe the machine live -- no pre-registered vocabulary anywhere.
- **Secrets** -- `# mox: secret "<uri>"` or a mid-line `<secret:URI>`
  resolves at apply time from `env:`, `file://`, `op://` (1Password),
  `pass://`, or `cmd:`. Cleartext reaches the live file only, never mox
  state or the repo; an `op://`/`pass://` file is applied 0600.
- **Modes and symlinks** -- a file's target mode is its source's own
  permission bits; what git cannot carry (0600, symlink targets,
  seed-once intent) lives in `.mox/attributes.toml`, maintained by mox.
  A symlink is a source whose content is the link target.
- **Partial ownership** -- for a file a program also writes, `mox: own
  <key-path>` head directives (or `mox: disown` for the complement; for
  strict JSON, `own`/`disown` attributes) scope mox to the declared
  subtrees. mox never changes a byte of the
  other side -- verified before every write, refused when it cannot be
  proven -- and an optional `mox: check` script must accept each
  candidate. Onboard with `mox add --own`; the walkthrough is in
  [docs/usage.md](docs/usage.md#a-file-a-program-also-writes).
- **Ignore rules** -- a repo-scoped `.moxignore` (gitignore syntax,
  axis-gated like any file) keeps paths out of mox entirely; `mox init`
  scaffolds one guarding common secret paths. See
  [docs/ignore.md](docs/ignore.md).
- **Setup scripts** -- `scripts/pre/` run before the write pass,
  `scripts/post/` after, every apply; gate by subdir
  (`scripts/pre/os=darwin/`) or a leading `# mox: when`, and guard
  expensive work with `mox trigger`.
- **Packages** -- a `data/packages/*.toml` manifest declares what belongs on
  a machine across brew, apt, dnf, pacman, zypper, scoop and winget, and any
  other manager through an executable in `scripts/backends/`. A manager the
  manifest pins an installer for is installed from it when absent. `status`
  reports what is missing, removed or untracked, `apply` installs the
  missing and leaves off a package this machine held and lost, and `commit`
  records what you installed or uninstalled by hand. Never uninstalls. `status`,
  `apply` and `commit` all run a repo's backend executables.
  A repo without that directory queries no package manager at all. See
  [docs/packages.md](docs/packages.md).

## Commands

Full behavioral contracts for every command are in
[docs/commands.md](docs/commands.md).

| Command | What it does |
| --- | --- |
| `init` | Initialize a fresh repo skeleton (`git init` it yourself before publishing); `--clone <url>` clones an existing one and stops for review (`--apply` to bootstrap in one step) |
| `add <path>` / `add -r <dir>` | Start managing a live file (or every file under a dir) as `src/` sources; `--own`/`--disown` key-paths onboard a partially owned file |
| `apply` | Compose and write every managed file. Never silently overwrites a hand-edited live file: leaves drift untouched and reports it, resolved with `apply --overwrite <path>` or `commit <path>`; also installs the packages a `data/packages/` manifest declares, bootstrapping an absent manager first |
| `commit` | Route live-file edits back into their sources -- per hunk for text, per key for merged layers -- confirming each, and verifying that no configuration you did not choose changes; also offers each untracked package to record or blacklist, and each removed one to drop, keep off this machine, or install again |
| `diff` / `status` | Composed-vs-live diff; per-file state (`clean`, `OUTDATED`, `DRIFT`, `STALE` for a file whose source left the tree, `ERROR` for one that does not parse, ...) plus the live probe log, plus a `packages:` section when the repo declares one. `status` exits 1 on anything actionable |
| `edit <name>` | Open the source behind a live path in `$EDITOR`; `--axis <tuple>` opens the overlay or fragment for that variant |
| `mv <old> <new>` / `remove <name>` | Rename a source (every machine's next apply writes the new live path and removes the old file, or reports it as drift if edited) / stop managing (source to recoverable trash; every machine keeps its live file; `--purge` removes it here and lets other machines remove theirs) |
| `export <out>` | Bake the fully composed tree to a directory (`--as <tuple>` for another machine's view) -- the walk-away guarantee |
| `facts` | List, set, and interview for facts; `facts probe` resolves one `tool=`/`env=` query scriptably |
| `data <name>` | Print a data source as TOML or JSON, with your machine-local private copy shadowing the repo's |
| `doctor` | Health report (untracked sources, uncarriable modes, dead gates, malformed state, a private `data/` file nothing applies); exits 1 while any problem or advisory remains or a check could not run; `--fix` performs the safe rebuilds |
| `snapshot` / `rollback [<id>]` | List pre-overwrite snapshots; restore live files from one, newest by default |
| `update` | Fetch, rebase, and apply -- the inbound edge; refuses uncommitted changes and stops on a rebase conflict |
| `publish [-m <msg>]` | Commit the source tree and push -- the outbound edge; stages only mox's own directories |
| `path` / `git -- <args>` | Print the repo dir (`cd $(mox path)`); run git in it from anywhere |
| `secret <uri>` | Resolve a secret URI to stdout |
| `trigger ...` | Staleness primitives for setup scripts (`hash`, `seen-version`, `every`) |
| `upgrade` / `uninstall` | Self-update, `SHA256SUMS`-verified / remove machine-local state, preserving your repo, the private layer, snapshots and trash |
| `version` | Show the running mox version |

## Privacy

**Nothing about a machine leaves it.** mox records no per-machine file in the
repo. `commit` decides where an edit belongs by simulating it against the
configurations your source expresses (`os=darwin`, `profile=work`), and by
asking you. Your facts -- an email, a signing key -- are values, never
classifications: they stay in `$XDG_CONFIG_HOME/mox/facts.toml` and never enter
the repo in any form.
