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
# ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF
# THE POSSIBILITY OF SUCH DAMAGE.

require "spec_helper"
require "fileutils"
require "pe_fixture"
require "tmpdir"
require "yaml"

RSpec.describe TebakoPythonBuilder::ImageBuilder do
  let(:msys_platform) { TebakoPythonBuilder::Platform.new("x86_64-w64-mingw32", "x86_64") }
  let(:posix_platform) { TebakoPythonBuilder::Platform.new("x86_64-pc-linux-gnu", "x86_64") }

  # A staged install prefix in the POSIX spelling `make install` produces
  # on every platform: the stdlib + lib-dynload under lib/pythonX.Y, a
  # kept site-packages member (build/site-packages.yml's whitelist) and a
  # pruned one, pip's dist-info (the console scripts' metadata owner), the
  # prunable top-level surface, and a prunable test-extension glob member.
  # The .pyd files are synthetic PE images — the msys image builder walks
  # every PE file the image holds for its import closure.
  def stage_prefix(dir, libdir_name: "python3.14")
    libdir = File.join(dir, "lib", libdir_name)
    FileUtils.mkdir_p(File.join(libdir, "encodings"))
    FileUtils.mkdir_p(File.join(libdir, "lib-dynload"))
    FileUtils.mkdir_p(File.join(libdir, "site-packages", "pip"))
    FileUtils.mkdir_p(File.join(libdir, "site-packages", "pip-99.0.dist-info"))
    FileUtils.mkdir_p(File.join(libdir, "site-packages", "yaml"))
    FileUtils.mkdir_p(File.join(libdir, "test"))
    FileUtils.mkdir_p(File.join(dir, "bin"))
    FileUtils.mkdir_p(File.join(dir, "lib", "pkgconfig"))
    File.write(File.join(libdir, "os.py"), "# os\n")
    File.write(File.join(libdir, "encodings", "__init__.py"), "# encodings\n")
    PeFixture.write_pe(File.join(libdir, "lib-dynload", "_socket.pyd"), imports: %w[libpython3.14.dll])
    PeFixture.write_pe(File.join(libdir, "lib-dynload", "_decimal.pyd"),
                       imports: %w[libpython3.14.dll libzstd.dll])
    PeFixture.write_pe(File.join(libdir, "lib-dynload", "_testcapi.pyd"), imports: %w[libpython3.14.dll])
    File.write(File.join(libdir, "site-packages", "pip", "__init__.py"), "# pip\n")
    File.write(File.join(libdir, "site-packages", "pip-99.0.dist-info", "entry_points.txt"),
               "[console_scripts]\npip=pip._internal.cli.main:main\npip3=pip._internal.cli.main:main\n")
    File.write(File.join(libdir, "site-packages", "yaml", "__init__.py"), "# yaml\n")
    File.write(File.join(libdir, "test", "__init__.py"), "# test\n")
    File.write(File.join(dir, "bin", "python.exe"), "exe\n")
    File.write(File.join(dir, "lib", "pkgconfig", "python-3.14.pc"), "pc\n")
    dir
  end

  # The windows runtime pair (the exe + its libpython DLL) the PE
  # closure starts from, and the toolchain prefix its members resolve
  # from. libzstd.dll is the staged alias in these fixtures.
  def windows_pair(dir)
    build = File.join(dir, "build")
    PeFixture.dll(build, "libpython3.14.dll", imports: %w[kernel32.dll])
    exe = PeFixture.dll(build, "python.exe", imports: %w[kernel32.dll libpython3.14.dll])
    prefix = File.join(dir, "ucrt64")
    PeFixture.dll(File.join(prefix, "bin"), "libzstd.dll", imports: %w[kernel32.dll])
    [[exe, File.join(build, "libpython3.14.dll")], prefix]
  end

  def builder_for(platform, link_unit: nil, link_unit_dir: nil, runtime_pair: [], support_dll_prefixes: nil)
    described_class.new(platform: platform, python_version: "3.14.7", tebako_version: "9.9.9",
                        src_sha256: "ab" * 32, patch_set: "v0.0.0",
                        link_unit: link_unit, link_unit_dir: link_unit_dir, repo_root: REPO_ROOT,
                        runtime_pair: runtime_pair, support_dll_prefixes: support_dll_prefixes)
  end

  it "flattens an msys image into the NT getpath layout (lib/ is Lib and platstdlib in one)" do
    Dir.mktmpdir("tebako-python-image-builder") do |dir|
      dest = File.join(dir, "image")
      runtime_pair, prefix = windows_pair(dir)
      builder_for(msys_platform, runtime_pair: runtime_pair, support_dll_prefixes: [prefix])
        .assemble(stage_prefix(File.join(dir, "staged")), dest)

      # The stdlib and the extension modules answer <prefix>/Lib and
      # <prefix>/lib — one directory on the windows filesystem.
      expect(File.file?(File.join(dest, "lib", "os.py"))).to be true
      expect(File.file?(File.join(dest, "lib", "encodings", "__init__.py"))).to be true
      expect(File.file?(File.join(dest, "lib", "_socket.pyd"))).to be true
      expect(File.exist?(File.join(dest, "lib", "python3.14"))).to be false
      # The prune ran before the flatten: the disabled/test surface and
      # the non-kept site-packages member are gone; pip stays.
      expect(File.exist?(File.join(dest, "lib", "_testcapi.pyd"))).to be false
      expect(File.exist?(File.join(dest, "lib", "test"))).to be false
      expect(File.file?(File.join(dest, "lib", "site-packages", "pip", "__init__.py"))).to be true
      expect(File.exist?(File.join(dest, "lib", "site-packages", "yaml"))).to be false
      # bin/ holds the image's own console scripts; the support DLL the
      # extension modules import sits BESIDE their .pyd (lib/), the
      # loader's DLL-load-dir rule, and the manifest declares it.
      expect(Dir.children(File.join(dest, "bin")).sort).to eq(%w[pip pip3])
      expect(File.file?(File.join(dest, "lib", "libzstd.dll"))).to be true
      # The tebako surface: the layout card keeps its contractual path
      # and declares the runtime DLL; the manifest grants the tier,
      # declares the spawn surface and the alias set.
      layout = YAML.load_file(File.join(dest, "lib", "tebako", "layout.yaml"))
      expect(layout["mount_root"]).to eq("A:/t")
      expect(layout["runtime_dll"]).to eq("libpython3.14.dll")
      manifest = YAML.load_file(File.join(dest, "__tpkg__", "manifest.yaml"))
      expect(manifest["provides"]["windows_boot"]).to eq("materialize")
      expect(manifest["provides"]["entrypoints"]).to eq(
        [{ "name" => "pip", "path" => "/bin/pip" }, { "name" => "pip3", "path" => "/bin/pip3" }]
      )
      expect(manifest["library_aliases"]).to eq(
        [{ "name" => "libzstd.dll", "path" => "/lib/libzstd.dll" }]
      )
    end
  end

  it "refuses an msys image whose runtime pair still binds a dynamic import" do
    Dir.mktmpdir("tebako-python-image-builder") do |dir|
      build = File.join(dir, "build")
      PeFixture.dll(build, "libpython3.14.dll", imports: %w[kernel32.dll libintl-8.dll])
      exe = PeFixture.dll(build, "python.exe", imports: %w[kernel32.dll libpython3.14.dll])
      prefix = File.join(dir, "ucrt64")
      PeFixture.dll(File.join(prefix, "bin"), "libintl-8.dll", imports: %w[kernel32.dll])

      expect do
        builder_for(msys_platform, runtime_pair: [exe, File.join(build, "libpython3.14.dll")],
                                   support_dll_prefixes: [prefix])
          .assemble(stage_prefix(File.join(dir, "staged")), File.join(dir, "image"))
      end.to raise_error(TebakoPythonBuilder::Error) do |error|
        expect(error.error_code).to eq(131)
        expect(error.message).to include("libintl-8.dll")
      end
    end
  end

  it "keeps the free-threaded lib/pythonX.Yt tree and declares the t ABI line" do
    Dir.mktmpdir("tebako-python-image-builder") do |dir|
      link_unit_dir = File.join(dir, "link-unit")
      FileUtils.mkdir_p(link_unit_dir)
      File.write(File.join(link_unit_dir, "libtfs_preload.so"), "shim\n")
      link_unit = TebakoPythonBuilder::LinkUnit.new(cache_dir: dir, release: "v9.9.9",
                                                    platform: posix_platform)
      dest = File.join(dir, "image")
      described_class.new(platform: posix_platform, python_version: "3.14.7-ft", tebako_version: "9.9.9",
                          src_sha256: "ab" * 32, patch_set: "v0.0.0",
                          link_unit: link_unit, link_unit_dir: link_unit_dir, repo_root: REPO_ROOT)
                     .assemble(stage_prefix(File.join(dir, "staged"), libdir_name: "python3.14t"), dest)

      expect(File.file?(File.join(dest, "lib", "python3.14t", "os.py"))).to be true
      expect(File.file?(File.join(dest, "lib", "python3.14t", "lib-dynload", "_socket.pyd"))).to be true
      expect(File.exist?(File.join(dest, "lib", "python3.14"))).to be false
      layout = YAML.load_file(File.join(dest, "lib", "tebako", "layout.yaml"))
      expect(layout["interpreter_api_version"]).to eq("3.14t")
      manifest = YAML.load_file(File.join(dest, "__tpkg__", "manifest.yaml"))
      provides = manifest.dig("provides", "provides")
      expect(provides["version"]).to eq("3.14.7-ft")
      expect(provides["language_version"]).to eq("3.14.7")
      expect(provides["abi_line"]).to eq("3.14t")
      expect(manifest.dig("provides", "entrypoints")).to eq(
        [{ "name" => "pip", "path" => "/bin/pip" }, { "name" => "pip3", "path" => "/bin/pip3" }]
      )
    end
  end

  it "keeps the versioned lib/pythonX.Y tree in a POSIX image" do
    Dir.mktmpdir("tebako-python-image-builder") do |dir|
      link_unit_dir = File.join(dir, "link-unit")
      FileUtils.mkdir_p(link_unit_dir)
      File.write(File.join(link_unit_dir, "libtfs_preload.so"), "shim\n")
      link_unit = TebakoPythonBuilder::LinkUnit.new(cache_dir: dir, release: "v9.9.9",
                                                    platform: posix_platform)
      dest = File.join(dir, "image")
      builder_for(posix_platform, link_unit: link_unit, link_unit_dir: link_unit_dir)
        .assemble(stage_prefix(File.join(dir, "staged")), dest)

      libdir = File.join(dest, "lib", "python3.14")
      expect(File.file?(File.join(libdir, "os.py"))).to be true
      expect(File.file?(File.join(libdir, "encodings", "__init__.py"))).to be true
      expect(File.file?(File.join(libdir, "lib-dynload", "_socket.pyd"))).to be true
      expect(File.file?(File.join(dest, "lib", "tebako", "libtfs_preload.so"))).to be true
      layout = YAML.load_file(File.join(dest, "lib", "tebako", "layout.yaml"))
      expect(layout["mount_root"]).to eq("/__tfs__")
      expect(layout["preload_shim"]).to eq("lib/tebako/libtfs_preload.so")
      # The spawn surface: real scripts at /bin, declared in the manifest,
      # with the POSIX mount-root shebang (never a host interpreter).
      pip = File.read(File.join(dest, "bin", "pip"))
      expect(pip.lines.first).to eq("#!/__tfs__/bin/python3\n")
      expect(pip).to include("from pip._internal.cli.main import main")
      manifest = YAML.load_file(File.join(dest, "__tpkg__", "manifest.yaml"))
      expect(manifest["provides"]["entrypoints"]).to eq(
        [{ "name" => "pip", "path" => "/bin/pip" }, { "name" => "pip3", "path" => "/bin/pip3" }]
      )
    end
  end
end
