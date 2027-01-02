# Changelog

All notable changes to mox are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.16.0] - 2027-01-02

### Added
- A symlink source of any key takes axis overlays: its base and each
  `<key>.d/<axis>=<value>` file are alternative link targets, and the
  most specific one whose name matches the machine and whose own head
  `when` holds is linked. A head `when` conditions only its own
  alternative, so with the base gated off a matching overlay still
  links, and an overlay gated off falls back to the next alternative.
  On a machine an overlay's name matches, its head is checked as the
  base's is: an `own`, `disown` or `check` line, or a head directive in
  another marker, is that file's `ERROR` there. A key with no binary
  extension (`mylink`, `conf.toml`, `x.json`) refused an overlay
  (`OverlayOnTextFile`). A link whose target holds `mox:` directive text
  or capture syntax now reads it as such.

### Changed
- BREAKING: `mox rollback` refuses to put back a link whose snapshot
  kept no target, `ERROR <path> (not restored: <reason>, so the snapshot
  kept no target; re-apply its source, or recreate the link by hand)`,
  and exits 1; it restored the target it had kept in clear. `mox
  snapshot <id>`, rollback's lines and the quarantined journals `mox
  doctor` lists print such a link as `link (not kept: <reason>)`, a link
  a snapshot taken by an earlier mox holds as `link (kept by an earlier
  mox; generation <id> keeps it under key <key>)`, or `journal <path>`
  in place of `generation <id>` for a run read from its journal, never
  its target, and a link whose target was kept as `link -> <target>`,
  where rollback's lines said `the link it held points to <target>`. A
  refused restore can be finished by hand from that listing, except a
  link whose target was not kept or that an earlier mox kept. Right
  after upgrading this reaches every link an earlier mox recorded, until
  an apply records it again (see Upgrading). What mox keeps of a link it
  cannot vouch for can outlive the link, after `mox remove`, `mox remove
  --purge` or the notes taken on upgrade: a link you place at that path
  later is then refused by `mox add` and `mox commit`, and a snapshot of
  it keeps no target, until mox records something at that path. So is a
  link at any path, moved or copied there, whose target is that of one
  mox planted from a secret (`its target is one mox planted from a
  secret`), while mox keeps that link's record, what its release left,
  or a retained snapshot of it. To get such a link back, re-apply its
  source, or recreate the link by hand.

### Upgrading
- mox state is now version 3. An earlier mox refuses it (`state written
  by a newer mox (v3); upgrade mox to use <dir>`) and changes nothing. A
  run of this version that did not finish leaves a `<id>.v3.jsonl`
  journal, which an earlier mox neither reads nor deletes; the next
  command of this version folds it, or moves it to `v2/quarantine/`
  when an earlier mox committed since.
- What an earlier mox wrote is kept as it is: the generations and
  quarantined journals it left keep the link targets they hold, a
  secret's included, until they age out (`MOX_SNAPSHOT_RETENTION`) or
  you remove them (`mox uninstall --purge-snapshots`, or deleting the
  state directory), and a journal it left unfinished is folded with
  them, its entries as they are. No record or snapshot this version
  takes holds such a target, and no command prints one. A link record an
  earlier mox wrote is read without its target, as not saying whether a
  secret built the link: until a `mox apply` whose source composes to
  that same link records it again, removing or replacing the link keeps
  no target of it, and `mox add` refuses it (`an earlier mox recorded a
  link here without saying whether a secret built it`). `mox commit`
  judges the record as that apply would mark it: it keeps a re-pointed
  link whose source composes, with no secret, to the link the record
  names, and refuses any other.
- A link an earlier mox recorded and then released (by `mox remove`, a
  tombstone, or a source that left the tree while the link stayed) left
  nothing in its state, so it read as a link you made. The first
  generation this version writes notes, once, every path a retained
  generation of an earlier mox records as a link and the current one
  does not, whether or not a link stands there now, and each command it
  runs, until a generation it writes keeps these notes, notes every path
  the attributes of the repo or the private layer tombstone (`released =
  true`) where a link stands that mox holds no record of. A note refuses
  only a link standing at its path or placed there later: removing or
  replacing such a link keeps no target of it, and `mox add` and `mox
  commit` refuse it (`an earlier mox kept a link here without saying
  whether a secret built it`), until mox records the path again. A link
  an earlier mox stopped managing that neither names, one whose source
  left the tree while it stayed, still reads as a link you made. A link
  `mox rollback` puts back from a snapshot an earlier mox took is
  refused the same way until an apply records it. A path naming a link
  an earlier mox recorded or released is judged as itself when mox
  cannot look up the path it recorded, such as a hard link whose other
  name is in a folder closed to mox: mox finds a link by its target
  alone only when a secret built it.

### Fixed
- `mox commit` no longer drops lines from a symlink's source when you
  keep a re-pointed link. A source holding more than its current target
  line -- a `default` line, or a region that is false on this machine --
  is reported `manual` and left unchanged; it was rewritten to the bare
  new target, losing those lines, another machine's target among them.
- `mox status` says why a symlink source failed to compose, as it does
  for a regular file: its `ERROR` row names the error and, where compose
  reports one, the failing item, such as
  `(compose failed: UnknownMachineField: machine.nosuch)`; it named only
  the path.
- A file `mox apply` wrote whose source then became a symlink
  (`symlink = true` in `.mox/attributes.toml`) is replaced by the link,
  snapshot first, while it still holds what mox wrote; `mox status`
  reports it `OUTDATED` and `apply --dry-run` as a write. It was
  `DRIFT`, left in place until `apply --overwrite`. As with any removal,
  the snapshot of a file mox wrote a secret into keeps it masked, so
  rollback leaves its secrets to be filled in by hand.
- `apply --dry-run` names what the snapshot would leave out of a file
  mox wrote a secret into when it replaces that file with a symlink, as
  it does for an overwrite; it said nothing. When the copy leaves no
  line out, that line, the run's, and the one `mox rollback` prints when
  it puts a link back over such a file end `rollback cannot fill them,
  since a symlink, not a file, is left here`; the run and rollback said
  no file was left there.
- The drift report names a file, directory or special file where a
  symlink belongs `not a symlink` (`overwrite: replace with the link`)
  and offers only `mox apply --overwrite <path>` for it. It read
  `symlink target differs` and offered `mox commit <path>`, which keeps
  nothing there.
- A symlink source keyed `.png`, `.jpg`, `.jpeg`, `.icns`, `.pem`,
  `.crt`, `.key`, `.so`, `.dylib`, `.woff`, `.woff2` or `.ttf` is
  composed as text, as any other key's is: its head `when` gates the
  link and its captures expand. mox linked the whole source text, a
  `when` line included, on every machine, and left a capture such as
  `<machine.home>` or `<env.X>` in the target as written. A
  `<secret:...>` in such a target, or in any symlink's overlay, now
  resolves.
- A symlink source keyed like a script (`.sh`, `.fish`, `.ps1`,
  `.zshrc`, ...) writes a capture's value into its link target as it
  is. mox encoded the value by the script's quoting rules: `mox apply`
  refused one it could not encode where the capture stood, such as a
  value holding a space outside quotes (`CaptureContextRefused`), and
  added escapes to one inside quotes, so `/tmp/"<env.X>"` with `X` set
  to `a$b` linked `/tmp/"a\$b"`. On upgrade such a link reads
  `OUTDATED`, and the next `mox apply` re-points it.
- A source of axis overlays alone, with no base, whose key is marked
  `symlink = true` is planted as a symlink; mox wrote a regular file
  holding the target.
- A symlink source's directives are read in the comment marker its key's
  extension names, or else the one its text shows, whatever the key's
  format, by every command. A `.jsonc` symlink led by `# mox: when` was
  an `ERROR` in every command and was never linked.
- Fact discovery reads a `.json` symlink's `# mox: when`. With
  `b.json` led by `# mox: when profile=work` and no other source naming
  `profile`, `mox facts` now reports `missing facts: profile` and exits
  1, and `mox status` and `mox apply` list `profile` as unbound; mox
  never asked for it.
- An `own`, `disown` or `check` line in a symlink's head is that file's
  `ERROR`, whatever its key, and every other file is still written. On
  a symlink keyed as TOML, YAML, INI, JSONC or gitconfig it stopped
  every command but `mox rollback`, which warned (`ownership
  declaration: <key>: own cannot combine with symlink; whole-file
  restores proceed, partial targets cannot be re-patched`) and
  restored.
- `mox commit` reports a re-pointed link of a gated binary-extension key
  as manual and leaves its source as it is; it wrote the bare new target
  over the source, dropping the gate.
- `mox apply` names a bad `os=` or `arch=` value once for a file it
  kept off, however often that file's gates spell it; it named the
  value at each spelling.
- A symlink mox planted whose source now composes to nothing on this
  machine (for example, its source gained `# mox: when os=linux` and the
  machine is darwin) is removed by `mox apply`, as such a regular file
  is: `removed ~/x (composes to nothing)`, snapshot first, so `mox
  rollback` puts the link back, unless the snapshot keeps no target of
  it, as for a link planted from a secret or one an earlier mox
  recorded that no apply has recorded again. `mox status` calls it
  `STALE` and `mox apply --dry-run` says `would remove`. Before, apply
  skipped the link and left it in place, and status called it `GATED`.
  A link under a symlinked directory is still left in place. A link
  re-pointed, or replaced by a file mox can read, since mox planted it
  is now drift: `mox status` and `mox apply` exit 1 for it, as for any
  drift, and list it in `--json` and `--porcelain` as `vanished`. Its
  report row says `no longer composed; re-pointed` or `no longer
  composed; now a file`, with `overwrite: remove the link` or `remove
  the file`.
- `mox status` reports a file mox wrote whose source has since become a
  symlink that composes to nothing on this machine as apply treats it:
  `STALE` while it holds what mox wrote, which apply removes, and
  `DRIFT` once edited, which apply keeps; both exit 1, and the edited
  one is listed in `--json` and `--porcelain`. It said `GATED`, exit 0.
- `mox diff` shows symlinks; it printed nothing for any symlink source,
  even one `mox status` reported as `MISSING`, `OUTDATED`, `STALE` or
  `DRIFT`. The link `mox apply` makes shows as the line
  `symlink -> <target>`, against what it replaces, in one hunk even
  where the text matches: an old link, a file's content
  (`file (unreadable)` when diff cannot read it), or one line naming the
  kind of any other entry, such as `directory`. A file mox wrote before
  its source became a symlink shows so whether apply replaces it, as it
  does while the file holds what mox wrote, or only `apply --overwrite`
  does, once it is edited. A link mox planted whose source now composes
  to nothing on this machine, which apply removes, shows as its line
  removed. Once re-pointed or replaced by a file, it is drift that apply
  keeps, and shows as `apply --overwrite` removes it: the link's line,
  or the file's content. `--stat` counts such a link like any file,
  and a link already in place shows nothing. A link apply would leave in
  place under a symlinked directory is named on stderr with apply's
  reason instead. A generator whose source has `symlink = true` shows
  the files it produces, as `mox apply --dry-run` lists them.
- `mox diff` never prints the target of a live link: a live link,
  wherever apply re-points, replaces or removes it, shows as
  `<mox:redacted-line>`, since mox keeps no outline of a link and cannot
  tell who made one. diff printed in clear the target of a link apply
  removes because its source left the tree or replaces with a file, a
  secret in it included. The new link shows as `symlink -> ` followed
  by its target masked as `mox apply` masks it, with every value the
  source resolves, where apply masks with the values resolved before it
  prints the link; a value resolved into any link target is masked in
  every other file, and a resolved value is also masked without the
  whitespace at its edges, as a link target holds it, when at least 8
  bytes are left. `mox commit` now counts a value resolved into a link
  target among those it never writes into a source.
- A live file `mox diff` cannot read is reported on stderr (`mox diff:
  <path>: read failed: <error>`), the rest of the run goes on, and diff
  exits 0, as it does for its other per-file errors. diff stopped the
  whole run with `mox: error: <error>` and exited 1.
- `mox apply` never prints a secret resolved into a symlink's target.
  Each line that names the target (`would symlink`, `symlinked`,
  `unchanged`, `replaced the file mox wrote at ... with a symlink`, and
  the rest) shows `<mox:redacted-secret>` where the secret sits, and
  wherever the target holds a value the run has resolved so far. A line
  of the target with a masked part shorter than 8 bytes shows as
  `<mox:redacted-secret>` whole, since the text around it would give the
  value away. apply printed the target in clear.
- `mox commit` reports a re-pointed symlink whose new target holds a
  value the run resolved, in any form mox writes it in or without the
  whitespace at its edges when at least 8 bytes are left, as `manual:
  <path> (symlink target changed, but its target may hold a secret: a
  target holding the value of <secret:URI> -- edit the source
  directly)` and exits 1, by `--dry-run`, `--yes` and the prompt alike,
  without printing the target. It printed the target and, when kept,
  wrote it into the source.
- mox state keeps no symlink target that holds a resolved
  `<secret:...>`. The link's record, every snapshot of it (a link inside
  a directory a snapshot keeps included) and the journal of a run that
  did not finish keep the sha256 of its target alone, and mox judges the
  link by that hash. A run that removes or replaces such a link says
  `the snapshot keeps no target for <path>: its target held a secret mox
  resolved, so rollback cannot restore it`, and a dry run says `would
  not keep a target` wherever the run would keep one. A snapshot of the
  link moved or copied elsewhere keeps no target either (`its target is
  one mox planted from a secret`) while mox keeps the original's record,
  what its release left, or a retained snapshot of it. mox state held
  the target in clear, and `mox snapshot <id>`, `mox rollback` and `mox
  doctor` printed it.
- `mox add` and `add -r` refuse a link mox planted from a secret and
  stopped managing while it stayed (by `mox remove`, a tombstone, a
  source that left the tree, or a directory above it that became a
  symlink), whatever it points to now: `mox add: <path>: mox planted a
  link here from a secret, so adding it could put the value in the repo.
  Write its source with the secret's reference, or pass
  --cleartext-secrets to add it as it is`, and nothing is added. The
  same holds once a file mox owns in part is written through the link,
  or the link's source is renamed by case alone on a case-insensitive
  volume, and for a link `mox rollback` puts back from a snapshot an
  earlier mox took with no note that mox planted it (`an earlier mox
  kept a link here without saying whether a secret built it`). The link
  moved or copied elsewhere is refused by its target (`its target is one
  mox planted from a secret`) while mox keeps the original's record,
  what its release left, or a retained snapshot of it; after that a copy
  is judged as one you made, as a copy of a file mox wrote a secret into
  is. So is a copy whose only trace is in a retained generation mox
  cannot read, which every run warns of and `mox doctor` reports.
  `--cleartext-secrets` adds it. add wrote its target into the repo.
- `mox add` judges a file or link by what mox keeps of every path that
  names it: a spelling in another case on a case-insensitive volume, a
  path through a symlinked directory, a hard link, or HOME given another
  way. A refusal another path gives names that path: `a link mox planted
  from a secret at <path>, which names this path, held a secret mox
  resolved`, and so in `mox commit` and in a snapshot's reason. It added
  `~/.CFG` though it refused `~/.cfg`.
- `mox add` and `add -r` judge a live symlink as a link, never by the
  file it points to, since they store the link's target, not that file:
  a link standing where mox wrote a secret into a file is added, where
  add refused it for that file's lines. `add --own` and `--disown`,
  which capture the file through the link, judge it by what mox keeps of
  the file the link points to; they judged the link's own path, and
  added through a link the secret mox wrote into the file behind it.
- `mox commit` reports a re-pointed link mox planted from a secret as
  `manual: <path> (symlink target changed, but mox planted it from a
  secret; keeping would put the value in the source -- edit the source
  directly)` and exits 1, also when the source no longer resolves the
  secret or mox stopped managing the link; a link mox cannot vouch for
  otherwise reads `but an earlier mox recorded it without saying whether
  a secret built it` or `but an earlier mox kept a link here without
  saying whether a secret built it`. It printed the new target and, when
  kept, wrote it into the source.

## [0.15.1] - 2026-12-20

### Changed
- Release binaries are built with Zig 0.17.1. Building from source still
  needs Zig 0.17.0 or later.

## [0.15.0] - 2026-12-18

### Changed
- BREAKING: building mox from source requires Zig 0.17.0
  (`minimum_zig_version`), and release binaries are built with it. On
  Zig 0.16, stay on 0.14.x; the README's Compatibility section gives its
  support dates.
- `mox doctor` no longer reports the `os=` values `wiiu`, `switch`,
  `gba`, `psx`, `tios` and `ashetos` or the `arch=` values `ez80`,
  `m88k` and `spork8`, which Zig 0.17 adds, as `bad-axis-value`
  advisories, and `mox apply` no longer warns about a whole-file gate
  that names one.

