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
require "digest"
require "fileutils"
require "tmpdir"

# SqliteVendor — the vendored static sqlite the POSIX legs' _sqlite3
# links (issue #120). The specs exercise the stage mechanics end to end
# against a file:// fake tarball whose sqlite3.c is a stub (compiling
# the real amalgamation is the build legs' job, not the suite's): fetch
# + sha verification + extraction + compile + archive, the pin-change
# rebuild, and the fail-closed shapes.
RSpec.describe TebakoPythonBuilder::SqliteVendor do
  PIN = {
    "version" => "9.99.0",
    "url" => "https://sqlite.org/2099/sqlite-autoconf-9999900.tar.gz",
    "sha256" => "0" * 64
  }.freeze

  def vendor(pin, dir)
    described_class.new(pin: pin, cache_dir: File.join(dir, "downloads"),
                               build_dir: File.join(dir, "sqlite3"))
  end

  it "fails closed by name on a pin missing a required key" do
    Dir.mktmpdir do |dir|
      expect { vendor(PIN.merge("sha256" => nil), dir) }
        .to raise_error(TebakoPythonBuilder::Error, /sqlite: pin/)
    end
  end

  it "fails closed by name on a malformed sha256" do
    Dir.mktmpdir do |dir|
      expect { vendor(PIN.merge("sha256" => "abc"), dir) }
        .to raise_error(TebakoPythonBuilder::Error, /not a bare 64-hex sha256/)
    end
  end

  it "derives the tree name from the pin URL basename" do
    Dir.mktmpdir do |dir|
      expect(vendor(PIN, dir).tree_name).to eq("sqlite-autoconf-9999900")
      expect(vendor(PIN, dir).archive_path)
        .to eq(File.join(dir, "sqlite3", "sqlite-autoconf-9999900", "libsqlite3.a"))
    end
  end

  it "composes configure's -I/-L overrides around the staged archive" do
    Dir.mktmpdir do |dir|
      v = vendor(PIN, dir)
      expect(v.configure_cflags).to eq("-I#{File.join(dir, "sqlite3", "sqlite-autoconf-9999900")}")
      expect(v.configure_libs).to eq("-L#{File.join(dir, "sqlite3", "sqlite-autoconf-9999900")} -lsqlite3")
    end
  end

  # A fake amalgamation tarball: one stub TU, the tree spelled per the
  # pin's basename. Returns [pin, tarball_sha256].
  def fake_tarball(dir)
    src = File.join(dir, "src", "sqlite-autoconf-9999900")
    FileUtils.mkdir_p(src)
    File.write(File.join(src, "sqlite3.c"), "int sqlite3_stub(void) { return 42; }\n")
    File.write(File.join(src, "sqlite3.h"), "/* stub header */\n")
    tarball = File.join(dir, "sqlite-autoconf-9999900.tar.gz")
    system("tar", "-czf", tarball, "-C", File.join(dir, "src"), "sqlite-autoconf-9999900") ||
      (raise "spec fixture tar failed")
    sha256 = Digest::SHA256.file(tarball).hexdigest
    [PIN.merge("url" => "file://#{tarball}", "sha256" => sha256), sha256]
  end

  it "stages fetch + extract + compile into libsqlite3.a, then reuses the stage" do
    Dir.mktmpdir do |dir|
      (pin, _) = fake_tarball(dir)
      v = vendor(pin, dir)
      v.stage
      expect(File.file?(v.archive_path)).to be(true)
      expect(File.file?(File.join(v.stage_dir, "sqlite3.h"))).to be(true)
      # A second stage is the marker short-circuit (no recompile — the
      # archive's mtime stands).
      first_mtime = File.mtime(v.archive_path)
      sleep(1)
      v.stage
      expect(File.mtime(v.archive_path)).to eq(first_mtime)
    end
  end

  it "rebuilds when the pin's sha256 moves (the marker is keyed on it)" do
    Dir.mktmpdir do |dir|
      (pin, _) = fake_tarball(dir)
      v = vendor(pin, dir)
      v.stage
      sleep(1)
      moved = vendor(pin.merge("sha256" => "f" * 64), dir)
      # The pin moved but the download cache holds the old bytes: the
      # fetch must fail closed (expected SHA mismatch), never stage
      # stale bytes under the new pin.
      expect { moved.stage }.to raise_error(TebakoPythonBuilder::Error, /expected SHA256/)
    end
  end

  it "fails closed on a sha mismatch and deletes the download" do
    Dir.mktmpdir do |dir|
      (pin, _) = fake_tarball(dir)
      v = vendor(pin.merge("sha256" => "e" * 64), dir)
      expect { v.stage }.to raise_error(TebakoPythonBuilder::Error, /expected SHA256/)
      expect(File.file?(File.join(dir, "downloads", "sqlite-autoconf-9999900.tar.gz"))).to be(false)
    end
  end
end
