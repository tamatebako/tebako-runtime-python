#!/usr/bin/env bash
# Copyright (c) 2026 [Ribose Inc](https://www.ribose.com).
# All rights reserved.
# This file is a part of tamatebako
#
# Redistribution and use in source and binary forms, with or without
# modification, are permitted provided that the following conditions
# are met:
# 1. Redistributions of source code must retain the above copyright
#    notice, this list of conditions and the following disclaimer.
# 2. Redistributions in binary form must reproduce the above copyright
#    notice, this list of conditions and the following disclaimer in the
#    documentation and/or other materials provided with the distribution.
#
# THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
# ``AS IS'' AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED
# TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR
# PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDERS OR CONTRIBUTORS
# BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR
# CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF
# SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS
# INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
# CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE)
# ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE

# ci/provision_jit_toolchain_macos.sh — per-leg JIT toolchain provisioning
# for the macOS build legs (the container legs have
# ci/provision_jit_toolchain.sh). CPython's copy-and-patch JIT compiles its
# stencils at BUILD time with an exact-major LLVM toolchain; it is
# build-time ONLY — the shipped runtime gains no system dependency. The
# required major comes from the matrix's jit_llvm key; PythonBuild's gate
# re-reads the extracted source's Tools/jit/_llvm.py and fails the leg on
# drift, so this script can never provision the wrong toolchain silently.
#
# Three sources, by what the runner can actually give:
#   a keg on the image      used as is (the arm64 image ships llvm@18).
#   arm64, keg missing      `brew install llvm@N` — Homebrew bottles exist
#                           for arm64 macOS (llvm@21's bottle is 21.1.8).
#   x86_64, keg missing     the OFFICIAL LLVM release tarball instead.
#                           Homebrew ships no x86_64 macOS bottle for any
#                           llvm@N (arm64 + Linux only), so `brew install`
#                           compiles LLVM from source — hours, past the
#                           job's timeout (run 48922407287: the
#                           3.14.7-jit / macos-x86_64 leg sat 150 minutes
#                           in this step and was cancelled). The tarball is
#                           sha256-pinned below and its bin/ joins PATH:
#                           CPython's Tools/jit/_llvm.py finds `<tool>-N`
#                           on PATH before it ever asks Homebrew. A vanilla
#                           prebuilt clang has NO default macOS sysroot
#                           (Homebrew's bottles bake one in): without one
#                           the stencil compile dies on `assert.h file not
#                           found` (run 48977217170), so SDKROOT is
#                           exported from `xcrun --show-sdk-path` — the
#                           same SDK Apple's own cc builds the rest with.
#                           LLVM 21 has no official macOS-X64 tarball at
#                           all (llvm/llvm-project publishes Linux and
#                           macOS-ARM64 LLVM 21.x binaries only), so major
#                           21 is deliberately absent from pin_for: the
#                           3.15 jit lines skip macos/x86_64 loudly in
#                           the matrix engine (PythonVersion::
#                           JIT_TOOLCHAIN_GAPS) rather than fail here.
#
# Usage: ci/provision_jit_toolchain_macos.sh LLVM_MAJOR ARCH   (x86_64 | arm64)
# Env:   GH_TOKEN (the release download), RUNNER_TEMP, GITHUB_PATH.
# Exit codes: 0 provisioned · 2 usage / unknown major / unknown arch.
#         On the x86_64 path SDKROOT joins the step env (GITHUB_ENV).

set -euo pipefail

usage() {
  echo "usage: $0 LLVM_MAJOR ARCH (x86_64 | arm64)" >&2
  exit 2
}

[ "$#" -eq 2 ] || usage
major="$1"
arch="$2"

if brew list "llvm@${major}" >/dev/null 2>&1; then
  echo "llvm@${major}: keg already on the image ($(brew --prefix "llvm@${major}"))"
  exit 0
fi

case "${arch}" in
  arm64)
    brew install "llvm@${major}"
    exit 0
    ;;
  x86_64) ;;
  *) usage ;;
esac

# The official release each x86_64 major resolves to (llvm/llvm-project,
# tag llvmorg-<pin>) and its LLVM-<pin>-macOS-X64.tar.xz sha256 — the
# trust anchor. A major missing here is a named error: add the pin from
# the release's own asset, never fall back to a floating download.
# Major 18 is deliberately absent: LLVM 18.x ships no x86_64 macOS
# binary at all (clang+llvm-18.1.8-arm64-apple-macos11 only), so an
# x86_64 18 leg exists only while the runner image carries the llvm@18
# keg — the named error below is the signal the day it does not.
pin_for() {
  case "$1" in
    19) echo "19.1.7 49405e75fbe7ad6f8139a33f59ec8c5112b75b3027405c7b92d19f4c6f02c78a" ;;
    # 21: no official LLVM macOS-X64 binary exists (see the header) — the
    # matrix engine skips 3.15 jit lines on macos/x86_64.
    21) return 2 ;;
    *) return 1 ;;
  esac
}

if ! line="$(pin_for "${major}")"; then
  if [ "${major}" = "21" ]; then
    echo "::error::LLVM 21 ships no official macOS-X64 release asset (llvm/llvm-project publishes only Linux and macOS-ARM64 LLVM 21.x binaries) — the 3.15 jit line skips macos/x86_64 in PythonVersion::JIT_TOOLCHAIN_GAPS; no provisioner pin exists to add" >&2
  else
    echo "::error::no official LLVM pin for major ${major} — add it to ci/provision_jit_toolchain_macos.sh (the llvm/llvm-project release llvmorg-<pin> and its macOS-X64 tarball sha256)" >&2
  fi
  exit 2
fi
read -r pin sha <<<"${line}"
name="LLVM-${pin}-macOS-X64.tar.xz"
: "${GH_TOKEN:?set GH_TOKEN to the job token}"
: "${GITHUB_PATH:?set GITHUB_PATH (a GitHub Actions runner step)}"
: "${GITHUB_ENV:?set GITHUB_ENV (a GitHub Actions runner step)}"
dest="${RUNNER_TEMP:-$(mktemp -d)}/llvm-${pin}"

echo "llvm@${major}: no x86_64 macOS bottle (Homebrew ships arm64 only) — fetching the official release ${name}"
mkdir -p "${dest}"
gh release download "llvmorg-${pin}" --repo llvm/llvm-project \
  --pattern "${name}" --dir "${dest}" --clobber
echo "${sha}  ${dest}/${name}" | shasum -a 256 -c -
tar -xJf "${dest}/${name}" -C "${dest}"
rm -f "${dest}/${name}"

# The discovery `Tools/jit/_llvm.py` runs second (`<tool>-N` on PATH); the
# bare names ride along for the build's own PATH-augmented children.
echo "${dest}/LLVM-${pin}-macOS-X64/bin" >> "${GITHUB_PATH}"

# The sysroot the prebuilt clang has no default for.
sdk="$(xcrun --show-sdk-path)"
[ -d "${sdk}" ] || { echo "::error::xcrun --show-sdk-path named no directory ('${sdk}') — the prebuilt clang cannot find the macOS headers without it" >&2; exit 1; }
echo "SDKROOT=${sdk}" >> "${GITHUB_ENV}"

"${dest}/LLVM-${pin}-macOS-X64/bin/clang-${major}" --version | head -1
echo "sysroot: ${sdk}"