### Upgrading
- Building from source needs Zig 0.17.0; on Zig 0.16, build 0.14.x.
  Installing a release binary, by the install script or `mox upgrade`,
  needs no Zig.

### Fixed
- A command's `--help` lists each positional argument's help text under
  `Args:`, and `mox __schema` gives it as `help` on the argument's
  entry; both dropped it.
- A TOML file composed from more than one layer, or a partially owned
  TOML key, holding a string of 60 or more bytes with a newline and
  either a DEL character or a run of four or more `"` is written;
  `mox apply`, `mox status` and `mox export` reported the file as
  `ERROR` (`DEL in string` or `expected newline`, or `invariant check
  failed` for an owned key) and wrote nothing.
- mox reads a TOML file holding an inline table with both a dotted key
  and a quoted key containing a dot (`x = { a.b = 1, "a.b" = 2 }`); a
  source failed with `cannot redefine inline key`, and the live file of
  a partially owned target with `does not parse as toml`.
- `mox apply` writes the owned keys of a partially owned TOML file whose
  live file holds a dotted key inside an inline table
  (`x = { a.b = 1 }`), and masks its secret values in the snapshot; it
  failed with an empty `ERROR` line. `mox commit` routes an edit to a
  TOML layer holding such a key; it reported the edit as manual
  (`cannot hold this key`).
- `mox commit` writes CRLF on every line it adds to a TOML layer whose
  lines end with CRLF, including the end of a last line that had none;
  it wrote LF.
- `mox commit` adds a key to a TOML table that a layer defines only
  through dotted keys (`server.host = "a"`) as one more dotted key, and
  a layer's first top-level key on a line of its own before the first
  table header. Neither was committed: mox reported the first as manual
  (`cannot hold this key`) and refused the second.

## [0.14.0] - 2026-10-20

