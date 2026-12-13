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

require "spec_helper"

# A SqliteVendor-shaped fake for the PythonBuild wiring specs — the
# vendor's own behavior is spec/sqlite_vendor_spec.rb's surface.
class FakeSqliteVendor
  def configure_cflags = "-I/vendor/include"
  def configure_libs = "-L/vendor/lib -lsqlite3"
  def archive_path = "/vendor/lib/libsqlite3.a"
end

# The Setup.local composition + the vendored sqlite's env/rewrite wiring
# (issue #120): the POSIX legs carry _sqlite3 in the *static* set against
# the vendored archive and lose it from *disabled*; the windows-msys leg
# keeps the v1 disable. A missing vendor on a POSIX leg fails closed by
# name, never a silent fall-back to the v1 shape.
RSpec.describe "TebakoPythonBuilder::PythonBuild vendored sqlite contract" do
  def build_with(platform, sqlite_vendor: FakeSqliteVendor.new)
    TebakoPythonBuilder::PythonBuild.new(
      platform: platform, python_version: "3.14.7", prefix: "/p",
      tarball: "/t.tar.gz", src_sha256: "0" * 64, link_unit: nil,
      link_unit_dir: "/l", repo_root: "/r", sqlite_vendor: sqlite_vendor
    )
  end

  let(:posix) { TebakoPythonBuilder::Platform.new("x86_64-pc-linux-gnu") }
  let(:msys) { TebakoPythonBuilder::Platform.new("x86_64-w64-mingw32") }

  it "carries _sqlite3 in *static* and not in *disabled* on POSIX" do
    lines = build_with(posix).setup_local_lines
    static = lines[lines.index("*static*") + 1...lines.index("*disabled*")]
    disabled = lines[lines.index("*disabled*") + 1..]
    expect(static).to include(TebakoPythonBuilder::PythonBuild::SQLITE3_SETUP_LINE)
    expect(disabled).not_to include("_sqlite3")
    expect(static.map { |line| line.split.first })
      .to include(*TebakoPythonBuilder::PythonBuild::STATIC_MODULES.map { |line| line.split.first })
  end

  it "keeps _sqlite3 disabled (and _ctypes enabled) on windows-msys" do
    lines = build_with(msys).setup_local_lines
    static = lines[lines.index("*static*") + 1...lines.index("*disabled*")]
    disabled = lines[lines.index("*disabled*") + 1..]
    expect(static).not_to include(TebakoPythonBuilder::PythonBuild::SQLITE3_SETUP_LINE)
    expect(disabled).to include("_sqlite3")
    expect(disabled).not_to include("_ctypes")
  end

  it "names configure the vendored sqlite on POSIX, nothing on msys" do
    expect(build_with(posix).sqlite_configure_env)
      .to eq({ "LIBSQLITE3_CFLAGS" => "-I/vendor/include",
               "LIBSQLITE3_LIBS" => "-L/vendor/lib -lsqlite3" })
    expect(build_with(msys).sqlite_configure_env).to eq({})
  end

  it "pins MODULE__SQLITE3_LDFLAGS to the vendored archive on POSIX" do
    build = build_with(posix)
    # static_lib shells out to `cc -print-file-name` on non-macOS
    # platforms; pin Mlibs' map so the merge is assertable off-linux
    # (mlibs_spec's own pattern).
    allow(build.mlibs).to receive(:modlib_rewrites)
      .and_return({ "MODULE__SSL_LDFLAGS" => "/deps/libssl.a /deps/libcrypto.a" })
    expect(build.modlib_rewrites["MODULE__SQLITE3_LDFLAGS"]).to eq("/vendor/lib/libsqlite3.a")
    expect(build.modlib_rewrites["MODULE__SSL_LDFLAGS"]).to eq("/deps/libssl.a /deps/libcrypto.a")
  end

  it "carries no sqlite rewrite on windows-msys" do
    build = build_with(msys)
    allow(build.mlibs).to receive(:modlib_rewrites)
      .and_return({ "MODULE__SSL_LDFLAGS" => "/deps/libssl.a /deps/libcrypto.a" })
    expect(build.modlib_rewrites).not_to have_key("MODULE__SQLITE3_LDFLAGS")
  end

  it "fails closed by name when a POSIX leg carries no vendor" do
    expect { build_with(posix, sqlite_vendor: nil).stage_sqlite }
      .to raise_error(TebakoPythonBuilder::Error, /no sqlite_vendor/)
  end
end
