# Using mox day to day

Everything in mox is two motions: **edit a live config where it lives, then
`mox commit`** -- and, for how a config *varies* across machines, **edit its
source, then `mox apply`**. This walks through the tasks they show up in. For
the composition model behind them, see the
[README](../README.md#how-it-works); for the full comment DSL, [dsl.md](dsl.md).

Throughout, `mox` is assumed on your `PATH` (the installer puts it in
`~/.local/bin`). The repo mox reads from is `$MOX_REPO`, defaulting to
`~/.local/share/mox/dotfiles`.

## Starting out

On a machine that already has your dotfiles repo published:

```sh
# install mox, clone the repo, and apply -- in one line
# (<you> expands to https://github.com/<you>/dotfiles; owner/repo,
# host/owner/repo, full URLs, ssh remotes, and local paths work too)
sh -c "$(curl -fsSL https://raw.githubusercontent.com/sakakibara/mox/main/install.sh)" -- \
    init --clone <you> --apply
```

On a fresh Mac this asks once for your administrator password, which
installing the Xcode Command Line Tools (before the clone) and Homebrew (when
your repo bootstraps it) both need.

Starting fresh with nothing yet:

```sh
mox init          # creates the repo skeleton (src/, scripts/)
```

Either way, `mox apply` interviews you once for any facts your files need (an
email, a signing key) and writes them to `$XDG_CONFIG_HOME/mox/facts.toml` -- which
stays on the machine, never in the repo. There is no schema to maintain: apply
scans the repo for what it actually asks -- a gate compared by value, a
capture, a script's `MOX_FACT_*` use -- and asks only the questions a
condition reachable on this machine's answers-so-far still leaves open, so a
personal machine is never asked a work-only or backend-only question. On a
machine with no one to answer -- CI, a scripted bootstrap -- `mox apply
--defaults` never prompts: it binds each fact to its declared default (a
capture's `| default`, or a source's own `# mox: default <name>="<value>"`)
and declines everything else, a decline being a persisted empty value, not an
error.

## Managing a file

`mox add` copies a live file into `src/` under its normal name:

```sh
mox add ~/.config/fish/config.fish     # -> src/.config/fish/config.fish
mox add -r ~/.config/nvim             # every file under a directory
```

The file is now managed. Check state any time:

```sh
mox status        # clean / OUTDATED / DRIFT / MISSING / STALE / GATED / ERROR per file
mox diff          # the actual composed-vs-live diff
```

## The edit loop

Day to day, change a config by editing the **live** file, where it lives --
your shell or editor picks the change up immediately, like it would on an
unmanaged machine -- then let mox route it back into the repo:

```sh
vim ~/.zshrc             # edit the real file, in place
mox commit ~/.zshrc      # status, diff, apply, and commit all take paths
```

A path argument is absolute, `~`-relative, or relative to the directory you
are in -- so `cd ~/.config/nvim && mox commit init.lua` works, and tab
completion there gives you an argument that means what it looks like. See
[Path arguments](commands.md#path-arguments).

Structure -- an overlay, a `# mox: when` region, a loop, anything about how
the file *varies* -- lives only in sources. For that, edit the **source**
and apply:

```sh
mox edit --apply ~/.zshrc  # opens src/.zshrc in $EDITOR, then writes it live
mox edit ~/.zshrc          # the same without the write; --axis <tuple> for an overlay
mox apply                  # composes and writes everything (--dry-run to preview)
```

`commit` confirms each change and routes it to the right place. A text file
routes per hunk -- a base line to `src/`, a fragment line to its fragment, a
loop-row edit to its data source:

```
.zshrc  hunk 1/1  ->  src/.zshrc (base)
    - export EDITOR=vim
    + export EDITOR=nvim
  [Y]es  [s]kip  [q]uit  [?]help
```

A file composed by **merging layers** (TOML/JSON/YAML/INI/gitconfig) routes per
**key** instead: each changed key goes to the layer that defines it -- edit the
theme your `os=darwin` overlay set, and `[y]` writes the overlay, not the base.
`[p]` picks a different layer; placing a key in a *less* specific layer promotes
it, deleting the overrides that shadowed it here, and if that changes what any
other machine composes, mox lists those configurations with before/after values
and asks first:

```
config.toml  key 1/1  ->  write to os=darwin.toml
    theme  ->  write to os=darwin.toml
      - "gruvbox"
      + "solarized"
  [Y]es  [p]ick  [s]kip  [q]uit  [?]help
```

A line whose value came from a fact (`<machine.email>`) offers `[f]` -- update
the fact itself, in `facts.toml`, never the repo -- or `[d]` to change the
source's `| default` instead. A value derived from a secret is never routed.

For a file mox owns only part of, `commit` sees just the owned content: an
edit on the program's side of the contract is never routed. See [A file a program also writes](#a-file-a-program-also-writes).

Every routed edit is verified before it sticks: mox recomposes the file under
every configuration its sources express, and if any configuration you did not
choose to change composes differently, the edit is rolled back.

When the repo declares packages, the same run then offers each untracked one
`[y/b/s]`, then each removed one (declared, held here before, and now gone)
`[r/k/i/s]`; see [Packages](#packages).

## When apply meets an edited live file

`mox apply` never silently overwrites a live file you (or a program) edited
since mox last wrote it. It does not prompt either: it writes the files that
are clean, leaves the drifted ones untouched, and prints a report of them:

```
mox apply
  wrote ~/.zshrc

Applied: 1 written, 0 removed, 0 unchanged, 0 skipped, 1 drifted, 0 failed; scripts: 0 ran, 0 skipped, 0 failed, 0 blocked, 0 declined
Packages: 1 installed, 0 failed

  Applied 1 file. 1 drifted, left untouched -- nothing was overwritten.

    ~/.config/nvim/pack-lock.json  edited since mox wrote it  overwrite: whole file

  take the repo's version:  mox apply --overwrite ~/.config/nvim/pack-lock.json
  keep your edit:           mox commit ~/.config/nvim/pack-lock.json
```

Both resolutions are spelled out, and with exactly one drifted file each
names it directly. With more than one they take a `<path>` instead: a
pre-filled command that names the wrong file is worse than one you complete
yourself. A row `not a symlink` -- a file, directory or special file where
a symlink belongs -- has only the first: it holds no link target for `mox
commit` to keep.

Every path in the drift report is shown against `~`, including in those
commands -- mox expands the tilde itself, so they survive being pasted
anywhere; `mox diff` labels its `---`/`+++` headers with the absolute path.
`--json`/`--porcelain` emit the real absolute path. When a row's details do
not fit the terminal they move under the path rather than shortening it; only
a path wider than the terminal itself is elided, and never in the commands.

`mox apply --overwrite <path>` discards the live edit and writes the composed
output (snapshotted first, recoverable via `mox rollback`). `mox commit <path>`
keeps the live edit, routing it back into the source so the file ends in sync.
`--overwrite` with no path takes the repo's version of every drifted file;
`mox status --drift` lists them all (`--json`/`--porcelain` for tooling). The
run exits 1 while any drift is unresolved, so a script notices.

## A Mac-only (or per-profile) difference

The point of mox is per-machine variation without per-machine files. Two ways,
by file type:

**Structured file** (TOML/JSON/YAML/INI/gitconfig) -- add a partial overlay
beside the base:

```
src/.config/aerospace/aerospace.toml            # the base (all machines)
src/.config/aerospace/aerospace.toml.d/os=darwin.toml   # merged in on macOS
```

The overlay deep-merges into the base; the most specific matching tuple wins.
Tuples combine, e.g. `os=darwin+arch=aarch64.toml`.

**Text or code file** -- gate a region in place with the comment DSL:

```fish
# mox: when os=darwin
    set -gx HOMEBREW_PREFIX /opt/homebrew
# mox: end
```

An axis like `os=darwin` is any fact your source compares *by value*. The set of
configurations is discovered from what your sources mention -- mox never records
which machine you are on.

## A per-machine value

A value that differs per machine (your email, a key) is a **fact**, not an axis.
Reference it in a source with a capture:

```gitconfig
[user]
	email = <machine.email | default "you@example.com">
```

Set it (or let `mox apply` prompt you):

```sh
mox facts                       # list; interview for anything missing
mox facts set email you@work.com
```

Pressing Enter at a prompt with no default binds the empty string -- a
decline, not a skip: mox never asks again, and every gate or capture on that
fact reads it as unset. `mox facts set <name> ""` declines the same way from
a script. To change an answer you already gave (or revisit a decline),
`mox facts ask <name>` re-asks that one fact with its full choice list and
default; `mox facts ask` with no name re-asks every fact still unbound or
declined.

Facts live in `$XDG_CONFIG_HOME/mox/facts.toml` on the machine only.

## A secret

Resolve a secret at apply time -- it is written live but never cached or
committed. Whole line:

```toml
# mox: secret "op://Personal/GitHub/token"
```

Or mid-line:

```sh
export TOKEN="<secret:op://Personal/GitHub/token>"
```

Schemes: `env:`, `file://`, `op://` (1Password), `pass://`, `cmd:`. A file that
resolves an `op://`/`pass://` secret is written owner-only: 0600, unless
`.mox/attributes.toml` sets the mode (which wins outright) or the live file is
already no wider than that (a hand-set 0400 is kept, not loosened).

## Keeping secrets out

A fresh repo from `mox init` already has a `.moxignore` guarding common
credential paths (SSH keys, `*.pem`, Claude's credential files): `add`
refuses a path it matches (`--force` overrides), and `apply` skips a
tracked one a rule has come to cover. Add your own patterns to
`.moxignore` (gitignore syntax) to keep other paths out. Full reference:
[docs/ignore.md](ignore.md).

## A file a program also writes

Some live files are shared with the program that reads them: you manage a few
keymap tables of `~/.codex/config.toml`, the program rewrites the rest at
runtime. Whole-file management would see every program write as drift.
Instead, declare which key-paths are *yours* -- in the source file itself, as
head directives in its leading comment block:

```toml
# mox: own tui.keymap.global
# mox: own tui.keymap.composer
# mox: own tui.keymap.editor
# mox: check "scripts/check/codex-config"
[tui.keymap.global]
...
```

mox then manages only those subtrees, and never changes a byte outside them --
verified before every write. The remainder is the program's: `apply` carries it
through verbatim, and `status`, `diff`, and `commit` never even look at it.

When the PROGRAM's region is the sparse one -- a settings file where you
manage nearly everything and the program writes a key or two back -- declare
the complement instead. A `.json` file is strict JSON, which has no comments,
so its declaration goes in `.mox/attributes.toml` and its source stays plain
JSON:

```toml
[".claude/settings.json"]
disown = ["model"]
```

Under `disown` the whole file is yours EXCEPT the declared subtrees: apply
reasserts your keys and preserves the program's spans byte-for-byte, present
or not. A declared path owns its whole subtree either way, the directives
never reach the live file, and the full grammar and rules are in
[dsl.md](dsl.md#file-attributes-and-head-directives). A file whose program
reads comments (`.jsonc`, or `format = "jsonc"` for a `.json` path) declares
in its head instead, as `// mox: disown model`.

For a file that should exist only where its tool does, make the base
directive-only: the ownership lines plus a whole-file gate, no content, with
the owned content coming from `<name>.d/` overlays (a strict-JSON target puts
both in its attributes, as `own` and `when`, and needs no base at all):

```toml
# mox: own tui.keymap.global
# mox: when tool=codex
```

with the keymap itself in `config.toml.d/os=darwin.toml` (or any overlay
that matches the machine). On a machine where the gate fails, the live file
and mox's records are untouched; where it holds, the matching overlays
compose the owned content and apply patches it in. This is the pattern for
declaring ownership over machine-gated files.

### Taking ownership

`mox add --own` onboards a live file in one step:

```sh
mox add --own tui.keymap.global --own tui.keymap.composer \
        --own tui.keymap.editor ~/.codex/config.toml
```

It extracts the named subtrees' raw bytes into a new source file (your comments
inside them survive verbatim), writes the `mox: own` directive lines at its
head -- the declaration and the content are created together, in one file --
and reports how much of the file remains the program's. For a strict-JSON
file the declaration is written into `.mox/attributes.toml` instead, and the
source is the extracted JSON alone. A `.json` live file holding comments is
captured as JSONC, recorded as `format = "jsonc"` with a note saying why.
When the live layout forces it, the extraction reorders spans -- a root-level
key is placed before the block tables so it parses the same -- and the capture
is validated three ways before anything is written: it must parse, lie entirely
within the declaration, and reproduce the live owned content exactly.

`mox add --disown <key-path>` (repeatable, exclusive with `--own`) is the
inverse: the whole live file minus the named subtrees becomes the source,
prefixed with `mox: disown` lines -- comments outside the spans survive
verbatim, and the same three-way validation runs against the owned
complement.

A machine-gated partial file onboards in one command with `--gate
<axis-expr>`:

```sh
mox add --own tui.keymap.global --gate "tool=codex" ~/.codex/config.toml
```

The created source head is the ownership directives followed by the
whole-file `mox: when` gate line (for strict JSON, the `when` attribute), so
the file applies only where the expression holds and stays untouched
everywhere else. The expression must
parse; a malformed one is refused with the parser's diagnostic, and nothing
is written.

A named path absent from the live file is an error; a key you want kept *out*
everywhere is declared with `--own-absent <key-path>` instead (own mode only),
and apply then enforces its absence. A plain `mox add` of a target whose
source declares ownership is refused (it is managed per key-path), and
`add -r` skips it.

Backing out of ownership is the declaration edit in reverse: delete the `mox:
own` (or `mox: disown`) lines from the source, or the `own`/`disown` key from
a strict-JSON target's attributes, and the next `mox apply` returns the file
to whole-file management -- the whole composed source becomes the contract,
drift-checked as one file.

### The lifecycle

- `mox apply` patches the owned content to the composed state and preserves
  every protected byte exactly -- the declared subtrees under `own`, their
  complement under `disown`. A live file that does not parse is refused
  rather than guessed at; an `own` path the composed source does not populate
  is removed from the live file (through the same drift rule below -- a value
  that changed there is drift, never a silent removal); a file whose
  whole-file gate is off for this machine is untouched entirely.
- `mox status` and `mox diff` judge only the owned content: `DRIFT` means it
  changed outside mox, and the program's writes on the protected side never
  surface. The diff is the canonical composed content against the live
  content, labeled with the live path.
- `mox commit` routes per key over the owned content, exactly like a layered
  structured file.

Owned content in `diff` and `export` output is rendered in mox's canonical
serialization: one `= <path>` header line per declared path, the subtree's
keys sorted and indented under it (`key = value` for scalars, `key:` for
nested tables). Each diff hunk is preceded by the `= <path>` header of the
section it falls in, so a changed value always names its key. For a partial
target, `mox export` writes exactly this serialization: the owned
contract is the deliverable, never a whole live file that belongs partly to
the program.

Drift protection follows the whole-file rule over the owned content: it is
compared against what mox last applied, and a mismatch is reported as drift
and left untouched instead of overwritten. First contact -- no
applied record yet, a path newly added to `own`, or one removed from
`disown` -- needs consent too: live content already matching the source is
adopted without asking (`adopted` in the apply output); anything else is
`DRIFT`, resolved the usual way -- `mox apply --overwrite <path>` or
`mox commit <path>`. A path newly added to `disown` simply
stops being compared -- the protected set grew. There is no way for mox to
take over existing content without you seeing it.

### Validating before the write

The optional `check` directive names a repo-relative executable (plus
arguments) that must accept every candidate before it lands -- app-specific
logic like "the program must parse this" stays in a small repo script:

```sh
#!/bin/sh
# scripts/check/codex-config
exec the-program --validate-config "$MOX_CHECK_FILE"
```

The candidate is materialized in a private temp dir; the hook gets
`MOX_CHECK_FILE` and `MOX_CHECK_DIR` and accepts with exit 0. Any other exit,
or a timeout, refuses the file and reports the hook's output. The full
contract -- spawn rules, timeout override, trust model -- is in
[dsl.md](dsl.md#file-attributes-and-head-directives). Under `--skip-scripts` the hook does not run
and a check-bearing file is not written: never an unvalidated install.

### Secrets in owned content

An owned path whose composed value resolves a [secret](#a-secret) follows the
usual rule -- cleartext is written live, never cached -- so the owned record
keeps only a hash. The consequences: `mox diff` masks such keys on both sides
(a change confined to secret keys shows no diff), `mox commit` skips the file
(`contains a secret; edit its source directly` -- there is no cleartext to
route), snapshots store masked
values, and `mox rollback` refuses a snapshot whose owned values were masked:
placeholders are never written live; re-apply the source instead.

## Packages

A `data/packages/*.toml` manifest declares which packages belong on a machine,
gated by the same axes your files use. `mox status` grows a `packages:` section
naming what each manager is `MISSING`, what this machine held and has lost
(`REMOVED`), what it has `UNTRACKED`, and what it holds `ASTRAY` under a name
that has moved to another package; `mox apply` installs the missing ones,
bootstrapping a declared manager that is not there yet, and leaves a removed
one off the machine; `mox commit` offers each untracked package `[y/b/s]` --
record it in the manifest, blacklist it so it is never offered again, or
leave it -- and each removed one `[r/k/i/s]` -- remove its row, keep it off
this machine, have the next apply install it, or leave it. Apply never
uninstalls: nothing is removed behind you. A repo with no
`data/packages/` directory is not using any of this, and queries no package
manager at all. The manifest format, the seven shipped backends, and the
plugin contract for any other manager are in [packages.md](packages.md).

## Syncing a second machine

Configuration moves along one line -- live file, source, remote -- and mox
names each direction:

```sh
mox publish -m "..."   # here:  source -> remote
mox update             # there: remote -> source -> live
```

`publish` commits the repo's pending source changes and pushes them. It stages
only mox's own directories, so a stray note or a pasted credential sitting
beside your sources is never published: it is reported and left alone, with
or without `-m`. A bare `publish` pushes what is already committed, and
refuses rather than invent a message when a path mox owns is dirty. Routing
a *live-file* edit into its source is still `mox commit` -- publish never
does that silently.

`update` fetches, rebases onto the upstream, and applies, so the machine ends
the run current rather than merely holding current sources. It refuses to
proceed with uncommitted changes, and a rebase conflict stops for you to
resolve or abort rather than being auto-merged. `--no-apply` stops after the
rebase when you want a `mox diff` first. It never publishes.

## Reaching the repo

The repo lives at `$MOX_REPO` (`~/.local/share/mox/dotfiles` by default) --
somewhere you never stand. Two ways in, from wherever you are:

```sh
cd $(mox path)              # the sole line on stdout is the path
mox git -- log --oneline    # run git in the repo without leaving here
```

`mox git` passes git's output and exit code through untouched; put flags after
`--` so mox does not read them as its own.

## Undoing an apply

Every overwrite or removal keeps what it replaced first, as a snapshot named
by the run's id:

```sh
mox rollback            # the newest snapshot, named as it goes
mox snapshot            # list them, oldest first
mox snapshot <id>       # what one holds, and where each kept copy is
mox rollback <id>       # restore the live files from a specific one
```

A run interrupted part way keeps what it had done; the next command picks it
up, so its snapshot is there to roll back.

A snapshot keeps no secret mox wrote through a secret reference. A file mox
wrote a secret into is kept with each secret replaced by
`<mox:redacted-secret>`, and rollback fills those back from the file it
replaces when that file is the one mox last wrote and holds the same secret
lines. Lines you added or edited in such a file are left out of the
snapshot, since mox cannot tell them from a line holding a value it wrote,
and a file mox kept no outline for keeps no line; the run names the file and
what it left out, `apply --dry-run` says so first for a file apply
overwrites, and rollback refuses such a copy, naming where it is. Every
other file is kept as it is. A link mox planted from a resolved secret is
kept by the sha256 of its target alone, and so is one an earlier mox
recorded until an apply records it again; the run names it, and rollback
refuses it: re-apply its source, or recreate the link by hand.

A [partially owned file](#a-file-a-program-also-writes) is not whole-file
restored -- that would clobber what the program wrote since the snapshot.
Rollback re-patches the snapshot's owned content onto the *current* live
file, through the same verification and `check` hook as apply.

`mox diff` before an apply, and `mox apply --dry-run`, both let you look before
you leap.

## Keeping mox current

```sh
mox upgrade             # latest release, verified against SHA256SUMS; never downgrades
mox upgrade v0.1.2      # a specific version -- an explicit older one does downgrade
```

## When something looks wrong

```sh
mox doctor              # untracked sources, un-carryable modes, dead gates, bad state
mox doctor --fix        # perform the safe rebuilds
```