### Added
- mox records, per package manager and per machine, the declared packages
  each machine was seen holding, in `<state dir>/seen/`. Each `mox apply`
  that runs its package step, `--dry-run` aside, writes it; machines sharing
  a state directory each keep their own, keyed by the machine's identity. A
  record that is there but cannot be used (written by a newer mox,
  unreadable, unusable, or unidentifiable as this machine's) makes its
  manager broken for the run, saying what fixes it, rather than counting as
  none, unless no `[[packages]]` row, under any gate, declares a package for
  that manager (a `[[bootstrap]]` or `[[blacklist]]` row does not count). A
  state directory that `MOX_STATE_DIR` names may hold it before it holds
  the marker, and `mox uninstall` removes it.
- `mox commit` offers each removed package (see Changed) after the untracked
  ones: `r` deletes its row from the manifest, for every machine; `k` gates
  the row off this machine with `not machine="<m>"`; `i` has the next apply
  install it again; `s` (the default) decides later. `R`, `K` and `I` give
  that answer for every remaining removed package of the same manager. A row
  is edited only after the changed file loads back differing by exactly that
  change, and no answer changes the machine.

### Changed
- BREAKING: `mox apply`, and so `mox update`, no longer reinstalls a
  declared package this machine held and has lost -- one its manager now
  holds in no form, a dependency included. It is named on stderr, counted
  as `, N removed` in the summary, left uninstalled, and the run exits 1
  while one is left for a decision; it was installed again and the run
  exited 0. Run `mox commit` to remove its row, keep it off this machine, or
  have the next apply install it. A package a plugin backend manages is
  never judged removed.
- BREAKING: `mox status` reports such a package as `REMOVED`, counted
  toward the exit code and listed after the backend's missing packages;
  `--porcelain` adds a `package_removed` record (`backend`, `id`), and
  `--json` a package with `state: "removed"`. A script that reads either
  must accept the new kind or state; it was reported `MISSING` before.
- BREAKING: `mox commit` exits 1 in every mode (`--yes`, `--dry-run`, no
  terminal) while a removed package remains, as it does for an untracked
  one, and its package summary reads `packages: N recorded, N blacklisted,
  N removed, N kept off this machine, N set to install, N still untracked,
  N still removed`, with fields added mid-line; it read `N recorded, N
  blacklisted, N still untracked`. A commit that stops early says `N
  package change(s) already written` where it said `N package row(s)
  already recorded`.

### Upgrading
- A machine has no record until its first `mox apply` on 0.14.0, so that
  apply judges nothing removed: it installs every declared package the
  machine lacks, as 0.13 did, and records what the machine then holds. A
  package removed by hand before upgrading is installed again unless its
  row is removed or gated off this machine first; `mox status` lists such a
  package as `MISSING` beforehand.
- A script reading `mox status`, `mox apply` or `mox commit` must accept
  exit 1 while a removed package is left for a decision, and the new
  `package_removed` record and `state: "removed"` value.

## [0.13.1] - 2026-10-19

### Fixed
- `mox commit` routes an edited capture in a TOML, YAML or INI file to its
  fact or default, as it does in a shell or text file; it reported the line
  as "source no longer matches recorded provenance". A line inserted
  directly before or after a line a capture rewrote, in any of those files,
  routes into the source beside it instead of staying in the live file. A
  line inside a value of several lines (a YAML block scalar, a TOML
  multi-line string) is reported as manual rather than offered as a whole
  value.

## [0.13.0] - 2026-10-19

### Added
- `.jsonc` is a structured format: its layers merge, it can be partially
  owned, and `mox commit` writes edits back into it. `format = "jsonc"` in
  `.mox/attributes.toml` reads a `.json` target as JSONC too, for a program
  that reads comments (VS Code's `settings.json`, `tsconfig.json`).
- A strict-JSON target declares `own`, `disown`, `check`, `when` and
  `defaults` in its `.mox/attributes.toml` entry, where every other target
  writes head directives; fact discovery and the axis inventory read them.
  A symlink, whatever its key, takes none of these attributes: its
  directives live in the head of its source. A directive key on any other
  target is that file's error, naming the key and where the directive goes.
  Such a target needs no base: its attributes and overlays are a complete
  file.
- A file whose source left the tree -- deleted, moved, or released -- is
  `STALE` in `mox status` and shown as a pending removal by `mox diff`, and
  `mox apply` converges it: an unedited whole file or symlink is removed
  snapshot-first, an edited one is drift until named (`apply --overwrite
  <path>` removes it, `commit <path>` keeps the edit and forgets the path
  here), and a partially owned one is left in place, no longer managed, its
  records forgotten. Every record, and every generator's produced set, now
  names the repo and the HOME it was applied under, so one repo's apply, or
  a run under another HOME sharing the state directory, never touches
  another's files.
- `mox status` and `mox diff` show the files of a generator that left the
  tree, as the orphan sweep would judge them: `STALE` (or `DRIFT` when
  edited) "its generator left the tree", and an unedited one as a removal
  in the diff. A `.moxignore`-matched one is left alone by both the sweep
  and the preview.
- The private layer reads its own `<state dir>/private/.mox/attributes.toml`
  and joins fact discovery. A private entry may set any key for a
  private-only path, and only `mode` for a path the repo manages, which
  wins over the repo's mode and the automatic 0600.

### Changed
- What mox applied is kept as one history in `<state dir>/v2/`: each run
  that changes it writes a generation -- records, provenance, generators'
  produced sets, the private-layer and tombstone notes, and what the run
  displaced, its content kept by hash -- and makes it current last, so a
  run interrupted at any point leaves the state from before it or after it.
  An interrupted run's changes wait in a journal that the next command
  recovers; one that cannot be recovered is moved to `v2/quarantine/` and
  reported. `mox snapshot <id>` lists what a snapshot holds and where each
  kept copy is. The lock is a kernel lock the system releases when its
  holder dies, `mox private retire` takes it, `mox.lock` stays after a run,
  empty, and a filesystem that cannot lock a file fails closed. A command
  that reads the state without writing it holds `readers.lock`, next to
  `mox.lock`, shared while it runs (uninstall keeps the lock files); a run
  that commits meanwhile deletes no old snapshot and no unused content, a
  later one does, and `mox doctor` shows what waits for it. uninstall,
  `doctor --fix` and a command that recovers an interrupted run's journal
  wait for such a reader instead, saying so, and readers that start after
  such a step began waiting wait behind it, through `readers.gate`, a second
  lock file beside `readers.lock`, so overlapping readers cannot keep it
  waiting. See "The state directory" in commands.md.
- The state directory says it is mox's: mox writes `<state
  dir>/.mox-state` when it creates one, and every command that touches the
  state uses a directory `MOX_STATE_DIR` names only when it is absent,
  holds nothing but what a first run leaves beside the store, each in mox's
  form (lock files empty or holding a holder line, `bin/` holding only
  `mox`, `coupling/`, `triggers.txt`, `mox-path`, `zypper.txt`,
  `commit-recovery/`, a check hook's `check-<16 hex>` directory and its
  `.out` file) and the files a file browser leaves (`.DS_Store`,
  `Thumbs.db`, `desktop.ini`), or holds that marker. The private layer alone
  is no evidence: set it up under a `MOX_STATE_DIR` by writing the marker
  first. Any other directory is refused with exit 2 before anything in it is
  read or changed, so a `MOX_STATE_DIR` that names a home or another
  directory by mistake is left as it is; the refusal prints the command that
  writes the marker, for a directory that is a mox state. The default path
  is mox's whatever it holds. A `.mox-state` naming a format above `mox
  state 1` is refused as a newer mox's. See the top of commands.md.
- `mox uninstall` removes only the entries mox makes in the state
  directory, and lists every other entry as kept, "not made by mox",
  without following it; it used to remove every entry it did not know.
  `bin/`, `trash/` and `v2/` are removed only while they hold nothing but
  what mox puts there; one holding anything else is kept whole and listed
  with the first entry mox did not make. The marker goes last, once nothing
  but the lock files and the files a file browser leaves is left; while
  uninstall keeps any other entry, mox's or not, it keeps the marker.
- The package managers' scratch files -- a child's stdin, winget's export, a
  bootstrap's installer -- are staged in a directory of the call's own,
  0700, under the system's temp directory, removed when the call is done,
  rather than in `<state dir>/tmp/`. A command that only reads, `mox status`
  among them, no longer creates or marks the state directory when it reads
  the packages. uninstall lists a `<state dir>/tmp/` as kept, for you to
  delete.
- The setup scripts' `<state dir>/bin` is refreshed by replacing only the
  running `mox` there. When it holds anything else, mox removes nothing,
  keeps the directory off `PATH` for that run and warns; it used to remove
  every other entry.
- `mox snapshot` lists, and a bare `mox rollback` picks, a run that
  displaced only an empty directory, and it counts toward
  `MOX_SNAPSHOT_RETENTION`, so an older snapshot may be pruned one run
  sooner. The snapshot that was current before a pruning run is kept
  through it, so the listing can hold one more than
  `MOX_SNAPSHOT_RETENTION` until the next pruning run, and the snapshot a
  run makes under a clock that moved backwards is kept.
- A run refused for the lock says `lock held by <pid> (<command>); wait`:
  removing the file frees nothing, since the lock is the kernel's.
- A state a newer mox wrote is refused by every command that touches the
  state:
  `mox: state written by a newer mox (v<n>); upgrade mox to use <dir>`.
- A command that only reads the state (`status`, `diff`, `mox snapshot`,
  `export`, `doctor`) can now be refused, with exit 2, when `readers.lock`
  cannot be opened, naming the file and what to do.
- `mox diff` masks a secret in a live line wherever the line now sits:
  for a file it wrote a secret into, apply records the file's outline in
  its provenance -- each line as written, a line holding a secret, or a
  value the run resolved written there as a literal, by its shape, the
  text around the value. diff pairs the live file with the
  outline as a line diff pairs two files, a shape with a live line that
  starts with its first piece, ends with its last and holds the others in
  order, then a shape left with the first free live line that matches it,
  searched from where the entry before it pairs. A line paired with a
  shape is printed with the secret's place shown as
  `<mox:redacted-secret>`, and every value the current render of any
  managed file resolves is masked wherever it occurs, as written and
  JSON-escaped, TOML- or YAML-quoted, a line of a value of several lines
  from 8 bytes. Every live line of a file mox last wrote with a secret
  paired with nothing, a line the user added or edited, is printed as
  `<mox:redacted-line>`, so a value in it that no shape or resolved value
  finds (`#token=OLD` beside a new `token=mine`, with `OLD` rotated away)
  is not printed. A live file mox last wrote with a
  secret and whose provenance is missing or records no outline is masked by
  the current render's outline when that render reproduces what the last
  apply wrote, and is otherwise not shown; diff says so and that `mox apply`
  (or `mox apply --overwrite <path>` for a file with edits) records what it
  needs. Beside the outline, the file's record keeps a sha256 of the whole
  file as written, and a partially owned file's record one of its owned
  keys' canonical text when they hold a secret: someone holding the state
  and the rest of the file can test guesses of a short secret against it.
- An owned target whose record lost its canonical text is an `ERROR` in
  `status`, `diff`, `commit` and `apply`, naming the missing blob, or "no
  canonical blob recorded", and the remedy `mox apply --overwrite <path>`,
  which says that it writes the owned keys from the source again.
- Every structured layer, matching this machine or not, is parsed in its
  format and dialect before it composes, and every composed output after
  capture expansion. Some previously composed files may now report `ERROR`
  in `apply`, `status`, `diff` and `export`; each such file was producing
  output its format does not allow. The error names the layer and line (or
  the output line and its layers), with a hint. mox never prints a byte of
  a live file in a parse error, nor of an output a secret was resolved
  into: such an error gives the location and fixed text, and a duplicate
  key reads `duplicate key <redacted>`. A layer that is no document of its
  format on its own is checked through the output instead: an include
  fragment, a non-JSON layer holding a capture or a region, and a JSONC
  layer holding a `// mox:` line other than its head directives (a region,
  a loop, or a line directive such as `keep-empty`); a JSONC layer whose only
  `mox:` lines are head directives (`own`, `disown`, `check`, a leading
  `when`) is checked as a layer. Each file a generator produces is checked
  as an output in the format its path names, and one that does not parse is
  that file's `ERROR`, not written, while its generator's other files are.
  An output is checked only where
  machine state is at hand (it is the output for this machine), an empty
  partial render ("mox owns nothing here") is exempt, and so is an output
  composed where secrets are not resolved that still holds a
  `<SECRET:...>` placeholder.
- A `.json` target is strict JSON: a comment or trailing comma in any of its
  layers, or in a partial target's live file, is an `ERROR`, and a `// mox:`
  comment is refused naming the attributes key or overlay that replaces it.
  Move such directives into `.mox/attributes.toml`, or set `format =
  "jsonc"` for a program that reads comments. An empty JSON base is refused;
  write `{}`.
- Duplicate JSON keys are refused where mox merges layers or expands a key
  capture, since the merged result would depend on which layer the parser
  read last.
- Captures in the JSON family expand per string token and are escaped for
  JSON, so a `"` or `\` in a resolved value no longer breaks the output. A
  quoted single `<data.FILE.KEY>` capture of a number or bool used to give a
  string and now gives the typed value; store a TOML string to keep a
  string. A typed integer is written exactly; a typed float is written as
  JavaScript writes a number: shortest round-trip digits, decimal notation
  for 1e-7 <= |x| < 1e21 and exponent notation otherwise (`1e+300`). A TOML
  `inf` or `nan`, which JSON cannot hold, is a compose error naming the
  capture. Text interpolation renders every value as before. Captures
  inside JSONC comments are no longer expanded. A generator's JSON-family
  files expand their captures the same way, and since a generator source is
  a template, a capture outside a string there emits its value as typed
  JSON, and a string that is one loop-row capture is typed as a data
  capture is (`v = 1` gives `1`, `v = "1"` gives `"1"`); a string row value
  is expanded first, so a machine fact or a secret it holds resolves. A
  duplicate key a generator's template spells is passed as written; one a
  key capture made is refused.
- A repeated key in a YAML mapping, which YAML forbids, is refused in any
  layer or output, as TOML's already is.
- A generic INI file may hold a bare key everywhere mox reads it.
- `mox remove` keeps the live file on every machine: it leaves a tombstone,
  `released = true`, in `.mox/attributes.toml`, and a removed generator's
  produced files stay too. `--purge` deletes the live file (or the produced
  files) here and leaves no tombstone, so other machines remove their
  unedited copies. A private-only file can be removed, forgotten here with
  no tombstone.
- A tombstone matches a generator by its recorded live path, case-folded on
  macOS and Windows, and one that matches nothing mox manages here is a
  warning in `status` and `apply`. mox now records each generator by its
  live path.
- `mox mv` moves no state: the next apply on every machine removes the old
  live file (or reports it as drift, or leaves an old partially owned file in
  place), instead of leaving it orphaned. A move whose attributes entry the
  new name cannot hold is refused, as are `mv` and `remove` of a file the
  private layer still varies with overlays or regions.
- `mox add` checks the file it captures in the file's own format and warns,
  with its location in fixed text, when it does not parse (a repeated YAML
  or TOML key included).
- `mox add` of a `.json` file holding comments records `format = "jsonc"`;
  `add --own`/`--disown`/`--gate` of a strict-JSON file writes the
  declaration into `.mox/attributes.toml` and the owned content as plain
  JSON. `mox commit` writes a strict-JSON source back strictly.
- An `.mox/attributes.toml` entry that breaks the schema is that file's
  `ERROR` instead of stopping every command (one with no source, such as a
  mistyped tombstone, is reported at its path and stops the stale sweep),
  and a command that would rewrite an attributes file holding a comment is
  refused before it changes anything.
- A private base at a path the repo manages is refused naming both (it was
  silently dropped), as is a private overlay defining content under a path
  the repo disowns.
- apply never removes a path below a symlinked directory (one on disk, or
  one the tree plants as a symlink): a stale file, a generator's dropped
  file, a file that composes to nothing and an exact directory's entries
  there are left in place and forgotten, `remove --purge` of one is
  refused, and `rollback` names an entry it cannot restore through a
  symlink instead of failing with `NotDir`. A removal that fails (a
  permission error) fails that one file, and the run goes on to its summary.
- A target that changes kind drops the records of its old kind, and a
  symlink mox planted is replaced by a regular file before the target is
  written as a file, so the file the old link pointed at is never written.
  `status`, `diff` and `apply --dry-run` show that replacement as the write
  apply makes; a planted link below a symlinked directory is that file's
  `ERROR` instead, and nothing is removed.
- `rollback` replaces a symlink mox planted at a live path, as before, but
  refuses one it did not plant, or a symlink where the snapshot has a
  directory, naming the snapshot copy left in place and exiting 1, instead
  of destroying the user's link with no copy kept. A restored link that the
  snapshot notes mox planted is drift until applied again (only `apply
  --overwrite` replaces it, never writing through it), and any other
  restored link is left with no record. What rollback replaces is kept
  first in a snapshot of its own, which `rollback` with no id never picks.
- A path named to `apply` or `commit` that another generator now produces
  is never taken for the file of a generator that left the tree: `commit`
  routes it to the generator that produces it, and `apply` refuses it as
  not managed, naming that generator. A `.moxignore`-matched file of a gone
  generator is left alone when named, as the sweep leaves it.
- An attributes file that is not valid TOML or cannot be read, the repo's or
  the private layer's, stops every command that reads attributes (add,
  apply, commit, diff, doctor, edit, export, facts, mv, remove and status)
  with exit 2, naming the file; rollback warns and still restores whole
  files.
- Nothing is swept -- stale files, or an orphaned generator's leaves -- in a
  run where any file failed to compose or write or carried a head error.
- Once an apply has found the private layer holding a source, mox expects
  it for that repo and HOME: while it is absent, not a directory, or holding
  no source (junk such as `.DS_Store` and iCloud placeholders does not
  count), `apply`, `status`, `diff`, `commit`, `export`, `mv` and `remove`
  exit 2 before writing or removing anything, rollback restores whole files
  only, and doctor reports it. `mox private retire` stops expecting it. A
  private layer that is a symlink to a directory is followed instead of
  failing with `NotDir`.
- An attributes entry that names neither a managed file nor a generated one
  is a warning in `status` and `apply`.
- An iCloud placeholder for a file not downloaded (`.name.icloud`) is junk,
  never a source.
- A record whose live path is now a directory is forgotten once, with a
  note, instead of failing every run.
- A capture's value is written the way the context it sits in reads it
  back: escaped inside a TOML, YAML, INI or gitconfig quoted string, a
  shell, fish or PowerShell quote or heredoc, and a YAML block scalar
  indented to its block; written as it is where the context takes any
  text. Each layer of a TOML, YAML or INI merge has its captures expanded
  this way before the merge reads it, so a bare capture in a merged layer
  works, and the merged output is written in the emitter's style (a TOML
  key bare where it can be, `darwin`; a YAML string quoted wherever a YAML
  1.1 reader in common use would read it as another type, `"yes"`,
  `"0123"`). A layer that does not parse once its captures are written is
  reported at its own line.
- A value that cannot be written where its capture sits without changing
  what the file means is refused, naming the capture, its line, the
  context and the remedy: a line break in a single-line string, a quote an
  unquoted INI value cannot hold, or a YAML plain scalar that, with the
  text around the capture, would not read back as a string (`yes`, `0123`,
  `1st`, an empty value). `mox commit` offers an edited fact only when
  compose could write it back where it sits.
- The `# mox: secret` directive writes its lines only where a line starts
  outside every string, heredoc, block scalar and bracket; anywhere else
  the file is refused naming the directive.

### Upgrading
- A value that 0.12.4 wrote as it is can now be refused where it would
  change what the file means (see Changed); quote the capture in the
  source, as each refusal says. Merged TOML and YAML output, and any value
  now escaped for its context, differs byte for byte from 0.12.4's.
- In a JSON-family generator template, a capture outside a string with a
  default emits the default as a JSON string: `{"n": <id.nm | default
  "null">}` gave `{"n": null}` in 0.12.4 and gives `{"n": "null"}` now. A
  default literal is a string; to emit another JSON type, give the row the
  value itself (`nm = 1`, `nm = true`). A leaf that then does not parse says
  so in its error.
- The private layer is first expected by the first apply that finds it
  holding a source. Before that, a missing private layer behaves as in
  0.12.4: the files only it provided are removed as sources that left the
  tree.
- A machine on an older mox rejects an attributes file carrying the new keys
  (`format`, the directive keys, `released`), and `mox remove` now writes
  one. Upgrade every machine before committing them.
- This release keeps its state in `<state dir>/v2/` and reads nothing of
  0.12.4's stores (`applied/`, `applied-content/`, `applied-owned/`,
  `applied-symlink/`, `provenance/`, `generated/`, `snapshots/`, `tmp/`).
  The first apply after upgrading meets every file for the first time: a
  live file that already holds what it composes is adopted, and any other
  is drift, resolved with `mox apply --overwrite <path>` or `mox commit
  <path>`. Snapshots taken by 0.12.4 cannot be rolled back to, and a file
  whose source left the tree before the upgrade is not swept; delete it by
  hand.
- Delete 0.12.4's stores, while no mox runs on this machine. Its snapshots
  can hold a secret in clear, and this release never reads, moves or deletes
  them; at the default state path it leaves them in place, and `mox
  uninstall` lists them as not made by mox. A `MOX_STATE_DIR` 0.12.4 used is
  refused as not a state directory, since 0.12.4 wrote no marker: delete its
  stores, then write the marker with the command the refusal prints. On
  macOS and Linux, with `S` the state directory (`$MOX_STATE_DIR`, default
  `$XDG_STATE_HOME/mox`, `~/.local/state/mox` when that is unset):

  ```sh
  cd "$S" && rm -rf applied applied-content applied-owned applied-symlink provenance generated snapshots tmp mox.lock
  ```

  On Windows, in PowerShell, with `$S` the state directory
  (`$env:MOX_STATE_DIR`, default `$env:XDG_STATE_HOME\mox`,
  `$env:LOCALAPPDATA\mox` when that is unset):

  ```powershell
  'applied','applied-content','applied-owned','applied-symlink','provenance','generated','snapshots','tmp','mox.lock' | ForEach-Object { Remove-Item -LiteralPath (Join-Path $S $_) -Recurse -Force -ErrorAction SilentlyContinue }
  ```

- Do not run 0.12.4 beside this release on one state directory: the two
  share no lock. 0.12.4's `mox uninstall` deletes `v2/`, and with it this
  release's history.

### Fixed
- A snapshot keeps no secret mox wrote through a secret reference, and names
  what it leaves out. A file mox wrote no secret into is kept byte for byte.
  A copy of a file mox wrote a secret into keeps each line mox wrote with no
  secret as it is, each secret line it can still find, moved or not, with
  the secret replaced by `<mox:redacted-secret>`, and every line the user
  added or edited as `<mox:redacted-line>`, since such a line may hold a
  value mox wrote that it cannot find; the first partial apply of a file mox
  managed whole with a secret keeps that whole file's masked copy, and a
  partially owned file's copy is masked at its owned secret paths as before.
  When a copy leaves something out, the run names the file and the counts
  ("`<path>`: not kept in the snapshot, since each may hold a secret mox
  wrote: N line(s) and the value in M secret slot(s); ..."), including
  whether rollback can fill them from what the run leaves, and `apply
  --dry-run` says so first ("would not keep") for a file apply overwrites.
  Rollback fills a copy's secrets from the file it replaces when that file
  is the one mox last wrote and holds the same secret lines, and refuses it
  otherwise, naming the copy and why. A snapshot used to mask only the lines
  at the places the last apply wrote secrets to, so a secret line the user
  had moved, or a copy of the value elsewhere in the file, was kept in
  clear; `mox remove --purge` and a directory's files kept the secrets in
  clear.
- `mox commit` routes no live line of a file mox wrote a secret into
  unless the line is one mox wrote that holds no secret: an edited or
  added line, which may hold a value no resolved secret finds, makes its
  hunk manual, by `--dry-run`, `--yes` and the prompt alike, and the prompt
  shows it as `<mox:redacted-line>`. Every line a hunk prints has every
  value the run resolved masked. A line holding the resolved value beside
  the secret line (`old=<value>`) used to be printed and, once accepted,
  written into the source. This also leaves a loop row edited in such a
  file to be kept by hand.
- `mox commit` routes no live line, in any file, in which it would mask a
  value the run resolved, at any length, nor a structured key whose path
  or live value holds one: the hunk or key is manual ("may hold a secret:
  a line holding the value of <secret:URI>", naming the references, never
  the value), and the line is shown as `<mox:redacted-line>`. Before
  routing, commit renders every managed file once for the secrets it
  resolves. A secret pasted into a file mox wrote no secret into used to be
  routed into its source, and printed when no file commit composed had
  resolved it.
- `mox add` refuses a file mox wrote a secret into and stopped managing
  while it may still hold that secret, naming its lines by number and
  adding nothing; `--cleartext-secrets` adds it as it is. `mox remove`, a
  tombstone and a source that left the tree keep the record of that secret
  for this, and a provenance that cannot be read counts as one naming a
  secret. A removed file holding a secret mox wrote used to be added into
  the repo, value and all.
- `mox remove --purge` removes a FIFO or device at the path without
  opening it; the run used to wait on it forever.
- A value of several lines resolved into a TOML, YAML, INI or gitconfig
  file marks every line it fills as a secret line; only its first line was
  marked, and each later line's mark was shifted onto the lines after it.
- A relative `MOX_STATE_DIR` is resolved against the current directory once,
  at startup, so the commands it prints work from anywhere. It is joined to
  the current directory as the system resolves it, keeping a `..`, which
  steps out of whatever a symlink before it names. A relative `MOX_REPO` is
  resolved the same way, so every step of a run, and the scripts it runs,
  name the repo by one absolute path. On Windows, a `MOX_STATE_DIR` or
  `MOX_REPO` relative to a drive's current directory (`C:x`) or to the
  current drive's root (`\x`) is refused, asking for an absolute path.
- A `MOX_STATE_DIR` spelled with `.` segments or ending in `..`
  (`/x/state/.`, `/x/state/..`) names the directory it resolves to: mox
  drops the `.` segments and replaces a final `..` with the real path it
  names, refusing one that does not exist.
- A secret in a generator's `into` path -- a `<secret:...>` capture, or a row
  field holding one -- is a compose error naming the capture's column, never
  a file name holding the secret.
- Rollback no longer writes `<mox:redacted-secret>` into a live file: a
  copy's secrets are filled from the file it replaces or the entry is
  refused, naming the copy, and the run exits 1.
- apply's summary counts a generator's dropped files, an orphaned
  generator's files and an exact directory's removed entries in
  "removed"; it reported "0 removed" for a run that removed only those.
- An attributes file that is not valid TOML is reported with its line,
  column and reason.

## [0.12.4] - 2026-10-11

### Fixed
- `mox status` reported a brew formula installed through a tap alias as
  clean after the alias moved on to another formula, though `brew upgrade`
  and `brew reinstall` then follow the alias to that formula -- or, when
  its tap is not trusted for it, fail for every package on the machine.
  Such a row is now `ASTRAY`, naming the alias, the formula it names now,
  and the repair: `brew uninstall --formula --ignore-dependencies <name> &&
  brew install --formula <name>`, carrying the `--HEAD` and build options
  the receipt records, or, for a formula brew has disabled and will not
  install again, declaring the alias's new target in its place. `--json`
  gives it `state: "astray"` with `why` and `fix`, and `--porcelain` a
  `package_astray` record. `mox apply` names it on stderr and exits 1
  without touching it: the repair uninstalls, which mox never does. A
  formula renamed since it was installed is not astray; one installed
  through an alias that names nothing brew can load, which fails every
  `brew upgrade` and `brew outdated` too, is. An installed row that cannot
  be judged is `UNCHECKED` on its own, and a brew that cannot say where it
  keeps its kegs and taps leaves the whole backend `UNCHECKED` (`state:
  "unchecked"`, `package_unchecked`); status counts either rather than read
  it as a machine with nothing astray.
- `mox apply` could finish reporting success with a declared keg-only
  formula left `MISSING`: installing another formula upgrades it as a
  dependency, and Homebrew records the upgraded keg as no longer installed
  on request. Each backend that installed is now asked again afterwards,
  and a row it held before the installs and no longer holds is marked
  again in the same run (`restoring`).
- The message for a formula marked on request said `brew install` would do
  nothing for it; `brew install` marks it too, but upgrades an outdated
  one first, which is why mox marks it instead.

## [0.12.3] - 2026-10-08

### Added
- `mox apply` names an install, a manager's installer, or a setup script
  that has printed nothing for five minutes, on stderr and again every five
  minutes it stays quiet (`mox apply: brew: logi-options+ has printed
  nothing for 5m; it may be waiting for an answer on the terminal (Ctrl-C
  stops the run)`). Nothing is ended for it; `MOX_INSTALL_TIMEOUT_MS` stays
  the one bound that kills. Where mox's stdout and stderr cannot be watched
  for output (`/dev/null`, Windows), the line says how long the call has
  been running instead.
- Before the first package install, `mox apply` measures the volumes the
  installs write to -- brew's prefix, and `/private/tmp` on a Mac when a cask
  is to be installed -- and warns, naming the free space, about one with
  less than 10 GiB free. The installs go ahead.
- `mox facts` and `mox facts --report` list the facts `data/facts.toml`
  derives, each with its value and the env override or candidate that bound
  it, and mark the unbound ones with what was looked for. Bare `mox facts`
  writes them as `#` comment lines after the `name = "value"` lines.

### Fixed
- Installing several brew casks that need administrator access (a `pkg`, or
  an installer run under sudo, such as karabiner-elements and logi-options+)
  no longer asks for the password once per cask. Homebrew clears sudo's
  cached credential in each brew process that first needs it, so those casks
  now install together in one `brew install --cask`, before the formulae,
  after a line saying the password may be asked once more when their
  downloads are done. When that run fails, each cask it left uninstalled is
  named. A cask that elevates only from a Ruby `preflight`/`postflight`
  block, which `brew info` does not show, still installs on its own.
- An install now reads the terminal on stdin when mox's stdin is one it
  holds; it was given a closed stdin, so a manager or an installer that
  asked a question read end-of-file. Every brew command runs with
  `HOMEBREW_NO_ASK=1`, so Homebrew's ask mode (on by default in 7.0) does
  not stop an install at `Do you want to proceed with the installation?`.
- Ctrl-C during a brew install ends `mox apply`. brew exits 130 when
  interrupted rather than dying of the signal, and mox went on to the next
  install. Any install, installer or setup script that held the terminal and
  exits 130 is now taken as the user's Ctrl-C and stops the apply. The last
  line names what was running -- the one package, the batch of casks, the
  installer, or the setup script -- rather than every row still to come.
- A hangup of the terminal during an install or a setup script (an ssh
  session closing) ends `mox apply` the way Ctrl-C does. The kernel sends
  SIGHUP to the group holding the terminal, which is the child's, and mox
  went on with the next install with nobody there to answer it.
- A second `mox apply` from a shell whose PATH lacks Homebrew's bin
  directory no longer runs the Homebrew installer again: brew is looked for
  in the prefixes its installer uses before it is called absent, and the one
  found there is used.
- An install or a setup script that reads the terminal the moment it starts
  is no longer stopped for it. mox handed it the terminal only after it had
  started, so such a read stopped it on SIGTTIN, and mox took that for
  Ctrl-Z and suspended itself; it is now launched already holding the
  terminal.
- `mox init --clone` on a Mac without the Xcode Command Line Tools no longer
  fails at the clone: it installs them first through `softwareupdate`, with
  `sudo` asking for the administrator password on the terminal. Without a
  terminal it stops before the clone and says to run `xcode-select --install`.
- A failed `git clone` names git's exit code and prints git's own error
  instead of `CloneFailed`.
- Bootstrapping Homebrew on macOS no longer stops at "Need sudo access":
  `mox apply` runs `sudo -v` on the terminal before the installer and keeps
  the credential fresh until the package installs finish. A refused `sudo -v`
  fails the bootstrap by name; without a terminal, an installer that fails
  says it needs administrator access.

## [0.12.2] - 2026-10-07

### Fixed
- A setup script's `mox trigger` checks count only once the script exits 0.
  A check recorded its hash, key or timestamp as it ran, so a script that
  failed after its `mox trigger hash ... || exit 0` line was skipped by every
  later apply until its inputs changed, and its work was never retried.
  Under `mox apply` the records now wait in the run's pending file
  (`$MOX_TRIGGER_PENDING`) and are dropped when the script fails, times out
  or is killed, so the next apply runs it again.

## [0.12.1] - 2026-10-07

### Fixed
- The facts interview finds the facts a `data/packages/` row's `when`
  compares. A fact only a manifest names is asked, and a manifest's values
  join the choices a prompt lists, where `profile` used to offer only the
  values `src/` compared.
- An interview prompt with no default ends `; Enter skips`, so a lone
  choice no longer reads as a default, and a skipped fact is announced with
  the `mox facts ask <name>` that answers it later.

## [0.12.0] - 2026-10-02

### Added
- Packages. A `data/packages/*.toml` manifest of `[[packages]]` rows (core
  keys `name`, `backend`, `when`; every other key belongs to the backend,
  which refuses an unknown one naming the file and row), `[[blacklist]]`
  rows for what is installed but never to be offered, and `[[bootstrap]]`
  rows naming a manager's installer by URL and sha256. Files union across the
  repo and private layers with per-basename shadowing, and a file-level
  `when` gates every `[[packages]]` and `[[bootstrap]]` row in the file,
  narrowed by a row's own; a `[[blacklist]]` row holds on every machine, so
  it takes no gate and may not sit in a gated file. Seven
  backends ship:
  brew (formulae and casks as distinct namespaces; a tap-qualified name is
  the tap and the decision to trust that one formula or cask, never the
  whole tap), apt, dnf, pacman, zypper (no explicitly-installed query, so mox
  keeps a ledger and intersects it with what rpm reports present), scoop and
  winget. A backend whose query answers something other than "what did the
  user ask for" says so as a note under itself, in whichever direction:
  brew has no explicit-install query for casks and `winget export` reports
  only what a source supplied, while `scoop export` is every app directory
  and `winget export` also carries every installed package a source can
  correlate.
- Any other manager is a plugin: an executable at `scripts/backends/<name>`
  speaking seven verbs (`available`, `id`, `list`, `install`, `declare`,
  `bootstrap`, `limitation`) on the same contract as a shipped backend. `id`
  is both validation and identity; a `declare` answer is handed back to `id`
  and refused unless it round-trips, against the same shape the manifest
  enforces, so a row `declare` writes is a row the next command reads back;
  exit 64 names an optional verb the plugin lacks, and `available` has none;
  a plugin named like a shipped backend overrides it and `status` says so.
  Ids are opaque, calls are time-bounded, and an id that is empty, exceeds
  256 bytes, or carries whitespace, a control byte or a byte that is not
  UTF-8 is refused as a lost line separator. A `limitation` line is capped at
  200 bytes and may carry no control byte. Plugins are handed
  `MOX_PACKAGES_DEPTH`, and a mox reached from inside one discovers no
  plugin and says so, so a plugin that calls mox cannot multiply itself. A
  backend name never begins with a dot, so nothing in `scripts/backends/`
  that does is one: an empty directory can be kept in git and shell plugins
  can carry the eol rule that keeps them LF-clean on Windows. What git and an
  editor keep there passes without remark; any other dotfile is ignored and
  said as a note, since that is also how a backend ends up hidden by
  accident. A directory named like a plugin says what it is rather than that
  no such backend exists.
- `status` reports each backend's MISSING and UNTRACKED packages, `apply`
  installs the missing, and `commit` offers each untracked package to add,
  blacklist or skip. Nothing ever uninstalls. A repo without
  `data/packages/` queries no manager and reports nothing; one with the
  directory and no file yet is in use and reports everything installed as
  untracked, ready for a first file to record it in. `--skip-scripts` and a
  path-scoped `apply`, `commit` or `status` reach no package.
- `apply` installs a declared manager that is absent from its verified
  installer and then uses it in the same run -- brew and scoop by the path it
  landed at, a plugin by the bin dir it reports -- after the pre stage and its
  re-capture. `--dry-run` plans as though that had happened, and counts a
  plan's own failures as the real run counts its own.
- `commit` appends a package row the moment it is chosen and never edits one;
  `q` ends the run before the file pass, saying how many rows were already
  recorded. The append holds an exclusive lock on the manifest file's
  directory across its read and its rewrite, so two runs that share a repo but
  have a state directory each -- `mox commit` beside `sudo mox commit` --
  cannot both read the file before either writes it and drop a row. Windows
  locks no directory, and there the state lock is what stands between them. A
  row appended to a manifest the user created and left empty begins where a
  row appended to a manifest that never existed begins: the newline that
  separates a block from what precedes it is dropped when nothing does.
- `status` reports the rows of an absent manager that has a bootstrap row as
  missing and notes that apply will bootstrap it; a manager whose `--version`
  fails is reported `BROKEN` and counted in the exit code, as is one that
  answered its probe and then failed a query -- one manager that cannot answer
  is that manager's row, beside every other manager's results, never a refusal
  of the whole pass. A `BROKEN` row says what was asked and why it could not
  answer; the `package_broken` porcelain record carries backend, exit code and
  that reason, and the JSON entry is `{backend, state, exit, probe, why?}`.
- A package pass that produced nothing at all -- a manifest that would not
  load or validate, or a plugin set that could not be discovered -- is a
  record of its own on stdout and in both machine formats (`ERROR     the
  package pass was refused; the reason is the mox status: packages: line`,
  `{"state":"refused"}` and `package_refused`), so a refusal is never read as
  a clean machine.
- Every captured manager call is bounded by the setup-script timeout: the
  bound covers reading its output and waiting for it, and a kill is reported
  as a timeout naming the backend. A streamed install is not bounded unless
  `MOX_INSTALL_TIMEOUT_MS` is set. `mox --help` names
  `MOX_SCRIPT_TIMEOUT_MS`, `MOX_INSTALL_TIMEOUT_MS` and
  `MOX_PACKAGES_DEPTH`. Under `--json` and `--porcelain`, plugin notes go to
  stderr and stdout stays machine-pure.
- Every child leads its own process group, and a streamed one is handed the
  terminal for its run, so `sudo` can prompt and Ctrl-C reaches the manager
  (and ends mox with it); at a bound the child's whole group is interrupted
  and then killed, so no manager outlives the run that started it (Windows has
  neither groups nor job control, so there the direct process is terminated at
  once). A Ctrl-C during a query kills the query's group before mox dies of
  the interrupt; a Ctrl-Z during an install suspends the job and hands the
  terminal back, so the shell can resume it.
- A call a signal ended says which signal ended it, rather than reporting an
  exit of 255 that a manager refusing a row with a printed reason would also
  report -- a manager the out-of-memory killer took said nothing at all. A
  child killed from outside takes whatever it left running with it, as one
  killed at its bound does, so a manager that outlived the shell in front of
  it keeps no database lock with nothing to explain it. A captured call asks
  after its child on a schedule rather than only when a read comes back empty:
  anything the child left running holds the pipe the answer is read from, so a
  straggler writing even once a step could keep the loop from noticing the
  child had exited and turn an answer already in hand into a timeout. A run a
  signal ends names the batch it was installing, in one write from the handler
  itself, so an interrupted install says more than that it began.
- A read that a refusal rests on says when it came back empty. Three reads of
  what the repositories hold answered nothing on failure: two left the machine
  an upgrade would produce looking like the machine as it stands, so a row was
  judged against a version the upgrade replaces, and the third never asked
  whether it had an answer at all, so a failed read found no package
  conflicting with anything and sent every row to the install, which is the
  outcome that read exists to prevent. Each says so now, in pacman's own
  words, as the four reads beside them already did. A baseline read that
  cannot run at all is no reason to install nothing: where rpm is missing the
  batch goes ahead without a baseline and says so, and a read killed at its
  bound still stops the install and says that too. A listing drops a line that
  is not a package name wherever that line could be read back as one, the dnf
  listing a `status` reports from included.
- A manifest refuses a `name` its manager would read as an operation rather
  than a package. Each manager has its own class, because each has its own
  grammar. apt, dnf, pacman and zypper take a name beginning with a letter or
  a digit and carrying only `[A-Za-z0-9._+-]`, never ending in `-`, which all
  four read as a request to REMOVE that package; a trailing `+` stays legal,
  since `g++` is a package, and an apt name may carry one `:<arch>` qualifier,
  which is the one name apt itself reports with a colon in it.
- brew takes a formula or cask, `@` included for `openssl@3`, or a
  tap-qualified `owner/tap/name`, so a row cannot be an option (`brew install
  --help` exits 0 having installed nothing, which would count as installed and
  reinstall forever), a local Ruby file or a URL. scoop takes one token, so a
  row cannot be a manifest path, a URL, a bucket-qualified name or a pinned
  version that scoop then reports under its bare name; winget's identifiers
  are the publisher's own strings, so its rule refuses what would make one a
  path, a URL, a pattern or an option rather than narrowing what an identifier
  may hold.
- A row naming a capability rather than a package (`pkgconfig(...)`), a
  version relation, or an architecture suffix is refused for the same reason:
  it installs under one name and is read back under another, so it would be
  reported missing and reinstalled forever. The field values an adapter
  splices into its manager's argv -- scoop's `bucket`, winget's `source` --
  are held to the same class as a name, and winget's `override`, which exists
  to carry an installer's own command line, is held to what an argv can carry
  intact. `mox commit` puts a row it is about to write through that same
  check, so no manager's answer can produce a file a later command refuses.
- Whether a manager HAS a package of that name is asked of the manager itself
  before an install -- apt against `apt-cache --generate pkgnames`, narrowed
  to the native architecture and to repository packages so a bare row can only
  mean the package apt-mark would report bare, or against `apt-cache madison`
  for a name carrying an architecture, dnf against `dnf repoquery`, pacman
  against `pacman -Sg`, brew against `brew info --json=v2` -- so a name apt
  would read as a regular expression, a name apt has only for a foreign
  architecture, a name apt has as a virtual name rather than a package, a name
  that is only an rpm capability, a pacman group, a brew alias, and an apt row
  carrying the machine's own architecture or apt's `:native`, `:all` or `:any`
  are each refused with the name to declare instead, having installed nothing.
- The repositories are not apt's whole answer: `dpkg-query` says which
  architecture an already-installed package is under, so a bare row whose
  package came from a `.deb` and is native (or `all`) is kept -- apt-get marks
  it manual and the row converges -- while one whose package is installed only
  for a foreign architecture is refused with the qualified spelling. apt is
  asked two more questions, because a held package and a pinned one each make
  `apt-get install` install nothing at all: `apt-mark showhold` and
  `apt-cache policy` name the row to refuse, and a hold is never overridden.
- brew is asked once per kind, formulae and casks being separate namespaces
  that share names, and about tap-qualified rows as well, since brew reports a
  `homebrew/core` formula bare; a batch brew answers for none of is asked
  again one name at a time, so one name brew cannot resolve does not turn the
  check off for the rest. A name a manager merely cannot find is not refused
  where absence is no evidence: pacman's database is whatever the machine last
  synced, and the install syncs it. pacman's "this is no group" answer IS
  acted on, so it is asked of a database every repository in `pacman-conf
  --repo-list` answered for, and mox syncs first when one of them did not.
- A refused row is its own failure: the rows beside it are installed, since
  one bad row in a manifest must not keep every other package off the machine.
  `mox apply --dry-run` runs none of those checks -- they refresh an index and
  elevate, which a dry run may not do -- and says, beside the rows it would
  install, which manager list it left them unchecked against. A brew mark that
  fails is that row's own failure too, as it already was for every other
  manager, so the count of what landed stays true and a run that only marked
  says so rather than claiming it reached the installer.
- A manifest also refuses an unknown top-level key, a `name` that is blank
  or carries whitespace, a control byte or a byte that is not UTF-8 or runs
  past 256 bytes -- one rule with the shape an id must have, so a row an
  adapter writes is a row the loader reads back -- a file-level `backend`
  naming no adapter, a byte order mark, a second `[[bootstrap]]` row for one
  backend, and two rows naming one package under the same gate, and a zypper
  row naming a pattern, patch, product, source package or application rather
  than a package, which `rpm` could never report back. `doctor` notes a file
  in the private layer's `data/` that is not a data source, since nothing
  applies it.
- `zig build test-backends` checks the brew adapter against the real brew,
  differentially; `tests/linux_backends_test.sh` runs apt, dnf, zypper and
  pacman through a full install round trip in containers;
  `tests/windows_backends_test.ps1` probes scoop and winget read-only where
  present and, on a runner without scoop, bootstraps it from the pinned
  installer and installs one app; the Linux suite also bootstraps Homebrew
  in a Debian container. All three run nightly or on demand, and the Windows
  one runs on every push too: a schedule fires only from the default branch,
  so the branch that changes those adapters was the one branch it never ran
  on. A manager the runner does not supply is a skip and fails the gate,
  except winget, which no runner image provisions and mox declares no
  installer for: a winget that will not answer `winget --version` under a
  bound is reported n/a and fails nothing, while one that answers is gated
  like any other.

### Changed
- BREAKING: `status --json` emits `{"files":[...],"packages":[...]}` rather
  than an array, and `--porcelain` adds `package_missing` and
  `package_untracked` records of three fields; field count now varies by the
  leading kind. Package drift counts toward the exit code as file drift does.
- `status` and `commit` execute repo code they did not before: a backend
  plugin's `available`, `list`, `id`, `limitation` and (for `commit`)
  `declare`; each plugin is named by path in the report first.
- A bad `MOX_SCRIPT_TIMEOUT_MS` value warns as `mox: ...` rather than
  `mox apply: ...`, since every command now reads it. Diagnostics hold
  1 KiB instead of 200 bytes and end a message that still does not fit with
  `...` instead of cutting it silently.
- `mox commit` skips a manifest file whose own `when` excludes this machine
  when it looks for somewhere to record a package row: a row appended there
  would never be desired on the machine that recorded it. A blacklist row
  goes to an ungated file, and commit says so rather than writing one the
  next command would refuse. A diagnostic that names two files says which
  layer a private file is in, and one about a row names that row's place in
  its array.
- A setup script and a `check` hook each lead their own process group, so a
  bound reaches what the script started rather than the script alone: an
  orphan holding mox's stdout would keep a `mox apply | ...` pipeline open
  long after the run. A setup script is handed the terminal for its run, the
  way a streamed install is, so a `sudo` in a pre-script can prompt, Ctrl-C
  goes to the script, and Ctrl-Z suspends it; one that stops waiting for a
  terminal the run does not have (`mox apply &`, a CI job) is ended and
  named rather than waited out to the bound. Every child mox waits on itself
  is waited on the same way, so a captured query or a `check` hook that stops
  -- anything reaching for `sudo` from a background process group -- is ended
  at once instead of sitting out its bound, or forever where the bound is
  disabled -- a captured child is read from rather than waited on, so it is
  asked what it is doing between reads. mox answers SIGQUIT as it answers
  SIGINT, SIGTERM and SIGHUP: Ctrl-backslash takes the child's group with it
  rather than leaving it running.
- The report a run closes with leads with the count the exit code is made of,
  so the line and the code cannot disagree, and then names what needs
  attention, by label, before what does not; the package section closes the
  same way. The count a `status` leads with is the files, and the packages add
  their own. A row whose manager this machine cannot use contributes nothing
  to any of them, gated rows included, which the help had promised in wider
  terms than it could keep.
- `mox upgrade`'s help no longer names a specific repository: it fetches from
  the release the running build was built to look for.
- A plugin gets the setup-script environment, every fact as `MOX_FACT_*`
  included, and never the fact contract that goes with it: its text is not
  scanned, no fact is asked for on its behalf, and no run is blocked for one
  it lacks. A plugin is any executable, a compiled one included, so there is
  no text mox may rely on having, and a check that held only for the plugins
  written in a scripting language would read as coverage while skipping the
  rest. A plugin that requires a fact tests for it in `available` and exits 1,
  saying why on stderr or through `limitation` -- it is the one judge of
  whether it is usable on a machine. Said in the guide, which promised the
  environment and left the rest to be inferred.
- `commit` refuses a structured edit that changes anything outside the key
  it writes: an edit to a YAML value that anchors aliases elsewhere fails.
- `commit` leaves manual an edit that adds new `<...>` text to a string
  field carried by a bare capture.
- `commit` leaves a row edit manual when the loop's rows up to the edited one
  differ from the last apply (a row changed, added or dropped, the template
  changed, the data source shadowed by the private layer) or the edited
  row's text repeats in the loop; a row committed beside a held hunk is
  manual until the file is re-applied.
- In a file with a loop or with lines from more than one source, `commit`
  routes only changes every shortest line diff agrees on: a change touching
  a line shaped like a loop row is held unless it replaces one row line with
  one line, other non-row changes in that file are held with it, a change
  that could move a line between the private layer and the repo holds every
  non-row change, a row edit is manual when the row renders elsewhere in
  the file unchanged, and a file whose line counts multiply past 2^24 holds
  every change. Coupled renames are found in each routed region as merged,
  and a region mixing private-layer and repo lines is never offered for a
  split.
- `commit` refuses a key edit to a file merged from layers together with any
  line, row or fact edit to the same file (a `d` default rewrite included,
  hard links too), even on other lines, and two `d` default rewrites of one
  fact to different values, although each could land alone.
- A coupled rename is dropped when its old token is in a data row a routed
  row write renders from, or in a directive line or template of a loop or
  generator source whose row write was routed.
- A row edit writes only the fields whose value changed, each in its stored
  TOML type, keeping key, spacing and trailing comment, instead of rewriting
  every captured field as `key = "value"`.
- A unit owning an edit to a source restored because another unit failed,
  and a unit with an unrouted hunk, are not committed. Declined-only files,
  final-newline differences and every file `commit` skips with an edit
  exit 1.
- `commit` shows a live path as `~/...` in the messages that printed it
  absolute: failed verification, unrouted hunks, hunks left only in the
  live file, the notice before a narrowing prompt, a key no layer can hold,
  partially owned files, secret-bearing files and symlink target changes.
  Generator-leaf and symlink prompts name the path relative to home, as
  file prompts do.

### Fixed
- `commit` stops before any write when an absent target is beneath a regular
  file. Windows reported such a path as not found and Linux reported it as
  not a directory, so the check accepted it and the later write failed.
- Scoop bootstrap stages its installer with the `.ps1` extension required by
  `pwsh -File`. A nonzero Brew or Scoop installer exit is reported by exit
  code; an installer that succeeds without leaving the manager retains its
  separate diagnostic.
- `commit` applies an identical edit once. A fragment included twice in a
  file and edited the same way in both places produced two identical
  edits, both applied, so a deleted line took the next one with it and the
  file failed as "recomposed output still differs from live".
- No non-interactive `commit` adopts content mox never wrote. A
  first-contact line already needed a human, but under `--yes` a
  first-contact file merged from layers had each key routed unasked, one no
  layer matches on this machine had an overlay created for it, a generator
  leaf had its row written into the data source, and a symlink had its
  target kept into the source. Each is now `first contact, needs
  confirmation`, `--dry-run` says so instead of promising the write, and the
  run exits 1.
- `commit` no longer reports "the edited sources no longer compose" for a
  file it wrote nothing to. A file whose every change stayed manual or
  declined, and whose source composes to nothing on this machine, was
  reported as broken by the routing and had its sources restored; it is now
  reported as its changes remaining only in the live file.
- The section merge for a layered `.ini` file matches headers as the ini
  dialect reads them. It trimmed a section name, so `[ s ]` in an overlay
  replaced keys of `[s]` in the base, and it kept the case of a quoted part,
  so `[foo "bar"]` did not replace keys of `[foo "Bar"]`; commit read each
  pair the other way, so an edit to a key an overlay supplied could go to
  the wrong layer, and a capture in the overlay's value could go unseen.
  `[ s ]` and `[s]` now compose as two sections, and `[foo "bar"]` replaces
  keys of `[foo "Bar"]`.
- `commit` refuses an edit under a key, table or section of a file merged
  from layers whose name holds a capture, such as
  `[includeIf "gitdir:<machine.home>/work/"]`. Live holds the resolved name,
  which no source layer defines, so the edit was taken for a new key and
  written into the base under that name; it is now manual as named by an
  interpolation capture. A key the user adds beside such a key, which this
  machine's composed output did not have, is still taken for a new key.
- A key `commit` routes into a file merged from layers must recompose to its
  live value even when another change in that file stays manual or
  declined. Such a file was excused from matching live as a whole, so a key
  routed to the wrong place was never checked: a table or key named by a
  capture was written into the source under its resolved name, and the file
  was reported committed. Any routed key that does not recompose to its live
  value now restores the file's sources.
- `commit` refuses an edit that leaves the file unable to compose in any
  configuration that composed it before, including one the edit was allowed
  to change. The check for an allowed configuration stopped at whether it
  was allowed, so a coupled token update that made a source unparseable on
  other machines was committed.
- A coupled token update reaches a source gated off this machine. Such a
  source composes to nothing here, before the update as after, but that was
  taken for the update breaking it, and a sync counted as universal only if
  it changed every other configuration, including those the file does not
  exist in. The rename was refused, so a token never synced into a file
  gated to another machine.
- A file `commit` does not commit has a coupled token update to its own
  source undone with the rest. Only sources an edit was routed into were
  saved to be restored, so a token synced into an edited file stayed
  written when that file was then refused, even when it left the source
  composing to nothing.
- `commit` finds every capture compose could expand in a value of a file
  merged from layers, including one inside a literal `<...>`. A value such
  as `Me <<machine.email>>` was taken for plain text, so an edit to it wrote
  the resolved value into the source and the capture was lost; it is now
  manual as interpolation-derived. A `<name | default "x">`, which compose
  leaves as text, is no longer taken for a capture, so an edit to such a
  value routes.
- `commit` checks the source around an insertion before routing it. An
  insertion replaces no line, so nothing confirmed that the source still held
  what the hunk was diffed against: after the source changed since the last
  apply, the new lines were placed at a stale position and only the
  recompose check that follows rejected the file, as "recomposed output
  still differs from live" with no hunk counted manual. The lines on either
  side of the insertion within its span must now match the source, a
  captured value matching its template, or the hunk is manual with its
  reason.
- Region nesting is counted by each directive's first word as the parser
  reads it. An opener written with no space after its verb, such as
  `when(os=darwin)`, parsed as a region but was not counted as nesting, so
  the enclosing region closed at the inner `end`: the lines after it escaped
  their gate silently when the enclosing gate ran to end of file, and
  otherwise the file failed on an unmatched `end`.
- An `end` followed by other text, such as `end # note`, is refused, naming
  its line. It was read as body content, so the enclosing region ran on to a
  later `end`, swallowing the lines between, or, with none, became a gate to
  end of file. This includes such a line inside a literal `replace`,
  `append`, `prepend`, `remove` or `from` body, which was emitted as text.
- A malformed directive in a file whose head carries `own`, `disown` or
  `check` is named by its line in the source file; the count skipped the
  head lines.
- The ignore files find their regions with the marker and nesting rules
  compose uses. A gate written with a tab between `#` and `mox:` was never
  composed, so its rules applied on every machine; such a file whose
  `mox:` line is not a directive is now refused, as the same line with one
  space already was. `doctor`, which looks for rules that apply on every
  machine, counted as one a rule inside a `for`, `remove`, `from` or gated
  `replace`, or under a gate spelled with a tab, extra spaces, or no space
  after `mox:`; and it missed a rule the body of an `append`, `prepend` or
  plain `replace` emits everywhere when a `when` line sat above it in that
  body, where compose emits the line as text.
- A lock names its holder by the process that took it, recorded as the time
  that process started -- from the kernel's process table on macOS, from the
  process's own stat line on Linux -- so a later run can tell a holder still
  working from one a reboot left behind. The marker was the machine's boot
  wall-clock time, which macOS moves whenever the clock is disciplined,
  observed changing twice in one session with no reboot: a run whose lock was
  written before such a step was judged to belong to a dead machine, so a
  second run took the lock while the first was still working, and each then
  deleted the other's.
- `apply --dry-run` reports what it would do rather than what it did. The
  count of files written reached the report whether or not any were, so a plan
  said it had applied the files it was only describing. A dry run also
  proposed every symlink afresh and counted each as a write, answering before
  working out whether the link already pointed where it was meant to; it asks
  the question the real run asks, so a plan and a `status` of the same machine
  agree.
- A source fragment is private when it sits under the private root, not when
  its path merely begins with the same letters. A repository whose own root is
  a sibling of that root -- a directory whose name extends it -- had its
  ordinary files read as private ones. Nothing private escaped that way, since
  a real private path always carries the separator the test was missing, but a
  shared fragment taken for private loses the offer to place its edit, and the
  sync that carries a rename into the sources coupled to it was skipped
  without a word. The question is answered in one place now, the module that
  owns what a path means here, which the commit path already reached.
- A staging file goes with the write that failed. It was removed when a
  permission check or a recheck failed but not when the write or the rename
  did, so what an interrupted write left behind stayed beside the file it was
  meant to become. A staging path carries its own writer's name, so no two
  writers share one entry.
- `export` resolves a path it is given the way every other path argument is
  resolved, rather than taking a leading tilde literally and making a
  directory of it.
- `diff --help` says what its exit codes mean, since a difference is not a
  failure but a refusal is.
- The timeout watchdog for setup scripts and check hooks runs on its own
  thread. On a host with one CPU it could run inline, sleeping out the
  whole bound before the wait began and then reporting every script as
  timed out. Where no thread can be had for it, the wait is unbounded
  rather than the child unreaped.
- A private layer's `data/` is data, not source. It was walked as a source
  tree, so a private data file was planned as a managed file at `~/data/...`
  and a symlinked one failed the run.
- `doctor`'s unknown-stage message named only `pre/` and `post/`, though
  `check/` hooks and `backends/` plugins are run too.
- `update --help`'s description says `--no-apply` stops after the rebase,
  agreeing with the flag's own line and both guides; it said the fetch.
- A whole-file gate on a TOML, JSON, YAML, INI or gitconfig source scopes the
  rest of that file without disabling it. A held gate diverted the file past
  the directive path, so every further directive under it went unread: its
  `when` and `for` lines reached the live file as content, and the bodies they
  were meant to select landed unconditionally. The same file without the gate
  composed correctly, and the text categories always read the gate as the
  region it is. A gate that does not hold still makes the file absent.
- A capture written in a `.d/` overlay of a TOML, JSON, YAML, INI or gitconfig
  source is a fact the interview asks for. Discovery read an overlay's
  filename and never its content, so a `<machine.NAME>` there was interpolated
  at compose time yet never asked: alone it failed the file with an unknown
  machine field no interview could bind, and inside a fallback chain it
  resolved silently to the next member. The overlay's own filename tuple
  conditions the ask, exactly as it conditions the merge. An overlay of a text
  or binary source is unaffected, since compose expands neither.
- An axis-named `.d/` file beside a source that can never fold one in is
  refused instead of silently dropped. A `.d/os=darwin.sh` beside a text
  source was enumerated as an overlay and then read by nothing: the file
  composed from its base alone, the whole layer vanished with no output
  change and no diagnostic anywhere, and the same tuple beside a structured
  source merged as written. Text has no layer to merge into and no whole-file
  pick, so that layer is refused with `OverlayOnTextFile`, naming it; vary
  text per machine with a region directive and its `<name>.d/<region>/`
  fragments, or a `when` gate. A generator source (`for ... into`) refuses one
  the same way in every category, with `OverlayOnGenerator` -- its own path
  never materializes, so nothing beside it has anything to compose into, and a
  structured generator dropped its overlays just as silently. Neither refusal
  depends on the overlay matching the machine composing.
- An overlay or region-fragment filename whose value carries a dot offers both
  of its readings at the interview. Compose matches `.d/zone=eu.local` as the
  whole written value first and as the extension-stripped `eu` second, but
  only `eu` reached the observed set: the prompt suggested a value that
  selects nothing, and answering the one that does drew an "is not among
  zone's observed values" confirmation. Both readings are recorded, as the
  axis scan behind the config space already recorded them.
- A setup script inside a `scripts/<stage>/<tuple>/` gate directory is asked
  about only where that tuple holds. Its `# mox: needs` names and its own
  `# mox: when` head were contributed unconditioned, so a fact reachable only
  through a gated script was asked on every machine. The gate directory's own
  tuple is now a value comparison in its own right as well -- it registered
  nothing at all before, so a fact named only by a gate directory was never
  asked, leaving a gate that could not open and a script that never ran.
- A fact a script declares with `# mox: needs` is asked wherever that script
  runs, even where `src/` uses the same fact only behind a gate. Once anything
  in `src/` had made the name real, the declaration contributed no occurrence
  at all and the narrower `src/` condition stood alone: on a machine whose
  gate is closed the fact was never asked, and the script that declared it --
  ungated, so the runner still reached it -- blocked on a fact no interview
  had offered to bind. A declared name
  is an occurrence like any other now, asked under the script's own gate
  directory, or unconditionally at a stage's top level, OR'd with every other
  use of the same fact.
- A fact a script consumes through a scanned `MOX_FACT_*` token, declaring no
  `# mox: needs` head, is asked wherever that script runs. Only a declared
  need widened the asking condition; a scanned one contributed no occurrence
  at all, though discovery already reported the script as needing the fact and
  the runner already blocked the run on it. An ungated script reading
  `$MOX_FACT_OP_ACCOUNT` for a name `src/` captures only behind
  `when profile=work` left a machine on another profile with a fact the
  interview never offered, `mox status` never listed, and apply refused to
  proceed without. A scanned token is now an occurrence like a declared name,
  asked under the script's own gate directory, or unconditionally at a stage's
  top level. It never registers a new fact the way a declared name does: a
  token is matched text, and the projection onto it is one-way, so one
  matching no known fact still blocks its script rather than becoming an
  interview question for a fact that may not exist.
- Recorded provenance names the source line a composed line actually came
  from. The leading-block pass takes a structured source's ownership and
  `check` lines out of the text before it is composed, and a held whole-file
  gate's own line with them, and the recorded base-line numbers counted the
  shortened text: every number below a removed line was short by the lines
  removed above it. `mox commit` routes a live edit by those numbers. A
  replacement was caught by the text comparison the router makes before
  writing and became a manual hunk, but an insertion carries no old text to
  compare against, so it was written a line too early and only the recompose
  that follows the write caught it -- as "recomposed output still differs from
  live", a refusal naming nothing the user could act on. A line the pass
  separates from its neighbour now ends a run of numbering rather than
  extending it, so the numbers name the lines the file has. The same
  numbering reaches a structured file carrying an inline `<secret:URI>`,
  whose lines are recorded one at a time so only the secret's own line is
  redacted: each of the others claimed to come from line 1, which left every
  hunk of such a file unroutable.
- A layer carrying an inline `mox:` directive beside a structurally merged
  source is refused on every machine, which is what that refusal has always
  said it is. The scan ran after the composing machine had already decided
  the file was absent -- its whole-file gate closed, or no overlay of a
  base-less source matching -- so one repository was refused on one machine
  and composed nothing, quietly, on another. The scan runs first now. A closed
  gate's own line is not itself taken for the inline directive it resembles:
  the gate line comes off the scanned text whether or not the gate holds.
- A plugin cannot open the recursion guard it runs under by emptying
  `MOX_PACKAGES_DEPTH`. The marker was read the way a path is read, where an
  empty value means unset, so `MOX_PACKAGES_DEPTH= mox status` from inside a
  plugin put that mox at the top of the chain: it discovered the same plugins
  and ran each of them again, and so did every mox below it, with nothing in
  mox left to stop the chain -- killing the run at the top did not end it,
  since each level below leads its own process group. The marker is read for
  presence now, so an empty value says what `0` and `yes` already said, and
  the run below is told there is one more mox above it.
- `--help` sends a reader to `docs/commands.md` for the full contract of
  every command, which is where the contracts are; it named the README,
  which is an overview and defers them to that file. Its line on
  `MOX_PACKAGES_DEPTH` says that an empty value counts like any other.
- `commit` exits 1 while anything is left undone. A run whose every hunk was
  reported manual exited 0, though the same state exited 1 under `--dry-run`
  and 2 under `--abort-on-prompt`, and `mox status` went on reporting the
  drift that run had left behind. The code answered whether a file had failed
  to verify rather than whether work remained, so a wholly-manual run passed
  and adding one routable hunk to it was what turned the 0 into a 1. A manual
  hunk now reads in a script the way a skipped secret and an untracked package
  already did, and the documentation no longer tells a script to parse a
  printed count instead.
- A first-contact hunk needs a human in every non-interactive mode, and
  `--dry-run` predicts that refusal rather than the route it is refusing. The
  report called such a hunk routable and announced the edit it would make,
  while the `--yes` run it was predicting called the same hunk manual and
  wrote nothing. The refusal also reached only part of the run: a shared line
  in a file expressing more than one configuration went to the "where does
  this belong?" question, whose default `--yes` took unasked, so a `--yes`
  commit of a file mox had never written could rewrite that file's source
  unseen. One path now answers for both, so the preview and the run agree by
  construction.
- A plugin whose `declare` verb fails is reported in the same words every
  other backend failure is reported in. `commit` printed the internal error
  name -- `declare failed: PluginFailed` -- where a sentence for that failure
  already existed and every sibling call already used it.
- `commit` routes a loop hunk to the line's own data row. A row added since
  the last apply, a row rendering several lines, or rows rendering the same
  text sent the edit to another row, reported committed; each is now manual
  with its reason.
- `commit` treats a generator leaf whose data changed since the last apply
  as stale: an unedited one has no drift, an edited one is manual, instead
  of routing the old value back into the data source.
- A row edit reaches the row whatever the loop variable is named; only
  `entry` was recognized, and the unit failed with no reason given.
- A row edit ends at the next table header of any kind and ignores lines
  inside multi-line strings, arrays and inline tables; a following
  `[table]`'s same-named field, or a line inside a value, was rewritten.
- A row edit no longer replaces a stored capture with this machine's
  expansion, turns integers, booleans and arrays into strings, drops the
  rest of a multi-line value, or mis-decodes `\` and `"`.
- A row edit is not moved onto another row by a line edit in the same data
  file that adds or removes a table header above it.
- A loop line whose edit fits more than one split into fields is manual;
  the leftmost split could write a field the user did not edit.
- An edited loop row that the line diff paired with a nearby equal line, and
  a literal line paired with an equal line of another source, are held; the
  edit was written as a literal line or into a source the user did not edit,
  the private layer's lines into the repo included.
- A row edit whose row also renders elsewhere in the file is manual unless
  that rendering was edited the same way; the other rendering changed at the
  next apply.
- Two routed edits that overlap and differ -- one data row through two loops,
  overlapping line edits, a row edit beside a line or key edit to the same
  field, one fact set two ways, one symlink source given two targets -- no
  longer overwrite each other with both reported committed; the later is
  manual, naming the first.
- A coupled rename no longer rewrites the old token inside a line another
  unit routed, or inside the directive or template a routed row edit was
  checked against.
- Coupled renames into one file apply in one pass, so `foo -> bar` and
  `bar -> baz` in one run no longer turn `foo` into `baz`; two new names for
  one token are both dropped with a warning.
- A coupled rename into a path that matches no managed file is dropped with
  a warning; it was written with no backup and no verification.
- A coupled rename into a generator source, or one leaving its target
  unable to compose here, is reported undone instead of aborting the run
  after the prompts.
- A coupled rename whose origin or target is not committed is undone and
  reported with its cause, not counted; a target shared by two origins no
  longer loses one origin's update silently.
- Nothing is recorded until every unit is settled. A later unit's failure
  could restore a data source, base or fragment under a unit already
  recorded committed, and the next apply discarded its live edit; every
  unit with an edit to a restored source now fails with it, held hunks
  included, naming the cause.
- A failed symlink restores only its own source, and generator leaves are
  settled with the files that share their data source rather than as a
  batch.
- A fact reverted because its unit failed re-verifies every unit that read
  it; those passing only under the new value are not committed.
- A unit with a hunk that could not be routed where the user chose is not
  committed, even beside a manual hunk.
- A source reached through two spellings, such as a symlink or `./`, is one
  file: it was backed up and written twice, the later write clobbering the
  earlier.
- A write that fails restores every source the run wrote and records
  nothing, exit 2; earlier writes stayed on disk unverified. A source that
  cannot be read before writing stops the run with nothing written.
- A restore that fails no longer loses the pre-run bytes: they are copied to
  `<state dir>/commit-recovery/<timestamp>/` and each path is named.
- A temporary write made to check a route is restored with the same
  guarantees, under `--dry-run` too, and leaves no empty `.d/` behind.
- `commit --dry-run` checks a key's placement as `--yes` does, for single-
  and multi-configuration files, so a key no layer can hold is manual in
  the preview instead of failing at write. The preview runs the same row
  checks, conflicts, coupled renames and parse-back as `--yes`, and reports
  the same manual, not-committed and undone lines.
- `commit` exits 1 when a file is left undone: its source yields no file
  here (a secret-bearing file included, now reported like any other), every
  hunk was declined, it differs only in its final newline (reported
  `manual: <path>: final newline differs`), a generator fails to re-expand,
  a recorded path holds a special file (reported `manual: <path> (not a
  regular file)`), or a file skipped for a head declaration that cannot be
  read was edited since it was last recorded. A special file at a path
  never recorded is skipped with exit 0.

## [0.11.0] - 2026-09-09

### Added
- `export --facts <path>` composes against a facts file instead of the
  machine's own; a missing, unreadable or malformed file is refused naming the
  file, and a row that binds nothing (not a string, or naming a machine axis:
  os, arch, machine, hostname) is reported by name and reason, for the
  machine's own file too. An unreadable `data/facts.toml` is named as such
  rather than as the file `--facts` named. `export --as hostname=<name>` binds
  `machine` to the name's first label unless the tuple binds `machine` itself,
  as a real machine does, and a hostname with no label before its first dot is
  refused. A facts file behind an unreadable directory, or one over 64 KiB, is
  named for what it is rather than as missing or by a bare error name, `apply`
  names the machine's facts file the same way, and an unreadable
  `data/paths.toml` is named as itself.

### Changed
- `mox facts` no longer lists a row naming a machine axis (os, arch, machine,
  hostname), which never bound anything, and `facts set` refuses such a name;
  `apply` and `facts` report a row that binds nothing in one wording, the
  reason before `ignored`.
- BREAKING: `export` refuses to bake any resolved secret (`env:`, `file://`
  and `cmd:` included) without `--cleartext-secrets`; a secret-manager value
  lands at 0600 unless `.mox/attributes.toml` sets its mode, any other at the
  file's composed mode, and the report says how many of each.
- BREAKING: a structurally merged source (`.toml`, `.json`, `.yaml`, `.yml`,
  `.ini`, gitconfig with `.d/` overlays) carrying an inline `mox:` directive
  in any layer, base or overlay, matching the composing machine or not, is
  refused with `InlineDirectiveWithOverlay`, naming the layer and the line as
  written, and a layer that cannot be read is named the same way; a merge
  would emit a region's body unconditionally and drop a `secret` or `default`
  as a comment. `apply` and `export` explain a compose failure the same way.
- BREAKING: `doctor` exits 1 while any advisory remains or a check could not
  run, not only on problems, so it can gate CI; `--help` states the codes.
- BREAKING: `apply` exits 2 on a stage file it cannot spawn, a gate directory
  it cannot read, or a subdirectory named like a tuple that is not one, in a
  closed gate as in an open one; a closed gate's contents went unexamined
  before.
- BREAKING: `export` exits 2 on any failure to compose or write; it exited 1.
- BREAKING: a bare `publish` refuses only when a path mox owns is dirty,
  naming those and any stray beside them; strays alone are reported and the
  push goes ahead, as with `-m` (any dirty path refused before).

### Fixed
- `update --no-apply` is described as stopping after the rebase, not the
  fetch, in its flag list and both guides: the source tree is brought
  current, only the live files wait.
- Secret backends run under the environment mox was given, not the process's
  own, and the backend program is looked up on that environment's PATH,
  passing over a directory or an unrunnable file of its name the way a shell
  does. `mox edit` spawns the editor and `mox init --clone` spawns git under
  that environment as well.
- `export --as` reads its tuple verbatim: a dotted value such as
  `hostname=studio.local` no longer loses `.local` as if it were an extension,
  and a value that once read as a filename with an extension now binds as
  written.
- `edit --axis` reaches an overlay whose axis value carries a dot the way
  compose does (the verbatim reading first, then the extension-stripped one),
  the path reported for a missing overlay carries the base's extension, and a
  missing fragment is reported by the directory it would sit under; a file
  that has both overlays and regions is told that both were looked for when
  neither matches.
- The docs no longer name a `--force` alias `apply` never had, `apply --help`
  no longer names `--overwrite` as its own alias, and `rollback --help` says
  its id is optional.
- Setup scripts and check hooks find the running mox first on PATH, through a
  state directory that holds only it (anything else found there is removed,
  and a directory that cannot be made, opened or read is reported and the run
  goes on); it stays ahead of what `$MOX_PATH` adds (a directory already on
  PATH is moved to the front, not repeated), and the warning for a bin
  directory that cannot be made prints once per run; a dry run, which spawns
  nothing, leaves the directory as it is, and rollback touches it only when a
  check hook runs.
- `commit` no longer crashes on a first-contact structured file whose live
  copy holds no keys; it is nothing to commit.
- `commit` refuses a fact value that cannot name an overlay (a path separator,
  `=`, the `+` pair separator, a trailing dot or a Windows device name) in a
  narrowed region's fragment as in a first-contact overlay, instead of writing
  outside the repo or a file no later command can read; the refusal, like
  every manual outcome, leaves the edit reported as uncommitted at exit 1;
  reading such a value from an existing overlay's name stays as it was.
- `doctor` reads the source tree's own git status under the environment mox
  was given, and a repository enclosing a repo that is not a git working tree
  no longer answers for it.
- The installers name the aarch64 Windows asset, replace the binary
  atomically, stage the download under `TMPDIR` and clean it before handing
  over, refuse a directory at the target and leave no staging file behind, and
  install.ps1 passes the bootstrapped command's exit code through without
  closing an interactive session; a PowerShell installer suite runs on the
  Windows CI leg, both installer suites gate a release too, and the README
  names the digest tool the installer needs.
- `apply` reports every script a closed gate directory skipped, in directory
  order, reads a gate directory's tuple verbatim so a dotted value such as
  `profile=work.v2` gates the machine bound to it, fails a gated directory it
  cannot read instead of aborting the run, names a non-executable file in a
  closed gate as it does in an open one, and names a subdirectory whose name
  carries an `=` but is not a tuple instead of dropping it silently; OS noise
  such as `.DS_Store` in a stage is passed over, by `doctor` as by `apply`,
  and `doctor` reads a gate directory's name the same way and reports one it
  cannot read.
- `export` reports a missing or unwalkable source tree with the same
  diagnostics as `apply`, documents its exit codes, and notes an `--as` value
  no source names, since every gate on that axis then closes (a presence test,
  a negated comparison or a private-layer source counts as naming it).
- `publish` and `update` read `git status` unquoted, so a path with non-ASCII
  bytes or spaces is staged; `publish -m` commits by the paths it staged, so a
  stray the user had staged beforehand stays staged and out of the commit, as
  the report says; `publish --help` and the usage guide describe what a bare
  `publish` does with strays.
- The docs state all three empty-render exemptions, that a repeated `--as`
  axis takes its last value, that a `$MOX_PATH` directory already on `PATH`
  moves to the front rather than appearing twice, and that `--facts` replaces
  only the machine's own facts file while derived facts and tool probes still
  resolve on the running machine.

## [0.10.0] - 2026-08-12

### Added
- `docs/commands.md` carries each command's flags in a table beneath it,
  rendered from the same declarations `--help`, shell completion, and
  `__schema` are derived from. A test re-renders every table and fails when
  one disagrees with argv, printing the block to paste -- so a flag added,
  renamed, or dropped cannot leave the reference describing a command that no
  longer exists. It also refuses a table for a command that is gone, which is
  the drift that actually misleads. The prose stays hand-written: a
  declaration can say a flag exists, never what it means.
- `mox publish` sends this machine's work the other way: with `-m <message>` it
  commits the repo's pending source changes and pushes them, without it pushes
  what is already committed. It stages by explicit path -- only `src/`,
  `data/`, `scripts/`, `.mox/`, and `.moxignore` -- never a blanket `git add
  -A`, because a dotfiles repo is exactly where a stray note or a pasted
  credential ends up; anything dirty outside those paths is reported and left
  to stage deliberately. It is a verb rather than `update --push` because
  outbound never defaults on: a wrong apply is snapshotted and reversible, a
  push cannot be recalled.
- `mox path` prints the repo directory as the sole line on stdout, so
  `cd $(mox path)` works, and `mox git -- <args>` runs git in the repo from
  anywhere with its output and exit code passed through. The repo lives under
  a data directory nobody stands in, and until now mox offered no way to reach
  it.
- `mox edit --apply` writes the edited file live once the editor exits, scoped
  to that one file. The inner loop is edit-then-apply and it cost two
  commands. `--apply` now means the same thing on `init`, `update`, and
  `edit`: and make it take effect.

### Fixed
- Every `git` mox spawns now runs under the environment mox itself reads
  through, rather than the raw process one. In production those are the same
  value, so a user's git config, signing, and credential helpers keep working.
  They differ when a caller hands mox a synthetic environment: such a run
  resolved mox's own paths from it while git read the operator's real
  `~/.gitconfig`, so a machine with commit signing enabled had mox's own
  commit block on a signing agent waiting for a human that a non-interactive
  caller does not have.
- `mox export` composes every file before writing any of them, so the secret
  gate decides before cleartext reaches disk, and a run that cannot compose
  every file reports them all and writes nothing rather than leaving a tree
  that silently lacks one. Composing stays a single pass: a second would
  resolve every `op://` secret again, costing another round trip and another
  biometric prompt.
- `apply` and `commit` refuse a repo left part-way through a merge, rebase,
  cherry-pick, or revert, rather than composing its conflict markers into live
  files and running setup scripts from a half-applied revision. The refusal is
  a marker-file lookup in `.git`, so it needs no `git` on PATH, costs no
  subprocess, and reads a repo that is not a git checkout as idle. It holds
  however the repo got there -- previously only the git half refused, which the
  `git pull` the docs offered as its equivalent walked straight past.

### Changed
- **Breaking:** `mox export --resolved` is now just `mox export`, and the
  cleartext gate fires on the hazard instead of on every run. `--resolved` was
  required on every invocation with only one legal value, which trains a user
  to type it unread -- the opposite of what a consent gate needs. The real
  hazard is narrower: export bakes resolved secrets to disk as cleartext. An
  export that would do so now names those files and refuses until
  `--cleartext-secrets` is passed, and a secret-free repo needs no flag.
- **Breaking:** `mox sync` is now `mox update`, and it applies. mox moves
  configuration along one line -- live file, source, remote -- and named only
  the local pair (`apply`, `commit`); `sync` was two directions crammed into
  one verb, reaching outward to a remote it was never asked to publish to and
  never inward to live files, so the machine it claimed to synchronize still
  held stale dotfiles when it finished. `update` is the inbound edge end to
  end: fetch, rebase, apply. `--no-apply` stops after the fetch for a
  `mox diff` first; `--no-pull` and `--no-push` are gone with the halves they
  gated, and publishing is `mox publish`.
- **Breaking:** `update` rebases rather than fast-forwarding. The same repo
  edited on several machines diverges as a matter of course, and `--ff-only`
  handed that back as a manual rebase every time. Only commits absent from the
  upstream are replayed, so published history is never rewritten; a conflict
  stops mid-rebase, which `apply` and `commit` now refuse until it is resolved
  or aborted. No `--autostash`: a dirty tree is refused before the fetch.
- **Breaking:** `update` uses `apply`'s exit contract -- 0 clean, 1 drift left
  for a decision, 2 a refusal or failure. Refusals moved from 1 to 2 so a
  caller never has to ask which phase produced the code.
- **Breaking:** `mox data get <name>` is now `mox data <name>`, and
  `mox snapshot list` is now `mox snapshot`. Each group had exactly one
  subcommand that removed no ambiguity, and bare `mox snapshot` already
  listed snapshots identically.
- **Breaking:** `apply --force` is gone; `--overwrite` is the only spelling.
  It was a redundant alias on apply while meaning something unrelated on `add`
  (bypass an ignore rule). Every diagnostic that said "re-run with --force"
  now names `--overwrite`.
- `mox rollback` with no id restores the newest snapshot, announcing which one
  it took. Undoing the apply just run is the case that matters, and it
  required reading an id back out of another command.

## [0.9.0] - 2026-07-31

### Added
- A leading `~` in a path argument is expanded by mox, not only by the shell:
  a quoted `"~/x"`, a non-initial `--path=~/x`, PowerShell (which passes `~`
  to a native program verbatim), and a caller that builds the argument
  without a shell all reach the same file now. `~user` is refused rather than
  read as a directory of that name.
- `docs/commands.md` documents the two surfaces meant for a program rather
  than a person: `status --json`/`--porcelain`, and `mox __schema` (the whole
  command table as versioned JSON, constraints included). Neither is listed in
  `mox --help`, which is for finding a verb.

### Changed
- **Breaking:** a non-absolute path argument is now relative to the current
  directory, not to `$HOME`. Every command taking a live path (`add`,
  `apply`, `commit`, `diff`, `edit`, `mv`, `remove`, `status`) reads it the
  same way, so `mox commit init.lua` inside `~/.config/nvim` names that file
  -- which is what a shell's completion offers there -- rather than a
  `~/init.lua` that does not exist. `.` and `..` resolve, so
  `../fish/config.fish` reaches the sibling directory. A path spelled
  relative to `$HOME` from elsewhere (`mox status .config/nvim/init.lua`)
  no longer resolves: spell it `~/.config/nvim/init.lua`.
- Human-facing output shows a path under the home directory as `~/...` rather
  than in full, across every command that prints one -- previously only the
  drift report's table label did, and not even the resolution command beside
  it. Those commands are contracted now too: mox expands the tilde itself, so
  a pasted line works quoted, in a script, and in a shell that expands none.
  `--json`/`--porcelain` and `mox diff`'s unified-diff headers stay absolute,
  since their consumer expands nothing.
- `not managed` names the path it looked for when that differs from the
  argument as written, so a spelling resolved against the current directory
  reports where it actually went rather than leaving the reader to guess.
- The drift report no longer shortens the path to fit its other columns. At 80
  columns the fixed columns left it about a dozen bytes, so the one thing on a
  row that identifies a file was the one thing unreadable; the details now
  move to a line under the path instead, and only a path wider than the
  terminal itself is elided. The per-row `keep: mox commit`, identical on
  every row, moved into the guidance, which now spells out both resolutions --
  pre-filled with the path when exactly one file drifted.
- `add`'s flag relations (`--disown` against `--own`/`--own-absent`,
  `--seed-once` against the key-path options, `--gate`'s dependency on one of
  them, and the new `-r`) are declared on the command rather than checked in
  its body, so `--help` states them under `Constraints:` and the schema
  carries them. A violation is now a usage error (exit 2) like any other
  malformed invocation, where the hand-rolled checks exited 1.

### Removed
- **Breaking:** `mox add-tree <dir>` is now `mox add -r <dir>`. Recursion is a
  mode of `add`, as it is for `cp`, `rm`, `rsync`, and `git rm`, rather than a
  command of its own -- so `--seed-once` works over a tree, and `--force`
  applies to the directory you name, neither of which `add-tree` accepted.
  `--force` stops at that directory: the rules inside the tree still hold, so
  one flag can never sweep a subtree past an ignore list. The key-path options
  (`--own`, `--own-absent`, `--disown`, `--gate`) name a location inside one
  file and are refused with `-r`.

### Fixed
- A secret that resolves to nothing is refused instead of written. Every
  backend can return an empty value from a lookup it calls successful -- a
  variable set to `""`, an empty file, a manager exiting 0 with no output --
  and mox composed that into the live file, replacing a working credential
  with an empty one. Since a secret-bearing file is deliberately not
  baselined in cleartext, drift detection could not flag the result either.
  All five schemes now fail with `SecretEmpty`, distinct from `SecretNotFound`
  so the message does not claim a variable that is plainly set is missing.
- Windows: `facts.toml` is read from the directory it is written to. The
  machine's `xdg_config_home` resolved to `%USERPROFILE%\.config` while mox
  wrote the file under `%LOCALAPPDATA%`, so an interview answer was saved and
  then never found again and every run re-asked. All four `xdg_*` machine
  facts now resolve through the same base-directory rules as mox's own paths
  (`$XDG_*`, then `%LOCALAPPDATA%` on Windows, then the POSIX nesting), so on
  Windows they name `%LOCALAPPDATA%` where they previously named
  `%USERPROFILE%\.config` and friends.
- Windows: a home directory spelled with a lower-case drive letter no longer
  makes every managed file read as unmanaged. `std.fs.path` upper-cases a
  drive as it resolves, so the source walk keyed files under `c:\...` while
  every path argument resolved to `C:\...` and matched nothing. The home is
  canonicalized once, where it is resolved, so both sides agree by
  construction. `USERPROFILE` is never spelled that way; a hand-set `HOME`
  may be. On such a machine the first apply after upgrading reports its files
  as first-contact drift (the applied records were keyed by the old spelling)
  and leaves them untouched until resolved, as with any drift.
- `mox add` reads the home directory the way every other command does. It
  consulted only `HOME` and refused outright where just `USERPROFILE` is set,
  and treated an empty `HOME` as a home of `""` rather than as unset --
  keying a capture off the filesystem root. With no home named at all, it now
  refuses instead of taking `/` for the user's home.
- An empty `MOX_SNAPSHOT_RETENTION` or `MOX_UPGRADE_TARGET_BIN` is treated as
  unset, matching every other variable mox reads.

## [0.8.0] - 2026-07-30

### Added
- `mox status --drift`, `--json`, and `--porcelain`: emit the drift set (the
  same set `mox apply` reports, from the same classifier) as a filtered view
  or as machine-readable data for tooling.
- `# mox: keep-empty` line directive: materialize a directive-bearing file
  even when it composes to nothing, for a conditionally-present but empty file.

### Changed
- `mox apply` is now non-interactive: it writes the files that are clean or
  absent and never prompts. A drifted file -- one edited since mox last wrote
  it, or one mox never wrote (a first apply or migration) -- is left untouched
  and listed in a report on stdout, with the exact command to resolve it:
  `mox apply --overwrite <path>` takes the repo's version, `mox commit <path>`
  keeps the live edit. `--overwrite` is the flag's name now, with `--force`
  retained as an alias. Exit codes are 0 (clean), 1 (drift left unresolved),
  2 (a genuine failure); the drift report moved from stderr to stdout.
- `mox commit` keeps a hand-edit for every kind of drift, not only a file mox
  last wrote. With no stored baseline (a first apply, or a secret-bearing
  composition whose cleartext is not cached) it recomposes the source to
  rebuild a verifiable baseline and routes the edit against it.
- A managed symlink whose live path is a directory now converges under
  `--overwrite`: the directory is snapshotted (recoverable via `mox rollback`)
  and replaced with the link, instead of being refused.
- A directive-bearing file that composes to nothing is no longer written as a
  0-byte file; it is omitted, matching the generator rule where zero data
  already produces zero files. A file mox previously wrote whose source now
  composes to nothing is removed on apply (snapshot-first, recoverable via
  `mox rollback`); one edited since mox wrote it is reported as drift and kept
  until resolved. `mox status` shows such a file as `STALE`, or `DRIFT` when
  edited, and `mox diff` shows its live content as removed. A file with no
  directives is unaffected: a genuinely empty file is still written verbatim.

## [0.7.1] - 2026-07-28

### Changed
- A dimension's asking condition -- the OR of every occurrence's condition,
  shown on `mox facts --report`'s "asked when ..." line and re-evaluated
  each interview wave -- is now simplified at construction: exact-duplicate
  disjuncts are dropped, and a disjunct whose and-conjoined atoms are a
  strict superset of another disjunct's atoms is absorbed (`A or (A and B)`
  reduces to `A`). A gate value like `profile="new york"` that contains a
  space or any character outside the bare-token set now renders quoted in
  written-back conditions, matching the DSL's own value grammar.

