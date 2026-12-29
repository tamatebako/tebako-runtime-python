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
# ``AS IS'' AND WITHOUT ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT
# NOT LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS
# FOR A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE
# COPYRIGHT HOLDERS OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT,
# INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING,
# BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS
# OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND
# ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR
# TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE
# USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

require "spec_helper"
require "fileutils"
require "tmpdir"

# PythonBuild#dispatch_tail_dup_env / #dispatch_tail_dup_append — the
# gh-158283 workaround's enablement probe and per-line delivery (the
# class comment owns the mechanism): a compiler in the affected window
# (LLVM 19 / Apple clang 1700.x) compiles the identity-macro probe and
# ceval builds with -mllvm -tail-dup-pred-size=1000; any other compiler
# trips the probe's #error and the workaround stays off, so GCC legs
# never see a clang-only option and the workaround self-retires when the
# fleet's toolchain leaves the window. The delivery is per-line: 3.14+
# rides the CFLAGS_CEVAL env (Makefile.pre's ceval-only knob); pre-3.14
# has no such variable, so the env stays empty and substitute_makefiles
# appends a target-specific CFLAGS_NODIST binding for Python/ceval.o.
# The probe text mirrors CPython's merged configure test (gh-158286)
# verbatim.
RSpec.describe TebakoPythonBuilder::PythonBuild do
  def build_for(platform, prefix, python_version: "3.14.7")
    described_class.new(platform: platform, python_version: python_version,
                        prefix: prefix, tarball: "unused.tar.gz", src_sha256: "0" * 64,
                        link_unit: nil, link_unit_dir: nil, repo_root: REPO_ROOT)
  end

  def fake_cc(dir, exit_status)
    path = File.join(dir, "cc")
    File.write(path, "#!/bin/sh\nexit #{exit_status}\n")
    FileUtils.chmod(0o755, path)
    path
  end

  around do |example|
    saved = ENV.fetch("CC", nil)
    example.run
  ensure
    saved.nil? ? ENV.delete("CC") : ENV["CC"] = saved
  end

  it "mirrors gh-158286's compiler windows verbatim in the probe" do
    probe = described_class::DISPATCH_TAIL_DUP_PROBE
    expect(probe).to include("__apple_build_version__ < 17000000 || __apple_build_version__ >= 18000000")
    expect(probe).to include("!defined(__clang__) || __clang_major__ != 19")
  end

  it "arms CFLAGS_CEVAL when the macOS build compiler compiles the probe" do
    Dir.mktmpdir("dispatch-tail-dup-spec") do |dir|
      ENV["CC"] = fake_cc(dir, 0)
      build = build_for(TebakoPythonBuilder::Platform.new("arm64-darwin23"), File.join(dir, "build"))
      expect(build.dispatch_tail_dup_env)
        .to eq({ "CFLAGS_CEVAL" => "-mllvm -tail-dup-pred-size=1000" })
      expect(build.dispatch_tail_dup_append).to be_nil
    end
  end

  it "arms the target-specific Makefile append (never the env) on pre-3.14 lines" do
    Dir.mktmpdir("dispatch-tail-dup-spec") do |dir|
      ENV["CC"] = fake_cc(dir, 0)
      build = build_for(TebakoPythonBuilder::Platform.new("arm64-darwin23"), File.join(dir, "build"),
                        python_version: "3.13.15")
      expect(build.dispatch_tail_dup_env).to eq({})
      expect(build.dispatch_tail_dup_append)
        .to eq("Python/ceval.o: CFLAGS_NODIST += -mllvm -tail-dup-pred-size=1000")
    end
  end

  it "stays empty when the macOS build compiler trips the probe's #error" do
    Dir.mktmpdir("dispatch-tail-dup-spec") do |dir|
      ENV["CC"] = fake_cc(dir, 1)
      build = build_for(TebakoPythonBuilder::Platform.new("arm64-darwin23"), File.join(dir, "build"))
      expect(build.dispatch_tail_dup_env).to eq({})
      expect(build.dispatch_tail_dup_append).to be_nil
      expect(File.exist?(File.join(dir, "build", "dispatch_tail_dup_probe.c"))).to be(false)
    end
  end

  it "never probes off-macOS (a GCC leg must not see the clang-only flag)" do
    Dir.mktmpdir("dispatch-tail-dup-spec") do |dir|
      ENV["CC"] = fake_cc(dir, 0)
      build = build_for(TebakoPythonBuilder::Platform.new("x86_64-pc-linux-gnu"), File.join(dir, "build"))
      expect(build.dispatch_tail_dup_env).to eq({})
      expect(build.dispatch_tail_dup_append).to be_nil
      expect(build.dispatch_tail_dup_probed?).to be(false)
    end
  end

  describe "the flavor configure flags" do
    let(:linux) { TebakoPythonBuilder::Platform.new("x86_64-pc-linux-gnu", "x86_64") }

    def args_for(version)
      build_for(linux, "/tmp/tebako-spec-prefix", python_version: version).configure_args
    end

    it "leaves a plain line's configure free of flavor flags" do
      args = args_for("3.14.7")
      expect(args).not_to include("--enable-experimental-jit")
      expect(args).not_to include("--disable-gil")
      expect(args).not_to include("--with-mimalloc")
    end

    it "adds --enable-experimental-jit for a jit line (and never --disable-gil)" do
      args = args_for("3.15.3-jit")
      expect(args).to include("--enable-experimental-jit")
      expect(args).not_to include("--disable-gil")
      expect(args).not_to include("--with-mimalloc")
    end

    it "adds --disable-gil and explicit --with-mimalloc for a free-threaded line" do
      args = args_for("3.14.7-ft")
      expect(args).to include("--disable-gil")
      expect(args).to include("--with-mimalloc")
      expect(args).not_to include("--enable-experimental-jit")
    end

    it "names the flavor in the configure banner" do
      expect(build_for(linux, "/tmp/p", python_version: "3.14.7-ft").configure_mode_label)
        .to eq(", free-threaded")
      expect(build_for(linux, "/tmp/p", python_version: "3.15.3-jit").configure_mode_label)
        .to eq(", JIT on")
      expect(build_for(linux, "/tmp/p", python_version: "3.14.7").configure_mode_label).to eq("")
    end
  end

  describe "the JIT source gates" do
    def write_jit_source(dir, llvm_value, dwarf: false)
      jit = File.join(dir, "Tools", "jit")
      FileUtils.mkdir_p(jit)
      File.write(File.join(jit, "_llvm.py"), "_LLVM_VERSION = #{llvm_value}\n")
      File.write(File.join(jit, "_dwarf.py"), "# dwarf\n") if dwarf
      dir
    end

    it "parses 3.13/3.14's integer _LLVM_VERSION and 3.15's quoted-string spelling" do
      Dir.mktmpdir("jit-source-gates") do |dir|
        expect(described_class.source_jit_llvm_major(write_jit_source(File.join(dir, "plain"), "19"))).to eq(19)
        expect(described_class.source_jit_llvm_major(write_jit_source(File.join(dir, "quoted"), '"21"')))
          .to eq(21)
      end
    end

    it "fails named (113) when the source carries no _LLVM_VERSION pin" do
      Dir.mktmpdir("jit-source-gates") do |dir|
        FileUtils.mkdir_p(File.join(dir, "Tools", "jit"))
        File.write(File.join(dir, "Tools", "jit", "_llvm.py"), "# no pin\n")
        expect { described_class.source_jit_llvm_major(dir) }
          .to raise_error(TebakoPythonBuilder::Error) { |e|
            expect(e.error_code).to eq(113)
            expect(e.message).to include("_LLVM_VERSION")
          }
      end
    end

    it "requires four LLVM tools when the source carries Tools/jit/_dwarf.py (3.15+)" do
      Dir.mktmpdir("jit-source-gates") do |dir|
        expect(described_class.required_jit_tools(write_jit_source(File.join(dir, "old"), "19")))
          .to eq(%w[clang llvm-readobj])
        expect(described_class.required_jit_tools(write_jit_source(File.join(dir, "new"), '"21"', dwarf: true)))
          .to eq(%w[clang llvm-readobj llvm-objdump llvm-dwarfdump])
      end
    end
  end
end
