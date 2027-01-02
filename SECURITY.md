# Security

## Supported versions

| Version | Zig | Security and data-loss fixes |
| --- | --- | --- |
| 0.16.x | 0.17 | Yes |
| 0.15.x | 0.17 | Yes, through the date in the README's [Compatibility](README.md#compatibility) section |
| 0.14.x | 0.16 | Yes, through the date in the README's [Compatibility](README.md#compatibility) section |
| 0.13.x | 0.16 | Yes, through the date in the README's [Compatibility](README.md#compatibility) section |
| 0.12.x | 0.16 | Yes, through the date in the README's [Compatibility](README.md#compatibility) section |
| Earlier | | No |

## Reporting a vulnerability

Report it privately: on this repository's Security tab, choose "Report a
vulnerability". Please do not open a public issue for it.

A vulnerability is a way for input mox does not control - a source
repository someone else wrote, a package manager's output, a downloaded
release, or a file already on the machine - to make mox read, write, or
run anything its documentation does not describe, send anything off the
machine, or run without bound. Data loss is mox destroying or silently
corrupting a file it manages, a file it was not asked to touch, or its
state directory.