## [0.7.0] - 2026-07-28

### Added
- The config-space interview: `mox apply` (and `mox facts`) now discover
  which facts to ask about directly from a repo's own sources instead of a
  hand-maintained schema file -- every fact a gate compares by value, a
  capture interpolates, a bare presence test names, or a script consumes,
  each asked only when the configuration it gates is reachable given the
  answers bound so far in the same run (a personal machine is never asked a
  work-only or backend-only question). A `# mox: default <name>="<value>"`
  line directive declares a fact's interview default in the source that
  owns the concern; it is an interview default only, never a silent
  fallback for an unbound fact. `mox apply --defaults` never prompts:
  every eligible fact binds its declared default, or is declined (bound to
  the empty string), for a non-interactive bootstrap. `mox facts --report`
  lists every discovered fact's state (bound, declined, or unbound) with
  its provenance; `mox facts ask [<name>]` re-interviews one fact (even if
  already bound, the change-an-answer flow) or every unbound/declined one;
  `mox status` gains an `unbound facts:` section; `mox doctor` flags a
  bound fact nothing in the repo consumes, bridging it to a probable
  rename when one is close.
- Script fact contracts: a setup script's use of `MOX_FACT_*` is now a
  checkable contract, resolved from a literal `MOX_FACT_[A-Z0-9_]+` token
  scan of the script's text, or overridden with a `# mox: needs
  <name>...` head line (an empty line declares "needs nothing"). Each
  needed fact is checked against the stage's actual projected
  environment and lands in one of six outcomes: runs, skips (gate
  false), skips declined (green, the needed fact was bound but
  explicitly empty), or blocks (red, counted like a failed script under
  its own summary label) -- naming the fact and its remediation, and
  failing closed on a token that maps to no known fact.

### Changed
- A non-interactive `mox apply` (no terminal, no `--defaults`) no longer
  refuses the run when a fact is unbound: it lists the unbound facts on
  stderr and proceeds, and a script that actually needs one of them is
  blocked individually instead. **Breaking** for a script or CI job that
  relied on the previous global refusal to catch a missing fact early --
  it now needs its own `# mox: needs` contract (or a consuming gate) to
  be blocked the same way.
