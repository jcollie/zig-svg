<!--
SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
SPDX-License-Identifier: MIT
-->

# Contributing to zig-svg

Issues and pull requests go to the Tangled mirror,
<https://tangled.org/jcollie.dev/zig-svg>. The README says where else the
repository lives.

## Tools

The project builds with Zig 0.17. Everything else — resvg, Inkscape, the test
font, `reuse`, `zon2nix` — comes from the Nix flake:

```console
$ nix develop
```

`zig build test` needs only a Zig 0.17 on `PATH`. The checks against other
renderers need the rest.

## Before sending a change

CI runs these, and a change has to pass all of them:

```console
$ zig fmt --check . --exclude zig-pkg
$ reuse lint
$ zig build test --summary all
$ zig build oracle && python3 tools/check_oracle.py tests/oracle zig-out/oracle
$ zig build check-sanitizer
$ zig build check
$ zig build fuzz-run -- --seconds 60
$ zig build fuzz-run -- --alloc-fail --seconds 30
$ nix develop .#browser -c python3 tools/check_browser.py
```

While working on one thing, `zig build test -Dtest-filter=sanitizer` runs only
the tests whose names hold that word.

A change in behavior comes with a test that fails without it.

## Layout

- `src/document.zig` reads a document, and `src/raster.zig` draws it. The other
  files in `src` are each one part of SVG.
- `src/sanitizer.zig` writes a document afresh with only what is allowed in it.
- `src/sandbox.zig` renders, or sanitizes, in a process that can do nothing else.
- `tests/oracle` holds documents drawn here and by resvg, and compared.
- `tests/sanitize` holds attacks, and what each has to become.
- `GLOSSARY.md` says what the project's words mean, and `docs/adr` why some
  things are the way they are.

## Changing the sanitizer

Adding a name to an allowlist is a claim that no value of it can run or fetch
anything in any browser. Say why in the change.

A new way past a sanitizer goes into `tests/sanitize` as `NAME.svg`, asking for
`/hit/NAME` when it works. `zig build check-sanitizer -- --update` writes what
it becomes into `NAME.clean.svg`. Read that file before committing it: from
then on it is what is right.

## Dependencies

`build.zig.zon.nix` is generated from `build.zig.zon` and committed. Regenerate
it after changing a dependency:

```console
$ nix develop -c zon2nix --17 --nix=build.zig.zon.nix build.zig.zon
```

## Conventions

- American English spelling, in prose, comments and identifiers alike.
- Doc comments are the API documentation, which is published from them.
- Versions follow [Semantic Versioning](https://semver.org/). Between releases
  `main` is at the next version with a `-dev` suffix.
