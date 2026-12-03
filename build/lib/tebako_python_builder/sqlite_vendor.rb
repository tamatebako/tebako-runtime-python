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

module TebakoPythonBuilder
  # The vendored sqlite: the POSIX legs' _sqlite3 extension links a
  # libsqlite3.a compiled at build time from the pinned sqlite-autoconf
  # amalgamation (contract.yml's sqlite: block — the SSOT), replacing
  # the v1 hermetic core's _sqlite3 disable (issue #120: the image
  # stages the pure-python sqlite3 package `make install` always ships,
  # so a missing extension surfaced as `ModuleNotFoundError: No module
  # named '_sqlite3'` on every shipped platform).
  #
  # Why vendored, and not the toolchain's own search like the other
  # static deps: the tpkg-builder containers ship openssl/zlib archives
  # but no sqlite dev package, and macOS's SDK offers only a dynamic
  # libsqlite3 (a runtime dependency the audience rule forbids). One
  # pinned tarball builds identically on every leg — host-symmetric by
  # construction, and the pin bump is one contract edit, never a
  # container republish. sqlite.org publishes SHA3-256 checksums; the
  # pin records the tarball's SHA2-256, the factory's verification
  # algorithm (BuildHelpers.sha256_file).
  #
  # The stage sequence: download (cached, sha-verified) → extract →
  # compile sqlite3.c into libsqlite3.a with the platform cc. The
  # amalgamation is built exactly as sqlite.org intends (one TU, the
  # upstream default configuration — threadsafe=1, no distro-feature
  # extras). -fPIC: the exe is PIE on the ELF legs. Compile flags are
  # explicit and deterministic; THREADSAFE's pthread references resolve
  # at the exe link (the gnu leg's LDFLAGS=-pthread, the musl tail's
  # -lpthread, libSystem on macOS).
  class SqliteVendor
    PIN_KEYS = %w[version url sha256].freeze

    def initialize(pin:, cache_dir:, build_dir:)
      @pin = self.class.validate_pin(pin)
      @cache_dir = cache_dir
      @build_dir = build_dir
    end

    def self.validate_pin(pin)
      unless pin.is_a?(Hash) && PIN_KEYS.all? { |key| pin[key].is_a?(String) && !pin[key].empty? }
        raise TebakoPythonBuilder::Error.new(
          "contract.yml's sqlite: pin must carry #{PIN_KEYS.join(", ")} " \
          "(schema/contract.schema.yml) — an empty pin fails closed, never a silent default", 64
        )
      end
      unless pin["sha256"].match?(/\A[0-9a-f]{64}\z/)
        raise TebakoPythonBuilder::Error.new(
          "contract.yml's sqlite: sha256 '#{pin["sha256"]}' is not a bare 64-hex sha256", 64
        )
      end
      pin
    end

    # The tarball's top-level directory, derived from the pin's URL
    # basename (sqlite-autoconf-<N>.tar.gz -> sqlite-autoconf-<N>) — the
    # archive's own spelling, never a second hand-written copy.
    def tree_name
      File.basename(@pin["url"], ".tar.gz")
    end

    # Where the extracted amalgamation + the compiled archive live.
    def stage_dir
      File.join(@build_dir, tree_name)
    end

    def include_dir
      stage_dir
    end

    def archive_path
      File.join(stage_dir, "libsqlite3.a")
    end

    # configure's LIBSQLITE3_* overrides (configure.ac's PKG_CHECK_MODULES
    # honors them, skipping pkg-config). LIBS spells -L + -lsqlite3 rather
    # than the bare archive path because configure's PY_CHECK_SQLITE_FUNC
    # wraps AC_CHECK_LIB, which appends its own -lsqlite3 probe — the -L
    # makes that probe resolve THIS archive. The Makefile rewrite then
    # pins MODULE__SQLITE3_LDFLAGS to the absolute archive for the real
    # link (Mlibs' static-archive discipline).
    def configure_cflags
      "-I#{include_dir}"
    end

    def configure_libs
      "-L#{stage_dir} -lsqlite3"
    end

    # Fetch + verify + extract + compile. Idempotent: a completed stage
    # (marker keyed on the pin's sha256) is reused; a crashed or
    # pin-changed stage is reclaimed and rebuilt.
    def stage
      marker = File.join(@build_dir, ".#{tree_name}.sha256")
      if File.file?(archive_path) && File.file?(marker) && File.read(marker).strip == @pin["sha256"]
        puts "-- sqlite #{@pin["version"]} already staged (sha256 #{@pin["sha256"]})"
        return self
      end

      tarball = fetch
      extract(tarball)
      compile
      File.write(marker, "#{@pin["sha256"]}\n")
      puts "-- sqlite #{@pin["version"]} staged: #{archive_path}"
      self
    end

    private

    def fetch
      tarball = File.join(@cache_dir, File.basename(@pin["url"]))
      return tarball if File.file?(tarball) && TebakoPythonBuilder::BuildHelpers.sha256_file(tarball) == @pin["sha256"]

      FileUtils.rm_f(tarball)
      TebakoPythonBuilder::BuildHelpers.download(@pin["url"], tarball, code: 122)
      actual = TebakoPythonBuilder::BuildHelpers.sha256_file(tarball)
      return tarball if actual == @pin["sha256"]

      FileUtils.rm_f(tarball)
      raise TebakoPythonBuilder::Error.new(
        "sqlite: expected SHA256 #{@pin["sha256"]}, got #{actual}; download deleted", 121
      )
    end

    def extract(tarball)
      FileUtils.rm_rf(@build_dir, secure: true)
      staging = File.join(File.dirname(@build_dir), ".sqlite-extract-staging")
      FileUtils.rm_rf(staging, secure: true)
      FileUtils.mkdir_p(staging)
      TebakoPythonBuilder::BuildHelpers.run_with_capture(["tar", "-xzf", tarball, "-C", staging])
      staged = File.join(staging, tree_name)
      unless File.directory?(staged)
        raise TebakoPythonBuilder::Error.new(
          "#{tarball} did not extract to #{tree_name} under #{staging}", 103
        )
      end
      FileUtils.mkdir_p(@build_dir)
      FileUtils.mv(staged, stage_dir)
      FileUtils.rm_rf(staging, secure: true)
    end

    def compile
      cc = ENV.fetch("CC", "cc")
      source = File.join(stage_dir, "sqlite3.c")
      object = File.join(stage_dir, "sqlite3.o")
      TebakoPythonBuilder::BuildHelpers.run_with_capture(
        [cc, "-O2", "-fPIC", "-I#{stage_dir}", "-c", source, "-o", object]
      )
      TebakoPythonBuilder::BuildHelpers.run_with_capture(["ar", "rcs", archive_path, object])
    end
  end
end