- The schema's gated-only interview defaults are replaced by the
  `# mox: default` directive, declared in-source: a gate-only fact no
  longer gets an implicit default from where it happens to be compared.
- The DSL's reserved words now include `default`.
- `mox facts` now refuses loudly, instead of reporting an empty config
  space, when the source tree cannot be scanned for its interview.

### Removed
- `data/facts-schema.toml` support is gone: the hand-maintained schema
  file is no longer read, superseded by the sources-derived interview
  above. A repo that still has one gets a one-time notice from `mox
  apply` and `mox doctor` naming the file and saying to delete it.

### Fixed
- A post-stage setup script now sees the current, post-recapture fact
  environment: previously it could read the pre-stage env even after a
  pre-stage script persisted a new fact.

## [0.6.0] - 2026-07-28

### Added
- `mox init --clone` accepts shorthand: `owner` expands to
  `https://github.com/owner/dotfiles`, `owner/repo` to
  `https://github.com/owner/repo`, and `host/owner/repo` to
  `https://host/owner/repo`. Full URLs, ssh remotes, and local paths are
  passed to `git clone` verbatim as before.

## [0.5.0] - 2026-07-27

### Added
- `tool=<name>` and `env=<name>` are now open axes: any name resolves as a
  live probe (against `$PATH` plus this repo's resolved `data/paths.toml`
  registry for `tool=`, against the captured environ for `env=`) instead of
  a lookup against a pre-enumerated watch list, so a name never registered
  anywhere still resolves. `<machine.tool_path.NAME>` and `<env.NAME>`
  interpolation share the same resolution.
