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
  # End-to-end runtime package build (tools/build_runtime): fetch + verify
  # the pristine CPython source (SHA256 against the tamatebako/python
  # release SHA256SUMS), stage the pin-verified link unit and tfs CLI
  # (the tamatebako/tebako release), build the interpreter with the
  # spec-17 driver linked in (PythonBuild), assemble + pack the env image
  # (ImageBuilder/ImagePackager), and emit the package sidecars
  # (the image's store-shape .sha256, the exe's .abi facet, the era-2
  # .contract.yaml provenance card the release pipeline folds into the
  # manifest entry). The run's last act is the package-artifact gate
  # (assert_package_artifacts): exit 0 must mean the artifacts exist.
  class Builder
    # The era-2 contract card constants (spec 18 C2): what this factory
    # builds. Written into every package's .contract.yaml sidecar and
    # folded into the release manifest entry by the tebako-release gem's
    # uploader.
    CONTRACT_CARD = { "contract_era" => 2, "image_layout" => 1 }.freeze

    def initialize(repo_root:, python_version:, tebako_version:, prefix:, output:, # rubocop:disable Metrics/ParameterLists,Metrics/MethodLength
                   jobs: nil, src_release: nil, src_mirror: nil,
                   link_unit_release: nil, link_unit_pid: nil, arch: nil)
      @repo_root = repo_root
      @python_version = python_version
      @python = TebakoPythonBuilder::PythonVersion.new(python_version)
      @tebako_version = tebako_version
      @prefix = File.expand_path(prefix)
      @output = output
      @jobs = jobs
      contract = TebakoPythonBuilder::Contract.new
      @src_release = src_release || contract.source_release
      @src_mirror = src_mirror
      @link_unit_release = link_unit_release || contract.link_unit_release
      @link_unit_pid = link_unit_pid
      @macos_deployment_target = contract.macos_deployment_target
      # The leg's DECLARED arch beats the tooling process's self-report:
      # under emulation (the msys x64 ruby on a windows-11-arm runner)
      # host_cpu lies, and every arch-keyed decision (the msys2
      # environment, the link-unit pid, the package name) follows the lie.
      @platform = arch ? TebakoPythonBuilder::Platform.new(RUBY_PLATFORM, arch) : TebakoPythonBuilder::Platform.new
      @sqlite_pin = contract.sqlite
    end

    def run # rubocop:disable Metrics/MethodLength
      # A flavored line (x.y.z-jit) consumes the SAME source tarball as its
      # base — the flavor is a configure-time ability of the line, never a
      # second source artifact (the source factory's SHA256SUMS names base
      # versions only). The platform selects the scenario: a mingw/ucrt
      # host builds from the line's patched windows-msys tree, every POSIX
      # host from the unsuffixed pristine one.
      (tarball, sha256) = fetcher.fetch(@python.base_version, platform: @platform)
      puts "-- Building tebako runtime for python #{@python_version} " \
           "(tebako #{@tebako_version}, #{@platform.host_id}, #{File.basename(tarball)})"
      link_unit_dir = link_unit.stage(File.join(@prefix, "link-unit"))
      tfs = tfs_tool.fetch
      build = TebakoPythonBuilder::PythonBuild.new(platform: @platform, python_version: @python_version,
                                                   prefix: @prefix, tarball: tarball, src_sha256: sha256,
                                                   link_unit: link_unit, link_unit_dir: link_unit_dir,
                                                   repo_root: @repo_root, jobs: @jobs,
                                                   macos_deployment_target: @macos_deployment_target,
                                                   sqlite_vendor: sqlite_vendor)
                                              .run
      finalize(build.exe_path)
      assemble_and_pack_image(build, sha256, link_unit, link_unit_dir, tfs)
      write_image_sidecar
      write_abi_sidecar(build)
      write_contract_sidecar(tarball, sha256, link_unit)
      assert_package_artifacts
      @output = output
      puts "-- Runtime package: #{output}"
      puts "-- Runtime env image: #{image_output}"
      output
    end

    # The package name's era gate (tebako#716) lives in PackageName and
    # keys on THIS build's tebako version: a --tebako-version override
    # naming a <= 0.2.x line composes the old-era spelling.
    def default_output
      File.join(Dir.pwd, "runtime-packages",
                "tebako-runtime-#{@tebako_version}-#{PackageName.lang_infix(@tebako_version)}" \
                "#{@python_version}-#{@platform.host_id}#{@platform.exe_suffix}")
    end

    # The standalone runtime filesystem image published next to the
    # runtime executable (the image era's only filesystem image).
    def image_output
      "#{output.sub(/\.exe\z/, "")}.tfs"
    end

    # The package-artifact gate (tamatebako/tebako-runtime-python#139): a
    # run reaching its end MUST have produced the whole package set — the
    # runtime exe, the env image, and the msys leg's DLL — each present
    # and non-empty, and the exe of the platform's executable kind
    # (Platform#exe_magics). The windows-11-arm legs can lose a mid-build
    # process kill in the msys2 status chain, so a build "succeeds" over
    # nothing (run 49187839942: `make -j 4` died ~35 s in with no error
    # output anywhere, build_runtime exited 0, and the missing exe
    # surfaced one step later at the spec 34 §7.3 sign staging). Exit 0
    # must mean the artifacts exist — on every platform and invocation
    # shape. The CI step's own post-build assertion is the survivor-layer
    # half (this process can be the one killed): it retries the build
    # once and then fails by name. Public: the spec seam (builder_spec).
    def assert_package_artifacts
      artifacts = [output, image_output]
      artifacts << "#{output.sub(/\.exe\z/, "")}.dll" if @platform.msys?
      absent = artifacts.reject { |path| File.file?(path) && File.size?(path) }
      unless absent.empty?
        raise TebakoPythonBuilder::Error.new(
          "the build produced nothing: no runtime artifact at #{absent.join(", ")} " \
          "(a reported-success run must carry the whole package set — tamatebako/tebako-runtime-python#139)", 132
        )
      end

      head = File.binread(output, 4)
      return if @platform.exe_magics.any? { |magic| head.start_with?(magic) }

      raise TebakoPythonBuilder::Error.new(
        "the runtime executable at #{output} is not a #{@platform.host_id} executable " \
        "(leading bytes #{head.unpack1("H8")}) — the build produced a wrong-kind artifact", 132
      )
    end

    private

    def output
      @output ||= default_output
    end

    def fetcher
      @fetcher ||= TebakoPythonBuilder::SourceFetcher.new(release: @src_release, mirror: @src_mirror,
                                                          cache_dir: File.join(@prefix, "downloads"))
    end

    def link_unit
      @link_unit ||= TebakoPythonBuilder::LinkUnit.new(release: @link_unit_release, platform: @platform,
                                                       pid: @link_unit_pid,
                                                       cache_dir: File.join(@prefix, "downloads"))
    end

    def tfs_tool
      @tfs_tool ||= TebakoPythonBuilder::TfsTool.new(release: @link_unit_release, platform: @platform,
                                                     cache_dir: File.join(@prefix, "downloads"))
    end

    # The vendored static sqlite the POSIX legs' _sqlite3 links (the v1
    # hermetic core's _sqlite3 disable, lifted — issue #120). The msys
    # leg never consumes it (PythonBuild stages and consults it on POSIX
    # only); its pin validation still runs here so a malformed pin fails
    # closed on every leg alike.
    def sqlite_vendor
      @sqlite_vendor ||= TebakoPythonBuilder::SqliteVendor.new(pin: @sqlite_pin,
                                                               cache_dir: File.join(@prefix, "downloads"),
                                                               build_dir: File.join(@prefix, "sqlite3"))
    end

    # The shipped exe is the build tree's driver-linked interpreter,
    # copied (never stripped — the symbol table is the symbol-provenance
    # assert's evidence on EVERY platform, ci/check_symbol_provenance.sh;
    # runtime size is not the gated artifact, the bootstrap is).
    def finalize(built_exe)
      FileUtils.mkdir_p(File.dirname(output))
      FileUtils.cp(built_exe, output)
      FileUtils.chmod(0o755, output)
      stage_python_dll(built_exe) if @platform.msys?
    end

    # msys only (the --enable-shared shape): stage the just-linked
    # libpython<X.Y>.dll next to the runtime executable under the
    # PACKAGE's name (<runtime>.dll — unique per leg: two same-ABI legs
    # share the PE name and would collide in the merged release
    # workspace; the manifest's dll.install_as flows the PE name to the
    # store entry, and tools/boot_smoke materializes it in-leg). The DLL
    # links next to the exe in the build tree (the Makefile's
    # $(DLLLIBRARY) rule); its absence means the build regressed to a
    # static shape — a named error, never a silent skip. The name's
    # single owner is PythonVersion#msys_dll_name (invariant 10).
    def stage_python_dll(built_exe)
      dll = File.join(File.dirname(built_exe), @python.msys_dll_name)
      unless File.file?(dll)
        raise TebakoPythonBuilder::Error.new(
          "expected the shared build's #{@python.msys_dll_name} next to #{built_exe} " \
          "(the windows-msys leg must configure --enable-shared — issue 40)", 130
        )
      end

      dest = "#{output.sub(/\.exe\z/, "")}.dll"
      FileUtils.cp(dll, dest)
      FileUtils.chmod(0o755, dest)
      puts "-- Runtime DLL: #{dest} (installs as #{@python.msys_dll_name})"
    end

    def assemble_and_pack_image(build, sha256, link_unit, link_unit_dir, tfs)
      # The windows runtime pair the PE closure starts from: the
      # driver-linked exe and the libpython DLL beside it in the build
      # tree (the shared build's own spelling). POSIX ignores the pair —
      # the class-L alias channel is a windows contract.
      runtime_pair = [build.exe_path, File.join(File.dirname(build.exe_path), @python.msys_dll_name)]
      tree = TebakoPythonBuilder::ImageBuilder.new(platform: @platform, python_version: @python_version,
                                                   tebako_version: @tebako_version, src_sha256: sha256,
                                                   patch_set: @src_release,
                                                   link_unit: link_unit, link_unit_dir: link_unit_dir,
                                                   repo_root: @repo_root, runtime_pair: runtime_pair)
                                              .assemble(build.staged_prefix_tree, File.join(@prefix, "image-tree"))
      TebakoPythonBuilder::ImagePackager.new(@platform, tfs: tfs).package(tree, image_output)
    end

    # The store-layout trust marker next to the image (the store: every
    # cached runtime image carries its <image>.sha256): the leading token
    # is the content key the driver's exec-cache segregation (spec 22 §6)
    # reads. Written at build so a factory tree boots store-faithfully
    # (the boot smoke's TEBAKO_RUNTIME_IMAGE then resolves the same image
    # key the store would give it); never uploaded — the tebako-release
    # uploader rejects the suffix alongside .abi/.contract.yaml.
    def write_image_sidecar
      hex = TebakoPythonBuilder::BuildHelpers.sha256_file(image_output)
      File.write("#{image_output}.sha256", "#{hex}  #{File.basename(image_output)}\n")
    end

    # The runtime's abi facet (spec 05 §5's abi line — the build's own
    # EXT_SUFFIX stem, exactly what native-extension wheels pin) as
    # `<output>.abi`. The release flow folds it into the manifest entry's
    # additive `abi` key.
    def write_abi_sidecar(build)
      File.write("#{output.sub(/\.exe\z/, "")}.abi", "#{build.abi}\n")
    end

    # The era-2 contract provenance (spec 18 C2) as
    # `<output>.contract.yaml`, folded into the release manifest entry by
    # the tebako-release gem's uploader (fail-closed there: a package
    # without it is pre-era and refused). built_from names the source
    # release and the
    # consumed tarball with its verified sha256; the additive link_unit
    # block names the consumed product release's unit and its API-declared
    # digest (open parse — consumers that predate the key ignore it).
    def write_contract_sidecar(tarball, sha256, link_unit)
      card = CONTRACT_CARD.merge(
        "mount_root" => @platform.mount_root,
        "built_from" => {
          "release" => @src_release,
          "sources" => [{ "name" => File.basename(tarball), "sha256" => sha256 }]
        },
        "link_unit" => {
          "release" => @link_unit_release,
          "asset" => link_unit.asset_name
        }
      )
      File.write("#{output.sub(/\.exe\z/, "")}.contract.yaml", YAML.dump(card))
    end
  end
end
