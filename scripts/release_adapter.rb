# frozen_string_literal: true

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
# POSSIBILITY OF SUCH DAMAGE.

# This factory's tebako-release declaration (ecosystem invariant 10: the
# release machinery's single owner is tamatebako/tebako-release-tooling —
# the gem the Gemfile pins at contract.yml's release_tooling tag). This
# file declares THIS factory's identity + policy through the gem's
# adapter seam; the machinery itself is never copied here. The
# tebako-release exe loads this file before dispatching (upload|sign).

$LOAD_PATH.unshift(File.expand_path("../build/lib", __dir__))
require "tebako_python_builder"

# The factory's release policy, delegated to the version model that owns
# each grammar (TebakoPythonBuilder::PythonVersion — spec 00 §10's
# single-owner rule; nothing here re-derives a name or a grammar).
class PythonReleaseAdapter < TebakoRelease::Adapter
  # The audit's expected-package filter: the release job expands
  # EXPECTED_ENV_MATRIX × EXPECTED_PYTHON_MATRIX and must skip exactly
  # the (os, arch, version) combinations the matrix engine skipped
  # loudly — jit on linux-musl/windows, the 3.15 jit line on
  # macos/x86_64 (no prebuilt LLVM 21), free-threaded lines on windows.
  # PythonVersion owns both gate reasons (the same truth compute_matrix
  # emits notes from), so the audit and the plan can never disagree.
  def capable_pair?(os, arch, version)
    python = TebakoPythonBuilder::PythonVersion.new(version)
    python.jit_unavailable_reason(os, arch).nil? && python.free_threaded_unavailable_reason(os, arch).nil?
  end

  # The additive capabilities display line of a manifest entry (the
  # shared vocabulary: jit | free_threaded | musl | sdk | windows_signed):
  # `jit` marks the release line's CPython copy-and-patch JIT build
  # (PEP 744, the x.y.z-jit flavor) and `free_threaded` the free-threaded
  # build (--disable-gil, the x.y.z-ft flavor; PEP 703/779) — display
  # metadata owned by this factory, never a selector axis. PythonVersion
  # owns the flavor-to-token truth (its capabilities method).
  def capabilities(version:, platform_id:)
    _ = platform_id
    TebakoPythonBuilder::PythonVersion.new(version).capabilities
  end

  # The PE name the store materializes next to a windows exe so its
  # imports resolve (libpython<X.Y>.dll — PythonVersion#msys_dll_name is
  # the name's single owner). Only the msys legs stage a DLL beside the
  # package, so the uploader consults this facet only there.
  def dll_install_name(version, host_id)
    _ = host_id
    TebakoPythonBuilder::PythonVersion.new(version).msys_dll_name
  end

  # The package-name grammar's version capture (x.y.z plus the optional
  # -jit or -ft flavor suffix) — PythonVersion::LINE_GRAMMAR_SOURCE owns
  # it.
  def version_grammar_source
    TebakoPythonBuilder::PythonVersion::LINE_GRAMMAR_SOURCE
  end

  # tebako#716's language segment of the package-name grammar
  # (`tebako-runtime-<ver>-python-<lv>-<triplet>`), era-gated per spec 05
  # §2's era law: ONLY tebako lines >= 0.3.0 compose the new-era spelling;
  # the <= 0.2.x lines are immutable (sha256-pinned in the live
  # registries) and keep the lang-less spelling forever. The gate reads
  # the version being published in THIS run through the exact channel the
  # gem's uploader reads it (TEBAKO_VERSION — the uploader's @version,
  # uploader.rb), never this repo's VERSION file: a catalog/mop-up rerun
  # of an old line composes old-era names even with this adapter merged.
  # The grammar fact itself lives in PackageName (spec 00 §10's
  # single-owner rule — Builder#default_output flows the same gate).
  def lang_name
    TebakoPythonBuilder::PackageName.lang_segment(ENV.fetch("TEBAKO_VERSION"))
  end
end

TebakoRelease.configure(
  repo: "tamatebako/tebako-runtime-python",
  language: "python",
  title_prefix: "Tebako Python runtime packages",
  contract_yml: File.expand_path("../contract.yml", __dir__),
  adapter: PythonReleaseAdapter.new
)