- `data/facts.toml`: a repo-provided, private-shadowed registry of
  `[[facts]]` rows deriving a single-value fact (name/env/candidates) mox
  has no built-in knowledge of, re-derived on the post-pre-script
  re-capture. A bound row behaves like any other fact; a name colliding
  with a built-in field or a reserved axis name, or a malformed row, is a
  capture error naming it.
- An explicit `$MOX_PATH` channel: a setup script can append a directory a
  tool installed into that neither `$PATH` nor `data/paths.toml` would
  otherwise see, and it joins the search space for the rest of the run.
- `mox status` prints a probe log naming every `tool=`/`env=` name a run
  actually asked and whether it resolved, so a typo'd gate is visible
  instead of a silent false forever; `mox facts probe tool=<name> |
  env=<name>` is the scriptable single-name counterpart.
- An axis value may now be a quoted string, admitting a non-ASCII value
  (a Kanji profile name, a Kanji `COMPUTERNAME`) that the bare-token
  grammar rejected outright.
- The `machine` axis/fact now binds only the hostname's first label
  (network-stable), with the full name available separately as a new
  `hostname` axis/fact.
- A data row's own captures (`dir = "<machine.brew_prefix>/bin"`) now
  expand through `<entry.field>` splices, one level deep.
- Many previously-silent failures across apply, rollback, commit, doctor,
  and status now surface as a visible warning or a hard error instead of
  passing unnoticed.
