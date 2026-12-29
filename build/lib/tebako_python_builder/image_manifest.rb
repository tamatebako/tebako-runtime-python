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

require "fileutils"
require "yaml"

module TebakoPythonBuilder
  # The env image's L1 payload manifest (spec 03 §1-2): the
  # /__tpkg__/manifest.yaml the driver reads post-mount. The grammar is
  # owned by docs/spec/schemas/payload-manifest.yaml (tamatebako/tebako,
  # mirrored by tpkg's PayloadManifest): a malformed manifest is a named
  # boot refusal (exit 65) on EVERY leg, so this emitter sticks to the
  # locked capability truth tables and digest shapes exactly (the
  # tebako-runtime-ruby ImageManifest port). identity.digest follows the
  # spec 03 §7 fixed-point rule: blob_sha256 is zeroed inside the image
  # (the real digest lives one tier out — the store sidecar), tree_hash
  # is the zero placeholder until the CAS lands.
  #
  # provides.entrypoints is the runtime's SPAWN SURFACE (spec 30 §2 /
  # spec 07 §10): one {name, path: /bin/<name>} per console script the
  # image actually holds (ConsoleScripts stages them; ImageBuilder scans
  # the staged bin/ and asserts both directions). The driver composes a
  # bare `--tebako-entry <name>` as `<interpreter…> <resolved in-image
  # path> <user args…>`, and `tebako run python:<name>` /
  # `tebako install python:<name>` resolve against exactly this list —
  # an undeclared name is the driver's named exit 65, never a guess.
  # POSIX ssl rides the host's /etc/ssl; windows resolves the system cert
  # store. MSYS builds declare the windows materialize boot tier
  # (windows_boot: materialize, schema_minor 11): the unpatched
  # interpreter cannot consume the driver's mounts on windows, so the
  # driver extracts the mounted+verified images into the exec cache and
  # rewires the runtime root to the extracted host tree. POSIX builds
  # omit the key — their boots read the mounts directly and never read
  # it. MSYS builds also declare `library_aliases:` (spec 03 §2.5,
  # schema_minor 2): exactly the support DLLs the image holds under
  # bin/ — the IMAGE's non-system PE import closure (the .pyd modules'
  # libmpdec-4.dll/libzstd.dll and their own closure; SupportDlls stages
  # them and returns these declarations). The driver's boot pass
  # materializes each declared name and leads PATH with the copies, so
  # the OS loader binds those imports from the package and a bare
  # windows machine's PATH stops mattering. (The runtime pair's own
  # imports bind earlier — at process start — and are gated as
  # static-only by SupportDlls, never carried by this channel.) The key
  # is omitted when empty: an image with no non-system imports needs no
  # channel.
  class ImageManifest
    # In-image location the driver reads (tpkg::PAYLOAD_MANIFEST_PATH).
    PATH = File.join("__tpkg__", "manifest.yaml").freeze

    def initialize(platform:, python_version:, tebako_version:, patch_set:, src_sha256:, entrypoints: [],
                   library_aliases: [])
      @platform = platform
      @python_version = python_version
      @tebako_version = tebako_version
      @patch_set = patch_set
      @src_sha256 = src_sha256
      @entrypoints = entrypoints
      @library_aliases = library_aliases
    end

    # Write the manifest into the assembled layout tree (before the image
    # is packed); returns the written path.
    def deploy(tree_root)
      path = File.join(tree_root, PATH)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, YAML.dump(to_h))
      path
    end

    def to_h
      manifest = {
        "schema_version" => 1,
        "identity" => identity,
        "provides" => provides
      }
      unless @library_aliases.empty?
        manifest["library_aliases"] = @library_aliases.sort_by { |entry| entry["name"].downcase }
      end
      manifest
    end

    private

    def identity # rubocop:disable Metrics/MethodLength -- one declarative block per spec 03 §2.1; splitting it scatters the grammar
      {
        "schema_version" => 1,
        # The spec-18 contract field: this image is an era-2 artifact (the
        # same declaration lib/tebako/layout.yaml carries on the C3 edge).
        "era" => 2,
        "kind" => "runtime",
        "name" => "tebako-runtime-python",
        "version" => @tebako_version,
        "producer" => { "tool" => "tebako-runtime-python", "tool_version" => @tebako_version },
        "created" => Time.now.utc.strftime("%Y-%m-%dT%H:%M:%SZ"),
        "source" => { "src_sha256" => @src_sha256 },
        "digest" => {
          "tree_hash" => "sha256:#{"0" * 64}",
          "blob_sha256" => "0" * 64
        },
        "signing" => { "state" => "unsigned" },
        "encryption" => { "state" => "none" }
      }
    end

    # kind=runtime PROVIDES (spec 03 §2.2): the engine line the dispatcher
    # matches runtime_requirements against, the source provenance, and the
    # locked runtime capability triple. abi_line is the python ABI line —
    # "3.13" for the GIL-enabled build, "3.13t" for the free-threaded
    # build (PythonVersion#abi_line; the exact EXT-SUFFIX stem rides the
    # release shard's additive `abi` facet, cpython-314t-… on a
    # free-threaded line).
    # implementation + language_version are the spec 28 §8 axis:
    # `implementation` is REQUIRED for kind: runtime (the spawn edge's
    # filter) and cpython is the python implementation of record.
    # `version` is the published RELEASE LINE — a flavored line declares
    # its full spelling ("3.13.15-jit"; the release index's python_version
    # identity carries the same string, parsed off the package name).
    # `language_version` is the language level the runtime implements:
    # the mri rule (equals version) for the unflavored lines, the BASE
    # version for a flavored one — a jit or free-threaded build speaks
    # exactly CPython 3.13.15, and a pure-language requirement (>= 3.13,
    # < 3.14) matches both flavors at the language level; choosing between
    # them is a release-line pin, never a constraint (spec 28 §8's mode
    # rule).
    # Both predate v0.1.0's manifests — cached v0.1.0 installs stay
    # eligible through the resolver's compat window (tpkg::runtime_store).
    # windows_boot (schema_minor 11) is emitted for MSYS builds only: the
    # windows boot tier, whose single locked value is `materialize`.
    # entrypoints (spec 30 §2) is emitted per staged console script; an
    # image that holds none declares none (the key is omitted, never an
    # empty list — the tpkg model treats absent and empty alike, but an
    # absent key keeps the pre-spawn reading of the block).
    def provides # rubocop:disable Metrics/MethodLength -- one declarative block per spec 03 §2.2; splitting it scatters the grammar
      python = TebakoPythonBuilder::PythonVersion.new(@python_version)
      declaration = {
        "provides" => {
          "engine" => "python",
          "implementation" => "cpython",
          "version" => @python_version,
          "language_version" => python.base_version,
          "abi_line" => python.abi_line,
          "platform" => @platform.tpkg_triplet
        },
        "built_from" => { "src_sha256" => @src_sha256, "patch_set" => @patch_set },
        "capabilities" => { "exec" => true, "read" => true, "runtime" => true }
      }
      declaration["windows_boot"] = "materialize" if @platform.msys?
      unless @entrypoints.empty?
        declaration["entrypoints"] = @entrypoints.sort.map do |name|
          { "name" => name, "path" => "/bin/#{name}" }
        end
      end
      declaration
    end
  end
end
