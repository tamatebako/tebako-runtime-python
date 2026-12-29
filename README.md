# tebako-runtime-python

Builds and publishes the prebuilt tebako CPython runtime packages
(`tebako-runtime-<tebako-version>-<python-version>-<triplet>[.exe]`) that
the tebako bootstrap/shim resolves at press/run time. Modeled on
[tebako-runtime-ruby](https://github.com/tamatebako/tebako-runtime-ruby).

The package-name spelling is era-gated
([tebako#716](https://github.com/tamatebako/tebako/issues/716)): tebako
lines **>= 0.3.0** compose
`tebako-runtime-<tebako-version>-python-<python-version>-<triplet>` — a
`python` language segment joins the name — while the **<= 0.2.x** lines
are immutable (sha256-pinned in the live registries) and keep the
lang-less spelling forever. The gate keys on the tebako version of the
run at hand, never on a repo-wide flag: the build workflow computes a
`lang_infix` output from that version and every compose site threads it,
and the release adapter's `lang_name` hook reads the same run version off
`TEBAKO_VERSION`, so a catalog or mop-up re-run of an old line keeps
composing old-era names even after the flip lands. Tooling that parses
artifact names (the boot smoke's line parse, the release gem) accepts
both spellings.

**Status: live.** Releases (`v*`) publish the per-platform runtime
packages (latest line: `v0.1.x`); consumers pin them by `contract.yml` +
the registry. The full chain — fetch/verify → configure/make → driver
link → env-image pack → packaging → provenance gate → boot smoke — is
implemented in `build/lib/tebako_python_builder/` and wired into CI
(`build-*.yml` × 4 over `_build-platform.yml`, the ruby factory's
coordinator shape; `publish.yml` carries the release orchestration —
the machinery itself is the tebako-release gem, pinned at contract.yml's
`release_tooling`). The matrix is green end to end —
linux-gnu / linux-musl / macos (x86_64 + arm64) and windows-ucrt64.
A windows/arm64 leg (windows-11-arm + msys2 clangarm64) is wired but
disabled until the product publishes its link unit and the owner arms
its serving variable (the matrix grammar section below). The
boot smoke asserts imports of json/ssl/zlib off the mounted image, the
dlopen extension path, and the `TEBAKO_MOUNT_ROOT` 65/78 parity cases
on POSIX, and on windows the materialize boot (spec 17 §7) + bare +
named-error trio (65/69/78) + the self-containment proof (the
`alias-closure` scenario: the pair's static import table is
system-only, the image declares exactly its non-system PE closure as
`library_aliases:`, and every boot runs with PATH scrubbed to the
Windows system directories), the declared spawn surface
(`--tebako-entry pip|pip3`, read back from the packed image) on every
leg, plus
the symbol-provenance gate everywhere.

## The driver is linked into the interpreter, not wrapped

Python runtimes ship the spec-17 driver **linked into the `python3`
executable** (the ruby pattern), not the java-style wrapper exe
(spec 29).

Rationale:

- The wrapper pattern exists for runtimes that arrive as third-party
  binaries we cannot relink (openjdk). CPython here is **source-built by
  us** — [tamatebako/python](https://github.com/tamatebako/python)
  publishes the verified source tarballs and this factory compiles them —
  so the link step is ours, and the driver goes inside the exe: one
  process, no wrapper layer, no second argv/env contract.
- The boot/exit-code contract is then *literally* the ruby driver's:
  `TEBAKO_RUNTIME_IMAGE` handoff, `TEBAKO_MOUNT_ROOT` redirect with exit
  65 (malformed) / 78 (ungranted), the same named errors. Parity is
  assertable in tests against the ruby driver's contract suite where the
  cases overlap.
- CPython is relocatable via `PYTHONHOME`/`PYTHONPATH` — the
  [relocation probe](https://github.com/tamatebako/python/blob/main/docs/relocation-probe.md)
  built the pinned lines and verified a moved
  tree resolves stdlib + ssl against the relocated prefix with **zero
  patches**. The fs TU sets `PYTHONHOME` from the driver's effective
  mount root at boot; the interpreter itself is never patched.
- Contract 2 from day one: this factory has no contract-1 era (no merged
  env+app images, no embedded incbin image). The env image is always the
  standalone `.tfs` the driver mounts from `TEBAKO_RUNTIME_IMAGE`.

## The unpatched interpreter: preload shim + re-exec

The architectural difference from ruby: tamatebako/python's zero-patch
contract means CPython's own libc file IO **cannot see the driver's
mounts** (ruby carries patch literals that reroute its IO; python does
not). Visibility is spec 22's tier-1 preload interposition, composed by
`build/resources/tebako_python_main.c` (the fs TU, which replaces
`Programs/python.o` in the interpreter link) in two process
incarnations:

1. The **first** incarnation boots the driver in-process
   (`tebako_driver_boot`): mounts the env image from
   `TEBAKO_RUNTIME_IMAGE` and every `--tebako-image` payload triple,
   verifies the image's layout card (`lib/tebako/layout.yaml`), applies
   the jail, rewrites argv to the resolved entry, and arms the
   preload-shim injection env from the layout grant. A preload library
   binds only at exec, so —
2. when the boot mounted anything, `main` **re-execs itself** with the
   rewritten argv and the driver-armed env (`LD_PRELOAD` /
   `DYLD_INSERT_LIBRARIES` + `TEBAKO_PRELOAD_SHIM` +
   `TEBAKO_TFS_MOUNTS`, sentinel `TEBAKO_PYTHON_BOOTED`). The shim's
   constructor re-mounts the serialized mount table in the child; the
   child skips the boot and runs the interpreter, whose libc IO the shim
   now serves from the VFS.

The macOS entitlement plane of that re-exec (tebako#1117): the
hardened runtime strips `DYLD_INSERT_LIBRARIES` at launch unless the
exe carries `com.apple.security.cs.allow-dyld-environment-variables`
— so `ci/runtime.entitlements` carries it, and
`ci/macos-sign-notarize-runtime.sh` asserts it embedded by key name
(no runner can police the class at exec time: macOS 15's dyld
tolerates the omission; macOS 14 strips — the tebako-runtime-r#5
class, whose python symptom is `No module named 'encodings'`). The
mechanism determination, and why the omission never fired while every
published python runtime shipped unsigned, is recorded in
`docs/build-chain.md`.

`PYTHONHOME` is set env-first — `TEBAKO_MOUNT_ROOT` when set-and-
nonempty, else `tebako_mount_point()` (the ruby factory's era-2 rbconfig
pattern: the driver's ffi mount point is fixed before the windows
materialize tier rewires `TEBAKO_MOUNT_ROOT` to the extracted env tree,
so the baked value alone would strand the interpreter) whenever an env
image is named; an inherited `PYTHONPATH` rides along (the ruby runtime's
`RUBYLIB` parity). A **bare exe** (no `TEBAKO_RUNTIME_IMAGE`) is dev
mode: `PYTHONHOME` stays untouched and getpath resolves from the exe's
own path — the stdlib is image-resident, so a bare exe is NOT a working
interpreter (the boot smoke asserts this contract honestly: non-zero
exit, the driver's warning on stderr).

Named exits are the driver's, surfaced unmodified: 65
(`TEBAKO_MOUNT_ROOT` malformed), 78 (ungranted override, or an env image
with no `preload_shim` grant — an unpatched CPython would boot blind),
74 (re-exec failure), 69 (windows with a mounted image whose env image
grants no windows boot tier — see the windows boundary below).

## The extension set (v1 hermetic core)

`Modules/Setup.local` pins the deterministic contract
(`PythonBuild::STATIC_MODULES` / `DISABLED_MODULES`):

- **Static, in the exe:** `_ssl`, `_hashlib` (both against static
  openssl), `zlib`, `binascii` (static zlib) — their deps bind via the
  link unit's Mlibs rewrites — plus `_sqlite3` on POSIX, against the
  vendored static sqlite (`SqliteVendor` — contract.yml's `sqlite:`
  pin). The vendored provisioning lifts the v1 `_sqlite3` disable
  (issue #120): the image always stages the pure-python `sqlite3`
  package, so a disabled extension surfaced as
  `ModuleNotFoundError: '_sqlite3'` on every shipped platform. Vendored
  rather than toolchain-resolved because the tpkg-builder containers
  ship no sqlite dev archive and macOS's SDK offers only a dynamic
  libsqlite3 (a runtime dependency the audience rule forbids).
- **Disabled:** `_bz2`, `_lzma`, `_ctypes_test`, `readline`,
  `_curses`, `_curses_panel`, `_gdbm`, `_dbm`, `nis`, `_tkinter`,
  `_uuid` — the host-asymmetric extensions, plus `_ctypes` on POSIX
  (and `_sqlite3` on windows-msys until the ucrt64 sqlite provisioning
  lands). Their python sides (`test/`, `idlelib`, `tkinter`/`turtle`)
  are pruned from the image: the runtime answers "no such module" by
  absence, never by a broken import.
- **Re-enabled on windows-msys:** `_ctypes` — windows payloads reach
  host DLLs through ctypes; upstream's libffi detection builds it
  against the ucrt64 libffi package with no source patch, and Mlibs'
  `MODULE__CTYPES_LDFLAGS` rewrite binds libffi statically (a shared
  `libffi-*.dll` would break the audience rule). The `.pyd` rides the
  image's `lib/` (the nt platstdlib — the windows boundary above).
- **Everything else** configure detects rides the image as dynamic
  extensions in `lib-dynload` (`lib/` on windows), mounted with the
  stdlib.

## The windows-msys configure shape

Two upstream-source facts shape the msys build's socket-timeout behavior
(`Modules/socketmodule.c`, `Include/internal/pycore_fileutils.h`):

- **The wait backend.** CPython's socket-timeout wait engine
  (`internal_select`) prefers `poll()` whenever `HAVE_POLL` is defined,
  and on mingw-w64 the generic `AC_CHECK_FUNC(poll)` probe passes
  against the CRT's `poll()` emulation. In the driver-linked runtime
  that backend failed every positive-timeout socket operation — pip's
  vendored urllib3 connect (`settimeout(15)`) surfaced instantly as
  `[WinError 10035]` while blocking-mode sockets worked — so the msys
  leg passes `ac_cv_func_poll=no` into configure
  (`PythonBuild#configure_env`): `HAVE_POLL` stays undefined and the
  engine compiles the winsock-select shape the MSVC platform has always
  shipped (`select.poll` absent — also the python.org windows shape).
- **The selectability gate.** With `HAVE_POLL` undefined,
  `IS_SELECTABLE` falls to `_PyIsSelectable_fd(fd) || timeout <= 0`, and
  upstream guards the "any socket fd can be select()-ed" `(1)`
  definition with `_MSC_VER` alone — under gcc it degrades to the POSIX
  `fd < FD_SETSIZE` check, which a WSA `SOCKET` handle (an opaque value
  far past `FD_SETSIZE` in any real process) fails, so
  `internal_connect` never waits at all and every positive-timeout
  connect dies instantly with the same `10035`. The source factory
  widened the guard to `MS_WINDOWS` (the `pycore_fileutils_msys`
  patch), and `PythonBuild#gate_msys_socket_selectability` refuses to
  build a windows runtime from a source release predating it — a named
  error at extract time, never a leg that reds later at the boot smoke.
  Both halves are required; the boot smoke's `socket-timeout` scenario
  (`tools/socket_probe.py`) pins the connect modes per build (blocking
  urlopen, positive-timeout `create_connection`, raw non-blocking
  `connect_ex` + select-wait), and runs under any interpreter for
  comparison, including a plain msys2 python.

## The -E flag on windows

`-E`/`-I` make getpath ignore the environment — the only channel the
windows materialize tier's rewired runtime root rides (`PYTHONHOME`,
set by the fs TU from the driver's effective root). Under `-E` the boot
falls back to the baked prefix (`A:/t`), finds no stdlib on the host,
and dies on the encodings import (`stdlib dir = 'A:\t\Lib'`); POSIX
never hits this (the preload shim serves the VFS at the baked root
path, so `-E` boots there). The fs TU therefore refuses `-E`/`-I` in
the handed-off argv on the materialize tier — exit 2, the mechanism
named on stderr — instead of the cryptic init death. Environment
hygiene for a tebako runtime invocation belongs to the invoking shell.

## site-packages and pip

The env image ships the stdlib plus a **declarative site-packages
whitelist** (`build/site-packages.yml`; v1 keeps `pip` only, with its
dist-info — pip's `importlib.metadata` self-check reads it). pip reaches
the staged site-packages via `make install`'s ensurepip on POSIX and via
an explicit bundled-wheel placement on msys (the install's `--root`
rebase drive-strips the build-tree prefix — `PythonBuild#place_pip`).
Anything else the install staged is pruned at image assembly.

**The pip form is `tebako run python:pip`** (or a `python:pip` shim
registered by `tebako install python:pip`); `python3 -m pip` stays the
plain-interpreter spelling. The image ships its own console scripts at
`/bin/pip` and `/bin/pip3`, generated at assembly from the INSTALLED
pip's metadata (`site-packages/pip-*.dist-info/entry_points.txt`, the
distribution's own `console_scripts` declaration —
`ConsoleScripts`) rather than copied from `make install`'s `bin/`: the
ensurepip scripts' shebangs spell the build-tree interpreter (dead host
paths in any mounted layout), and the msys leg installs pip without
ensurepip at all. The generated script's shebang names the in-image
convention path (`<mount_root>/bin/python3`), never a host interpreter;
the driver never consults it — spec 17 §1 composes
`[interpreter, <resolved in-image path>, user args…]`, so the
interpreter running the console script is the runtime exe itself.

The scripts are the runtime's declared **spawn surface**
(`provides.entrypoints` in the image's L1 manifest, spec 30 §2 /
spec 07 §10): exactly one `{name, path: /bin/<name>}` per staged
script, rendered from the staged `bin/` inventory and read back in both
directions at assembly — every staged script is declared, every
declaration is held (`ImageBuilder#verify_spawn_surface`). The boot
smoke reads the declaration back out of the packed image with the tfs
CLI and boots `--tebako-entry pip --version` / `pip3 --version` on the
shipped pair, plus an undeclared name (the driver's named exit 65).
`python3`/`python` are deliberately NOT declared: an entry is run BY
the interpreter as a source file, so a binary alias would be parsed as
Python — the bare engine form (`tebako run python`) is the
interpreter's own surface.

## The windows boundary

The windows leg (ucrt64, `--enable-shared` — issue 40's answer: on PE a
loadable module cannot carry undefined symbols, so the extensions link
`libpython<X.Y>.dll`; the ruby factory ships the same shape) boots
through the **materialize tier** (spec 17 §7): the env image declares
`windows_boot: materialize`, so on a mounted boot the driver extracts
every image to a host tree under the exec cache, rewires
`TEBAKO_MOUNT_ROOT` to the extracted env tree, and the interpreter runs
off plain host files — there is no preload tier on windows. A mounted
boot whose env image grants no windows boot tier still exits **69** with
a named error. The shared build ships
the DLL as a `<package>.dll` release facet (the release manifest's
`dll.install_as` names the PE spelling the store materializes beside
the exe), and the mingw support set (libgcc/libwinpthread) is
statically linked into the runtime's own PE modules — a bare machine
installs nothing.

**The pair is self-contained at process start.** The CPython core's
builtin `_locale` references gettext, and upstream's
`AC_CHECK_LIB(intl, textdomain)` prepends `-lintl` to `LIBS` — the
import-library spelling, which bound `libintl-8.dll` into
`libpython3.14.dll`. Nothing on a bare windows machine provides it, and
the OS loader resolves the import **before any driver code runs**, so
no boot-time mechanism (not the alias pass, not the materialize tier)
can supply it; the pair exited 127. `PythonBuild` rewrites the
generated Makefile's `LIBS` line to the static archives
(`libintl.a` + `libiconv.a` + `libcharset.a`, resolved from the msys
toolchain — the same static-bind rule as libffi), so the pair's import
table is Windows system DLLs only. `SupportDlls` fails the build by
name if a dynamic member ever returns.

**The image's extensions ride the image, beside their `.pyd`.** The
`.pyd` modules load at import time, so their non-system imports ride
the env image: `SupportDlls` walks the PE closure of the runtime pair +
every `.pyd`/`.dll` in the assembled image, stages each non-system
member into the image's `lib/` next to the extension modules
(`_decimal` → `libmpdec-4.dll` → `libgcc_s_seh-1.dll` /
`libwinpthread-1.dll`; `_zstd` → `libzstd.dll`), and the manifest
declares exactly those names in `library_aliases:` (spec 03 §2.5). The
placement is what binds: CPython loads a `.pyd` with
`LOAD_LIBRARY_SEARCH_DEFAULT_DIRS | LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR`
(the bpo-36085 hardening), so the extension's own directory is
searched and PATH is not — the v0.3.2 run's `import _decimal` failure
with the DLLs under `bin/` and PATH-led proved that distinction. The
driver still materializes the declared set and leads PATH with it
(visible as the declaration read-back). A member the toolchain does not
hold is a named build error (131), never a consumer's 126/127.

`tools/boot_smoke` proves both scopes at build time: the
`alias-closure` scenario re-reads the packed image's manifest, walks
the imported bytes against the declared set, and boots the pair with
PATH scrubbed to the Windows system directories (no mingw/msys
directory) while importing `_decimal` and `_zstd` — each windows boot
in the smoke runs under that hostile PATH.

## The artifacts (per version × triplet)

The publish layout mirrors tebako-runtime-ruby's current shape (its
issue-139 layout from day one — **no legacy monolith-only mode**):

- `tebako-runtime-<tebako>-[<lang>-]<python>-<triplet>[.exe]` — the interpreter:
  `python3` with the spec-17 driver linked in (the fs TU as `main`).
- `tebako-runtime-<tebako>-[<lang>-]<python>-<triplet>.tfs` — the env image:
  stdlib + lib-dynload + the whitelisted site-packages + the console
  scripts at `/bin/pip`, `/bin/pip3` (the declared spawn surface) + the
  windows support DLLs beside the `.pyd` files in `lib/` (the modules'
  PE import closure, declared as `library_aliases:`) + the
  preload
  shim (POSIX — REQUIRED here: the unpatched interpreter cannot read its
  own mounted image without it, so a missing shim is a hard build error,
  never the ruby factory's degrade) + the layout card
  (`lib/tebako/layout.yaml`: era 2, `mount_root_override` granted,
  `preload_shim` path) + the L1 payload manifest
  (`__tpkg__/manifest.yaml`, carrying `provides.entrypoints` and, on
  windows, `library_aliases`). Packed by
  `tfs mkimage` (the limnifs
  writer — the current default format; a build-time factory tool, never
  a runtime dependency of the shipped package).
- `<package>.manifest.json` — the package shard: the manifest entry
  (`tebako_version` / `contract_era` / `contract_version` /
  `python_version` / `platform` / `filename` / `sha256` / `size_bytes` /
  `mount_root` / `image_layout` / `built_from`), plus the additive
  `image` key and, when the sidecars are present, `abi` (the build's own
  EXT-SUFFIX stem — exactly the string native-extension wheels pin) and
  `dll` (windows shared builds only; see the windows boundary).
- `<package>.abi` / `<package>.contract.yaml` — the builder-emitted
  sidecars the shard folds in (the era-2 provenance card:
  `contract_era` / `mount_root` / `image_layout` / `built_from`).
- `<asset>.sha256` — the checksum sidecar next to every payload asset,
  in the tebako store's trust-anchor shape (`"<sha256>  <filename>\n"`).
- Derived conveniences: the monolithic `manifest.json` and `SHA256SUMS`
  are **never release assets** (spec 13 §2a): the per-package shards +
  the asset listing are the index, and consumers derive the monolith
  shape client-side (`tebako-pkg release-index`).

## The flow

```
tamatebako/python release          tamatebako/tebako release
tfs-python-<v>-src.tar.gz          link-unit-<ver>-<pid>.tar.gz
+ <asset>.sha256 (trust anchor)    (spec-17 driver + tfs + closure)
        |                                   |
        v                                   v
   fetch + verify  ────────►  link the driver into python3
        configure && make (relocatable; per-triplet toolchain)
                        |
                        v
        assemble env layout (stdlib + lib-dynload + pip + shim
        + layout card + L1 manifest)
        pack <package>.tfs  (tfs mkimage — limnifs writer)
                        |
                        v
        provenance gate (ci/check_symbol_provenance.sh)
        boot smoke (tools/boot_smoke: imports off the mounted image,
        dlopen ext path, TEBAKO_MOUNT_ROOT 65/78 parity, bare-exe
        contract)  →  publish (the tebako-release gem's uploader)
```

Both inputs are **published release artifacts**, consumed by pin from
`contract.yml` — never source checkouts of sibling repos (prebuilt
artifacts flow downward).

## Matrix grammar

Same grammar as the ruby factory. Eight env rows: every (python × env)
cross
of the catalog under the dispatch filters
(`python_filter=full|tidy|catalog|<list>`, `platform=all|windows|
linux-gnu|linux-musl|macos`, `arch_filter=all|x86_64|arm64`).

| os | arch | host | container (ghcr.io/tamatebako/…) | link-unit pid |
|---|---|---|---|---|
| linux-gnu | x86_64 | ubuntu-22.04 | tpkg-builder-x86_64-linux-gnu | linux-gnu-x86_64 |
| linux-gnu | arm64 | ubuntu-22.04-arm | tpkg-builder-aarch64-linux-gnu | linux-gnu-arm64 |
| linux-musl | x86_64 | ubuntu-22.04 | tpkg-builder-x86_64-linux-musl | linux-musl-x86_64 |
| linux-musl | arm64 | ubuntu-22.04-arm | tpkg-builder-aarch64-linux-musl | linux-musl-arm64 |
| macos | x86_64 | macos-15-intel | — (runner-native) | macos-x86_64 |
| macos | arm64 | macos-15 | — (runner-native) | macos-arm64 |
| windows (ucrt64) | x86_64 | windows-2022 | — (runner-native) | x86_64-windows-gnu |
| windows (clangarm64) | arm64 | windows-11-arm | — (runner-native) | aarch64-windows-gnu (not yet published — see below) |

Containers come from
[tebako-ci-containers](https://github.com/tamatebako/tebako-ci-containers)
(the `tpkg-builder-<triplet>` family; windows/macOS are runner-native by
design). The linux legs **docker-run** the image per step (the
alpine-based musl image cannot host node actions, so no job-level
`container:`). The version catalog lives in `contract.yml` (the SSOT),
the env vocabulary in `.github/matrix.json` — versions, tags, and SHAs
never appear in workflow YAML.

### The windows/arm64 leg — wired, publish-gated OFF

The second windows row rides the `windows-11-arm` hosted runner and
msys2's native **clangarm64** environment (triple
`aarch64-w64-mingw32`; the x64 legs stay on ucrt64 unchanged). The leg
cannot serve a release yet, and two gates keep that honest:

1. **The artifact gate (every run).** A build consumes the driver stack
   from the pinned `link_unit_release` — and no tamatebako/tebako
   release publishes an arm64 windows link unit yet
   (`link-unit-<version>-aarch64-windows-gnu.tar.gz`; today's releases
   ship `x86_64-windows-gnu` only). The matrix planner skips the leg
   with a loud note naming the exact missing asset — the factory never
   builds the driver stack from source. When a product release
   publishes the unit, the leg builds automatically in build CI
   (push/PR/dispatch), natively, boot smoke included.
2. **The publish gate (publish runs only).** A green build still does
   not serve: `publish.yml`'s plan and release audit exclude
   windows/arm64 until the repository variable
   `TEBAKO_SERVE_WINDOWS_ARM64` is `true`. The gate derives the
   publish matrix and the audit expectations from the same walk, so a
   gated leg cannot half-serve a release.

The package name rides the product's reserved release-asset spelling
(`windows-ucrt-arm64` — the `aarch64-windows-ucrt` triplet, which the
product parses but rejects in served payload manifests until the
platform ships).

## contract.yml — the pins

- `contract_version: 2` — the bootstrap ↔ runtime contract (spec 17
  grammar). Floored at 2 by the schema: no contract-1 era exists here.
  Bump rules mirror the ruby factory's (+1 in lockstep with the
  compiled-in `TEBAKO_CONTRACT_VERSION`, same commit — enforced by the
  driver-source parity arm of `scripts/check_contract.rb`).
- `container_version: "v1"` — the tpkg-builder tag line. Per-leg digest
  pinning is a follow-up.
- `link_unit_release: "v2.3.2"` — the tamatebako/tebako release whose
  prebuilt link unit the legs consume (the v2.3 arc: spec-30 dispatch,
  shim routing, the spec-29 wrapper driver, the dup-class interpose +
  the aarch64 dup2 repair; NEVER pin v2.3.1 — it published without the
  linux-arm64 units).
- `source_release: "v0.2.0"` — the tamatebako/python source release pin
  (v0.1.0's set plus 3.11.16).
- `python:` — the version catalog (`catalog` / `full` / `tidy` sets),
  mirroring tamatebako/python's `versions.yml`. **Flavor lines** ride the
  version string, never a new selector axis (spec 28 §8's truffleruby
  native/jvm precedent): the grammar is `x.y.z` with an optional SINGLE
  flavor suffix — `-jit` (CPython's experimental copy-and-patch JIT,
  `--enable-experimental-jit`, PEP 744, 3.13+) or `-ft` (the free-threaded
  build, `--disable-gil`, PEP 703, officially supported from 3.14, PEP
  779). Both flavors build the same pristine source with a different
  configure-time ability and publish as sibling lines
  (`tebako-runtime-<tebako>-[<lang>-]3.14.7-ft-<triplet>`). Flavor lines
  sit in `catalog`/`full`, never `tidy` (the smoke set stays minimal).
  The two flavors never combine: upstream rejects
  `--enable-experimental-jit` with `--disable-gil` (3.14 configure
  `AC_MSG_ERROR`; 3.15 `AC_MSG_WARN` "does not work correctly",
  GH-133171), so the grammar rejects `-jit-ft` / `-ft-jit` by name at
  parse (exit 109).
  - **JIT lines** (`3.13.15-jit`, `3.14.7-jit`, `3.15.2-jit`,
    `3.15.3-jit`) publish capability token `jit`. The exact-major LLVM
    toolchain + host python ≥ 3.11 the stencil regen needs are
    **build-time-only** — the shipped runtime gains no system dependency.
    CI provisions them per leg (`ci/provision_jit_toolchain.sh` in the
    containers, `brew install llvm@N` on macos) from the matrix's
    `jit_llvm` plan value (3.13 → 18, 3.14 → 19, 3.15 → 21), and the
    build gate re-verifies the major against the extracted source's
    `Tools/jit/_llvm.py` (3.15 spells it as the quoted string
    `_LLVM_VERSION = "21"`; the gate accepts both spellings). CPython
    3.15's `Tools/jit/_dwarf.py` also requires `llvm-objdump` and
    `llvm-dwarfdump`, which the gate resolves alongside clang and
    llvm-readobj. A drifted plan table is a named build error, exit 113.
    Jit legs are linux-gnu + macos only: CPython's JIT target whitelist
    (`Tools/jit/_targets.py`) rejects `*-linux-musl` and admits MSVC
    windows only, so the matrix engine skips those combinations with a
    loud note (a musl/mingw enablement patch would belong to
    tamatebako/python, not this factory). The 3.15 jit line is also
    skipped loudly on `macos/x86_64`: LLVM 21 ships no official
    macOS-X64 prebuilt (`llvm/llvm-project` publishes Linux and
    macOS-ARM64 LLVM 21.x binaries only) and Homebrew has no x86_64
    macOS `llvm@21` bottle, while a source build exceeds the job timeout
    — a factory provisioning gap (`PythonVersion::JIT_TOOLCHAIN_GAPS`),
    named in the matrix note and here rather than silent.
  - **Free-threaded lines** (`3.14.7-ft`, `3.15.3-ft`) publish capability
    token `free_threaded`. The suffix is `-ft`, not CPython's ABI tag `t`
    (`3.14.7t`): the release line follows spec 05 §5's `-label`
    component grammar, while the `t` stays in the ABI facet — the stdlib
    directory is `lib/python<X.Y>t` (`3.14t`), `sysconfig.get_config_var`
    tells the EXT_SUFFIX stem (`cpython-314t-…`), and the manifest's
    `abi_line` is `3.14t` (a native-extension payload pins the matching
    `abi`, not the GIL build's). They build with `--disable-gil` and
    explicit `--with-mimalloc` (configure requires mimalloc for
    `--disable-gil`); `sys._is_gil_enabled()` follows `PYTHON_GIL=0/1`
    at run time. The catalog opens the officially supported lines (3.14
    and the 3.15 tip); 3.13's experimental free-threaded preview is
    accepted by the grammar floor but not opened as a line. Ft legs are
    POSIX (linux-gnu, linux-musl, macos); windows is skipped loudly —
    CPython's free-threaded Windows build is MSVC-only upstream and the
    windows-msys (mingw) source series carries no free-threaded arm.

**Selecting and comparing a flavor line.** Version ordering is
`tpkg::versions::compare`'s (spec 05 §5, the single owner): a plain
component ranks above a suffixed one and two suffixes order
lexicographically, so `3.14.7 > 3.14.7-jit > 3.14.7-ft` — a flavored
line never silently outranks its plain twin in a newest-satisfying pick.
A flavor line is selected by an **exact pin**, which names the line and
never compares: `TEBAKO_PYTHON_VERSION=3.14.7-ft` (the
`TEBAKO_<TOOL>_VERSION` env tier of the version chain), the nearest
`.tebako-tools.yaml` / `~/.tebako/config.yaml` `version:` pin, or a
payload's exact manifest constraint (`constraint: "= 3.14.7-ft"`). A
pure-language `runtime_requirement` range matches the line's
`language_version` (the base version), so it resolves to the plain twin;
a native-extension payload declares `implementation: cpython`, the ABI
line (`~> 3.14.0`) and the runtime's `abi` string
(`cpython-314t-…` for the free-threaded build).

## Layout

- `VERSION` — the package version: package names and the release tag
  follow it (`v$(cat VERSION)`). `0.0.0` was the never-published
  placeholder; the real line opened at 0.1.0.
- `contract.yml` + `schema/` — the pins and the version catalog, and
  their JSON Schema; `scripts/check_contract.rb` validates (CI),
  including the driver-source parity arm (contract.yml ↔ the tebako
  driver's compiled-in contract version).
- `scripts/versions` — emits the catalog / resolves the dispatch filter
  grammar / reads the pins (contract.yml is the SSOT).
- `scripts/compute_matrix.rb` — the matrix engine
  (`--format matrix|env|pythons`): catalog × env vocabulary under the
  dispatch filters → the leg matrix (with `host_id`, `flavor`, and
  `jit_llvm` for the jit lines), the env/python expectation rows
  `publish.yml` later asserts. Flavor/platform gaps (jit on musl/windows,
  3.15-jit on macos/x86_64, free-threaded on windows) are loud skips
  whose reasons flow from `PythonVersion`.
- `scripts/release_adapter.rb` — this factory's tebako-release
  declaration: repo identity, the python_version manifest key, and the
  policy seam (capabilities — `jit` / `free_threaded` — the windows
  libpython DLL facet, the line grammar) delegated to `PythonVersion`. The machinery itself — the
  byte-immutable uploader, the no-fold signer, the audit — lives in the
  tebako-release gem (tamatebako/tebako-release-tooling, pinned at
  contract.yml's `release_tooling`); each leg's publish job runs its
  `tebako-release upload` / `tebako-release sign`, and `publish.yml`'s
  release job drives the audit per platform with the
  `EXPECTED_ENV_MATRIX`/`EXPECTED_PYTHON_MATRIX` rows.
- `tools/build_runtime` — the build entry point (fetch → verify → build
  → link → pack → package → sidecars).
- `tools/boot_smoke` — the post-build acceptance gate (16 scenarios):
  stdlib + ssl + zlib imports off the mounted image, the dlopen
  extension path, the `TEBAKO_MOUNT_ROOT` 65/78 parity cases, the
  bare-exe dev-mode contract, the `jit` flavor probe (a jit line
  reports the JIT capability under `PYTHON_JIT=1`, a plain line reports
  its absence), the `free-threaded` flavor probe (a `-ft` line reports
  `Py_GIL_DISABLED` and `sys._is_gil_enabled()` follows `PYTHON_GIL=0`
  and `=1` — both directions, after importing the shipped
  ssl/sqlite3/zlib/hashlib set; a plain line reports its absence), the
  `compute-floor` tripwire (a slow BUILD ships green
  under a boot-only gate — tebako-runtime-python#79; the leg times a
  fixed pure-compute loop inside the interpreter and gates it as a
  per-call-rate ratio (≤1.5x) against a same-leg on-system reference —
  the workflow's sibling step provisions setup-python at the leg's base
  version and times `tools/compute_reference_probe.py` (fib(30), the
  median of 25 runs) on the same runner; tebako#1095's verdict falsified the
  old absolute ceiling, which no x86_64 CPython meets on the current
  macos-15-intel class — fail-closed on every leg. The macos-x86_64
  legs rode warn-only (`COMPUTE_FLOOR_MODE=warn`) as insurance while
  the ratio gate proved itself and reverted to fail-closed after
  consecutive green runs on the current fleet — the removal condition
  the gate's own per-call-ratio log lines met), and on windows the
  `alias-closure` self-containment
  proof (static-import-only pair, the image's declared PE closure, and
  every boot under a PATH scrubbed to the Windows system directories)
  plus the `mp-spawn` gate (tebako-runtime-python#105 —
  `_multiprocessing` must export `sem_unlink`; a spawn-context
  `Pool(2).map` proves it end to end).
  Needs `TEBAKO_TFS` (the tfs CLI, for the mount probe) and
  the runtime-packages tree.
- `patches/` — the exception-of-record factory patch set
  (windows-msys only; its README is the contract): a fix the runtime
  build needs while the pinned `source_release` does not carry it,
  applied to the extracted tree by `PythonBuild` via `FactoryPatches`
  and dropped when the source release grows it. Today: the MSYS2-0038
  `sem_unlink` port for 3.14 (tebako-runtime-python#105).
- `build/lib/tebako_python_builder/` — the build model (the
  tebako-runtime-ruby `build/lib` port): Contract, FactoryPatches,
  Platform, PythonVersion, SourceFetcher, LinkUnit, Mlibs, PythonBuild,
  ImageBuilder, ImageManifest, ImagePackager, PeImports, SupportDlls,
  TfsTool, Builder.
- `build/resources/tebako_python_main.c` — the fs TU template (the
  interpreter's real `main`; see the re-exec section).
- `build/site-packages.yml` — the declarative site-packages whitelist.
- `ci/check_symbol_provenance.sh` — the symbol-provenance gate: the exe
  defines `tebako_driver_boot` / `tebako_mount_point` /
  `tebako_driver_contract_version` / `main`, and `main` forwards to
  `tebako_driver_boot`.
- `ci/provision_jit_toolchain.sh` — the jit legs' per-leg toolchain
  provisioning inside the tpkg-builder containers (the image's own apt
  sources first, apt.llvm.org only as fallback, + a pinned,
  sha256-verified python-build-standalone host python on gnu —
  deadsnakes' focal dist is emptied; apk on musl; dispatches on the
  baked `TPKB_FAMILY`).
- `.github/workflows/_build-platform.yml` — the reusable per-platform
  build leg (workflow_call): compute → contract check → matrix build →
  provenance → boot smoke → artifact upload.
- `.github/workflows/build-{linux-gnu,linux-musl,macos,windows}.yml` —
  the four thin triggers (push main/PR/dispatch, `python_filter` /
  `arch_filter`).
- `.github/workflows/publish.yml` — the release coordinator
  (workflow_dispatch only; the ruby factory's shape — outputs flow from
  the four reusable calls, one release job assembles per-platform).
  Deliberate deviations: `publish` defaults to **false**; no
  `repository_dispatch` trigger yet.
- `.github/workflows/lint.yml` — the static gate: schema validation,
  catalog/matrix resolution, YAML/JSON parse checks, actionlint, the
  `ruby -c` sweep.
- `Brewfile` — macOS host build dependencies (CI).

## Follow-ups

1. The boot-contract parity suite (`spec/`) — exit-code parity against
   the ruby driver's contract suite where the cases overlap (the boot
   smoke covers the local acceptance; the cross-runtime `spec/` port is
   a separate change).
2. Container digest pinning.
3. Build-graph diff-awareness for the four build triggers (they fan out
   21 legs per event today; the ruby factory's plan job computes the
   diff — the headers note the follow-up).
4. Drop `patches/3.14/multiprocessing_sem_unlink_msys.patch` once the
   pinned `source_release` carries MSYS2 0038 in the windows-msys series
   (tamatebako/python's home for the fix; the apply step detects the
   carried state and skips loudly until then — tebako-runtime-python#105).