- A new row-predicate form, `bound <var>.<field>`: substitutes the row
  field's value, then checks it names a bound single-value machine fact by
  presence -- the twin of the existing `axis = <var>.field` form, which
  checks the substituted value by equality instead.

### Changed
- A capture written inside a data-row string value now expands (one
  level); previously it spliced as literal text. A literal angle
  bracket sequence in a data value that happens to spell a capture now
  resolves or errors instead of passing through verbatim.
- **Breaking** for anyone gating on a dotted `machine=<value>`: `machine`
  no longer binds the raw hostname, only its first label: an overlay or
  fragment named for a full dotted hostname must be renamed to the first
  label, or switched to the new `hostname` axis.
- A custom fact or `data/facts.toml` row named `tool`, `env`, or `path` is
  now rejected at load time: it would otherwise silently shadow that axis's
  whole binding.
- The DSL's reserved words now include `bound`.

### Removed
- The `path=` axis and its built-in tool-home detection (Homebrew, cargo,
  go, pnpm) are gone: mox ships with zero built-in directory knowledge.
  `path` stays a reserved name so a leftover `path=` source errors loudly
  instead of composing to a silent false forever; a repo that wants the old
  facts declares them in `data/facts.toml` instead, and their PATH
  directories are ordinary `data/paths.toml` rows.
- `<xdg_config_home>/mox/extras.toml` is no longer read (superseded by the
  open `tool=`/`env=` probes above). A one-time notice names the file and
  states it is no longer read when mox finds one still on disk, so an
  unmigrated machine finds out instead of watching its gates go quietly
  dark.

### Fixed
- A batch of previously-swallowed error paths now propagate or warn instead
  of failing silently: an fsync failure, a rollback symlink read failure, a
  partial-target walk error, a snapshot mode-capture stat failure, a
  facts.toml value dropped for the wrong type, an unencodable fact name
  left out of script env, an unparseable timeout or snapshot-retention
  override, a coupling-graph persist failure, and a post-edit restore
  failure that used to discard the original error.
- `mox doctor` now flags an unknown `scripts/` stage directory, an
  unparseable tuple, an out-of-vocabulary `os=`/`arch=` gate or overlay
  value, an unknown or wrong-typed `attributes.toml` key, and a
  completions registry row key outside its schema -- all previously
  dropped or silently ignored.
- `mox status` ERROR rows now name the error and the failing item.
- Machine capture now consults `HOMEBREW_PREFIX` and a per-user linuxbrew
  install, and errors when neither `HOME` nor `USERPROFILE` is set instead
  of proceeding with an empty home.
- `mox upgrade` falls back to `wget` when `curl` is absent.
- `mox add`'s home-membership check now resolves both sides through
  `realpath`.

## [0.4.0] - 2026-07-27

### Added
- Completions generator directive: `# mox: completions <shell>
  "data/completions.toml" [when <axis-expr>]` turns a source file into a
  generator that emits one lazy completion stub per registry row into its
  target directory -- fish, zsh, bash, and PowerShell. A stub asks the
  INSTALLED tool for its completion script on the first completion
  request of a session, riding each shell where a native per-command lazy
  loader exists (fish completions dir, zsh fpath, bash-completion v2) and
  a self-replacing Register-ArgumentCompleter on PowerShell -- so
  completions cost nothing at shell startup and can never go stale
  against the installed version. The zsh stub always rebinds and
  dispatches explicitly: inside `eval`, a generated script never fires
  its own trailing self-dispatch guard (funcstack[1] is `(eval)`), and
  without the rebind a non-rebinding script would re-run its generator on
  every request. Registry rows declare `name`, a `command` prefix or
  full per-shell overrides, an optional `shells` allow-list, and
  `zsh_dispatch` for scripts that register a differently-named
  function; every gap is a row-named compose error, never a silent skip.
  Stub shapes are byte-golden-tested and exercised in real shells
  (zpty compsys sessions proving first-TAB completion, fish
  `complete -C`, pwsh `TabExpansion2`).
- Loop bodies: the marker-strip rule (one leading marker plus one space
  is removed from a commented body line) and its doubled-marker escape
  (`##x` emits `#x`) are now documented and test-locked.

### Fixed
- Apply now sweeps the manifests of generators that left the tree: a
  generator source deleted directly (git rm, an editor) or stripped of
  its directive used to leave every produced file live forever, with
  only `mox remove` pruning the set. Orphaned sets are pruned
  snapshot-first against the global keep set; a failed or parse-broken
  generator keeps its manifest, and the sweep never runs on a scoped
  apply or after a drift-prompt abort.

## [0.3.0] - 2026-07-26

### Added
- Partial ownership: mox can now manage part of a file a program also
  writes. Declare it in the source's leading comment block -- `# mox: own
  <key-path>` (the file is yours only at those paths) or `# mox: disown
  <key-path>` (the file is yours except those paths) -- and mox composes,
  applies, drifts, and commits the owned subtrees with full semantics
  (overlays, axes, captures, secrets, per-key commit routing with the
  layer picker) while provably never changing a byte outside them: the
  remainder is byte-compared on every write, in production. A live file
  the program rewrites no longer reads as drift; an edit inside your
  region still does, per key path. Supported for TOML, JSON, YAML, INI,
  and gitconfig; shapes the span model cannot address (yaml anchors,
  dotted-key spellings of an owned table) are refused by name, never
  guessed at.
- `# mox: check "<repo-relative exe>" [args]`: an optional validation hook
  for partial files. The candidate is staged privately and the hook runs
  with `MOX_CHECK_FILE`/`MOX_CHECK_DIR`; nonzero or a timeout
  (`MOX_CHECK_TIMEOUT_MS`, default 30s, process-group kill) refuses the
  write. `--skip-scripts` skips the hook AND the write, so nothing
  unvalidated installs.
- `mox add --own <path>` / `--disown <path>` (repeatable) onboard a live
  file in one command: the named subtrees (or their complement) are
  extracted raw -- comments intact -- into a new source headed by the
  matching directives. `--own-absent <path>` declares enforced absence;
  `--gate "<axis expr>"` writes a whole-file gate alongside, onboarding a
  machine-gated file in one line (and warns when the gate does not hold
  locally). A directive-only base (directives plus a gate, no content)
  composes entirely from its overlays.
- `mox status` annotates partial files with their ownership inventory
  (`(own N)` / `(disown N)`), including gated-off ones.
- Structured per-key commit prompts now show the old and new value under
  each key, and structured/owned diffs label every hunk with its key-path
  section, so a scalar change names its key.
- `mox doctor` flags an attributes entry that no managed target derives.
- Fuzz targets for the head-directive parser, the key-path grammar, and
  the partial span engine run in the bounded suite and the nightly fuzz
  step.

### Changed
- `mox remove` now forgets the applied-state records for the removed
  target (all files, not only partial ones). Previously a re-added file
  could inherit stale state; removal now means mox has genuinely stopped
  tracking the path.
- `mox rollback` on a partial target re-patches the snapshot's owned
  subtree onto the current live file instead of restoring whole bytes, so
  the program's writes since the snapshot survive; a secret-masked
  snapshot is refused rather than written live.
- At the apply drift prompt, `q` now stops the run, reports every
  unresolved file, and exits nonzero -- previously it silently dropped
  the remaining files and exited clean.

### Fixed
- `mox status >> log` (any command with a redirect) no longer overwrites
  the target from byte zero: standard streams are opened in streaming
  mode, so appends append.
- A FIFO or other non-regular file at a live path no longer hangs mox:
  every live read guards the file kind first and reports the path
  instead.
- `mox add` now takes the same single-writer lock as every other
  mutating command, resolves relative paths against HOME like its
  siblings, and records canonical keys for `./`-spelled paths --
  previously such a path silently split the attributes key from the walk
  key and a restrictive mode (0600) was lost on re-apply.
- `mox add-tree` refuses a missing or non-directory argument and a
  directory outside HOME (each was silently accepted before), captures
  symlinks like single `add`, reports non-regular entries as skipped, and
  rebuilds the coupling graph after a bulk add so the first commit can
  offer coupled updates.
- A symlinked live path under partial ownership is patched at its resolved
  target -- the link survives and one inode is parsed, race-guarded, and
  replaced -- instead of being silently replaced by a regular file while
  the target kept stale content.

## [0.2.0] - 2026-07-24

### Added
- Structured commit routing. A file composed by merging layers (`.toml`,
  `.json`, `.yaml`, `.ini`, gitconfig) now commits per KEY instead of per line:
  each changed key routes to the layer that defines it (`[y]`), `[p]` opens a
  picker to place it in any viable layer -- promoting a key to a less specific
  layer deletes the overrides that would shadow it on this machine -- and `[s]`
  leaves it. A placement that reaches a machine configuration beyond the one
  you chose (a promote other machines would compose) lists those configurations
  with before/after values and asks first, enumerated over the repo-wide
  configuration space so a machine revealed only by another file's overlay --
  or one whose os/arch no source names at all -- is still seen. Every routed
  edit passes the recompose-verify guard; a key derived from a secret or an
  interpolation is never routed.
- Interpolated-value edits route to the machine fact. Editing a line whose
  value came from `<machine.X>` offers `[f]` (write the fact) and `[d]` (change
  the source's `| default` instead); neither touches repo `src` with a resolved
  value.
- Interactive drift resolution in `mox apply`. A live file edited since mox
  last wrote it now asks, per file on a terminal: `[o]verwrite` (discard the
  live edit), `[c]ommit` (route the live edit back into its source, then leave
  the file in sync), `[d]iff`, `[s]kip`, or `[O]`/`[S]` for the rest. Off a
  terminal, and under `--yes`/`--dry-run`/`--force`, behaviour is exactly as
  before.
- Path scoping: `status`, `diff`, `apply`, and `commit` accept managed-file
  paths (absolute, live, or src-relative) to limit the run, with shell
  completion for managed files.
- A straddling hunk -- one spanning several sources' lines -- can be split at
  its provenance boundaries (`[x]`), each piece then routing on its own.
- Color. `mox diff` renders colorized hunks; commit prompts are colorized,
  self-explaining legends (`[y]es  [s]kip ...`). `--color auto|always|never`
  and `NO_COLOR` are honoured.

### Changed
- Managed files enumerate in a stable name order everywhere -- `status` and
  `diff` listings, `commit` prompts, generator output -- instead of the
  filesystem's directory order, which differs between APFS and ext4.
- Commit prompts are reworked around explicit keys: a routed hunk is `[y/s]`,
  an unroutable one `[s/x]`, an interpolated one `[f/d/s]`, a structured key
  `[y/p/s]`. Split is offered only where a hunk can actually be split.

### Fixed
- `mox diff` no longer fails on a generator source (`for ... into`) with
  `IntoOnNonGenerator`; it diffs the files the generator produces, as `status`
  already reported them.
- A comment or layout edit to a structured file whose overlays do not match
  this machine now routes by line and commits. Such a file composes verbatim
  from its base, but was attributed to an overlay merge -- stranding those
  edits as manual. Provenance recorded by an earlier mox is refreshed from the
  current source when it provably describes the same content, so the fix
  applies without re-running `apply` first.
- A layer only another machine's configuration reads failing to parse no
  longer aborts the whole commit with a bare error. The configuration is named
  once with the failing file, treated as unverifiable-but-pre-broken, and an
  edit that has nothing to do with it still commits; an edit that MAKES a
  configuration stop composing still rolls back.

## [0.1.6] - 2026-07-21

### Added
- The comment DSL now recognizes PowerShell and batch files: `.ps1`, `.psm1`,
  `.psd1` use a `#` marker and `.cmd`, `.bat` use `rem`, so a `# mox: when` /
  `rem mox: when` directive gates those files like any other source.

### Fixed
- `mox doctor` no longer reports a Windows-gated PowerShell module (a `.psm1`
  gated `# mox: when os=windows`) as "never-materializes". The gate is now
  parsed, so the module is correctly seen to materialize on Windows.

## [0.1.5] - 2026-07-21

### Fixed
- `mox doctor` no longer reports a tracked file as "tracked-and-ignored" when it
  is ignored only inside a `# mox: when` region (intentional per-machine
  gating, e.g. a Windows-only `*.ps1` ignored on macOS). The advisory now fires
  only for a file ignored by an unconditional rule -- one that can never apply
  under any configuration.

## [0.1.4] - 2026-07-21

### Added
- A repo-scoped ignore mechanism. Rules live in `.moxignore` (root) or
  `.mox/ignore` (both optional, merged), use gitignore syntax matched against
  the home-relative path (a file under an ignored directory is itself ignored),
  and can be axis-gated with `# mox: when` -- composed through mox's own DSL, no
  separate template language. A matching path is refused by `add`/`add-tree`
  (`add --force` overrides), never materialized by `apply`, exempt from
  `.mox-exact` pruning even under `--force`, hidden from `status`/`diff`, and
  flagged by `doctor` when a tracked source also matches. `mox init` scaffolds a
  starter `.moxignore` guarding common secret files (fully deletable), and
  `add`/`add-tree` print a non-blocking note when a file that looks like a
  secret is added.

## [0.1.3] - 2026-07-21

### Added
- `mox upgrade [<version>] [--yes]` self-updates the binary: it fetches the
  latest (or a named) release, verifies the download against the release's
  `SHA256SUMS` before unpacking it, and atomically replaces the running binary
  -- never auto-downgrading, and refusing any download it cannot verify.
- Releases now include an `aarch64-windows` (ARM Windows) binary.

## [0.1.2] - 2026-07-21

### Added
- `mox init --clone <url> --apply` clones and applies in one step, so the
  installer one-liner brings up a whole machine from scratch:
  `sh -c "$(curl -fsSL .../install.sh)" -- init --clone <url> --apply`. Without
  `--apply`, `init --clone` still stops for review first -- the safe default,
  since applying a freshly cloned repo runs its setup scripts.

## [0.1.1] - 2026-07-21

### Added
- A one-line installer (`install.sh`, `install.ps1`): it downloads the release
  binary for the host platform, verifies it against a published `SHA256SUMS`,
  and installs it, depending on nothing a fresh machine lacks (a shell, curl or
  wget, and tar). Arguments after `--` pass straight to mox, so
  `init --clone <url> --apply` installs and bootstraps a machine in one command.
  `BINDIR`, `MOX_VERSION`, and `MOX_BASE_URL` tune the install.
- Releases now publish a `SHA256SUMS` asset covering every binary.

### Fixed
- `mox mv` on a generator source now re-keys its produced-set manifest to the new
  location, so the next apply prunes the old leaves instead of orphaning them.

## [0.1.0] - 2026-07-20

Initial release. mox keeps config files in their native format and composes
per-machine output from axis overlays, with no template syntax in file bodies.
Nothing about a machine is recorded outside it.

### Composition
- Three file categories detected automatically: structured deep-merge (TOML,
  JSON, YAML, INI, gitconfig), comment-DSL code/text, and whole-file binary.
- Axis overlays via `<file>.d/` directories; most-specific axis tuple wins. An
  axis is a fact the source compares by value; a fact merely tested for presence
  (`when signing_key`) is a local conditional that classifies nothing and never
  leaves the machine. A structured file with no base and no matching overlay is
  cleanly absent, so an OS- or profile-specific file can be pure overlays.
- Comment DSL: `include`, `replace`, `append`, `prepend`, `remove`, `from`, and
  `when` regions, plus bounded `for` loops over TOML/JSON/YAML data sources with
  optional per-row `where` filters. Directives nest -- a `for` or `when` region
  body is itself a template, so nested loops and per-row conditionals compose
  natively -- and a leading whole-file `# mox: when` gate conditions whether a
  file materializes while still composing it in its native format.
- `for <var> in <source> into "<path-template>"` generators fan out to one file
  per data row at the rendered path, the source itself not materializing;
  removing a row removes its file on the next apply, snapshot-first.
- Interpolation captures `<machine.X>`, `<env.X>`, `<entry.X>`, and
  `<data.FILE.KEY>` (a committed shared scalar), with `| default` and
  left-to-right fallback chains. A `<var>.field` reference resolves against the
  named enclosing loop.
- Private layer overlays and per-machine facts (`facts.toml`), with a
  schema-driven first-run interview supporting dependent prompts.
- Secret resolution during apply via `env:`, `file://`, `op://`, `pass://`, and
  `cmd:` URIs, as a whole-line `secret` directive or a mid-line `<secret:URI>`
  capture (escape a literal `>` in the URI as `\>`).
- The bounded DSL is specified in `docs/dsl-grammar.ebnf` and locked by a
  non-feature rejection-test suite.

### Applying
- `apply` composes and writes live files with a drift guard: a hand-edited live
  file is never silently overwritten (`--force` to override), with pre-overwrite
  snapshots and `rollback`. A live file changed by another process mid-apply is
  detected right before the write and refused rather than clobbered.
- File attributes travel natively: a managed file's mode is its source file's own
  permission bits (git carries 0644 and 0755), while modes git cannot carry
  (0600, 0444), symlink targets, and `mox add --seed-once` intent are recorded in
  a generated `.mox/attributes.toml`. `.mox-exact` directories prune live entries
  mox did not write. A live file that resolves an `op://` or `pass://` secret is
  applied at 0600 automatically (unless an explicit attribute mode is set); the
  same holds for `mox export --resolved`, which also announces each secret it bakes.
- Setup scripts run every apply (guard expensive work with `mox trigger`),
  including PowerShell and axis-gated script directories; scripts see mox paths
  and facts as environment variables. `--skip-scripts` and `--dry-run` available.

### Editing back
- `commit` routes hand edits to a live file back into the right source (base,
  fragment, or data-source row) via a line-provenance map, with a privacy
  invariant that private-origin edits never reach the shared source tree.
- A shared edit is routed by simulating it against the configurations the source
  itself expresses, and by asking: `commit` synthesizes the overlay region an
  edit needs and verifies that no other configuration's output changes.
- Cross-file coupling: a changed shared token prompts to update its other
  consumers, with a persisted coupling graph and decline list.

### Lifecycle
- `init` (with `--clone`), `add`, `add-tree`, `status`, `diff`, `edit`, `mv`,
  `remove`, `export --resolved`, `snapshot`, `rollback`, `doctor`, `uninstall`,
  `sync`, `data get`, `facts`, `secret`, `trigger`. `status`, `export`,
  `doctor`, and `remove` understand generators.
- `mox doctor` reports a `never-materializes` advisory for a source that composes
  to nothing under every configuration in its axis space, which is typically a
  contradictory or mistyped whole-file gate.
- Single-writer lock on mutating commands.

[0.16.0]: https://github.com/sakakibara/mox/compare/v0.15.1...v0.16.0
[0.15.1]: https://github.com/sakakibara/mox/compare/v0.15.0...v0.15.1
[0.15.0]: https://github.com/sakakibara/mox/compare/v0.14.0...v0.15.0
[0.14.0]: https://github.com/sakakibara/mox/compare/v0.13.1...v0.14.0
[0.13.1]: https://github.com/sakakibara/mox/compare/v0.13.0...v0.13.1
[0.13.0]: https://github.com/sakakibara/mox/compare/v0.12.4...v0.13.0
[0.12.4]: https://github.com/sakakibara/mox/compare/v0.12.3...v0.12.4
[0.12.3]: https://github.com/sakakibara/mox/compare/v0.12.2...v0.12.3
[0.12.2]: https://github.com/sakakibara/mox/compare/v0.12.1...v0.12.2
[0.12.1]: https://github.com/sakakibara/mox/compare/v0.12.0...v0.12.1
[0.12.0]: https://github.com/sakakibara/mox/compare/v0.11.0...v0.12.0
[0.11.0]: https://github.com/sakakibara/mox/compare/v0.10.0...v0.11.0
[0.10.0]: https://github.com/sakakibara/mox/compare/v0.9.0...v0.10.0
[0.9.0]: https://github.com/sakakibara/mox/compare/v0.8.0...v0.9.0
[0.8.0]: https://github.com/sakakibara/mox/compare/v0.7.1...v0.8.0
[0.7.1]: https://github.com/sakakibara/mox/compare/v0.7.0...v0.7.1
[0.7.0]: https://github.com/sakakibara/mox/compare/v0.6.0...v0.7.0
[0.6.0]: https://github.com/sakakibara/mox/compare/v0.5.0...v0.6.0
[0.5.0]: https://github.com/sakakibara/mox/compare/v0.4.0...v0.5.0
[0.4.0]: https://github.com/sakakibara/mox/compare/v0.3.0...v0.4.0
[0.3.0]: https://github.com/sakakibara/mox/compare/v0.2.0...v0.3.0
[0.2.0]: https://github.com/sakakibara/mox/compare/v0.1.6...v0.2.0
[0.1.6]: https://github.com/sakakibara/mox/compare/v0.1.5...v0.1.6
[0.1.5]: https://github.com/sakakibara/mox/compare/v0.1.4...v0.1.5
[0.1.4]: https://github.com/sakakibara/mox/compare/v0.1.3...v0.1.4
[0.1.3]: https://github.com/sakakibara/mox/compare/v0.1.2...v0.1.3
[0.1.2]: https://github.com/sakakibara/mox/compare/v0.1.1...v0.1.2
[0.1.1]: https://github.com/sakakibara/mox/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/sakakibara/mox/releases/tag/v0.1.0
