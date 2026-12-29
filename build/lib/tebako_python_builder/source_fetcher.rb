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
require "uri"

module TebakoPythonBuilder
  # Download, SHA256-verification and caching of the CPython source
  # published by tamatebako/python: the release carries one
  # tfs-python-<version>-src[-<scenario>].tar.gz asset per published
  # version per scenario, each beside its own write-once `<asset>.sha256`
  # sidecar (the trust anchor — a checksum mismatch is a hard error, never
  # a refetch). A pre-sidecar release (the sidecar 404s) reads its legacy
  # SHA256SUMS monolith as the fallback (invariant 7). The linux-gnu
  # scenario ships unsuffixed for back-compat (the pristine upstream
  # tree); windows-msys carries the line's msys2/ucrt64 patch series
  # (tamatebako/python patches/<line>/) — the
  # scenario_asset_names convention mirrors the ruby factory's, minus
  # its msys two-pass split (CPython needs one tree per scenario).
  class SourceFetcher # rubocop:disable Metrics/ClassLength
    REPO = "tamatebako/python"

    def initialize(cache_dir:, release:, mirror: nil)
      @release = release
      @base_url = (mirror || "https://github.com/#{REPO}/releases/download/#{release}").sub(%r{/+\z}, "")
      @cache_dir = cache_dir
    end

    def asset_name(python_version)
      "tfs-python-#{python_version}-src.tar.gz"
    end

    # The one scenario asset a platform consumes. linux-gnu (and every
    # other POSIX host) rides the unsuffixed back-compat asset; a
    # mingw/ucrt host needs the line's patched windows-msys tree.
    def self.scenario_asset_name(python_version, platform)
      base = "tfs-python-#{python_version}-src"
      platform.msys? ? "#{base}-windows-msys.tar.gz" : "#{base}.tar.gz"
    end

    # Returns [tarball_path, sha256] for the requested python version.
    # With a platform, fetches that platform's scenario asset (the
    # windows-msys tree on a mingw host); without one, the unsuffixed
    # linux-gnu asset (the historical default).
    def fetch(python_version, platform: nil)
      fetch_asset(asset_name_for(python_version, platform))
    end

    # The published sha256 of a version's scenario tarball, read from the
    # asset's own write-once `<asset>.sha256` sidecar (the legacy
    # SHA256SUMS fallback for a pre-sidecar release). This is the
    # per-version cache-key input of the build workflow's .build cache: the
    # key and the download-time verification in #fetch_asset share the same
    # source of truth, so a cache restores only trees built from exactly
    # these bytes. The platform keyword selects the scenario exactly as
    # #fetch's does.
    def tarball_sha256(python_version, platform: nil)
      expected_sha256(asset_name_for(python_version, platform))
    end

    # Returns [tarball_path, sha256] for the named release asset
    def fetch_asset(name)
      sha256 = expected_sha256(name)
      tarball = File.join(@cache_dir, @release, name)
      return [tarball, sha256] if File.file?(tarball) && TebakoPythonBuilder::BuildHelpers.sha256_file(tarball) == sha256

      FileUtils.rm_f(tarball)
      TebakoPythonBuilder::BuildHelpers.download("#{@base_url}/#{name}", tarball, code: 122)
      actual = TebakoPythonBuilder::BuildHelpers.sha256_file(tarball)
      return [tarball, sha256] if actual == sha256

      FileUtils.rm_f(tarball)
      raise TebakoPythonBuilder::Error.new(
        "#{name}: expected SHA256 #{sha256}, got #{actual}; download deleted", 121
      )
    end

    # The release's published asset index as {asset_name => sha256} — the
    # per-version/per-scenario sums the matrix planner and the windows
    # scenario probe read. Remote reads the release asset listing (the
    # API's per-asset digest — a listing convenience, never the
    # verification anchor); a local mirror, and a listing that carries no
    # digests, reads the per-asset `<asset>.sha256` sidecars. A
    # pre-sidecar release falls back to its legacy SHA256SUMS monolith
    # (invariant 7).
    def sha256sums
      @sha256sums ||= file_mirror? ? mirror_index : release_index
    end

    private

    def asset_name_for(python_version, platform)
      platform ? self.class.scenario_asset_name(python_version, platform) : asset_name(python_version)
    end

    # The asset's published sha256: its own write-once `<asset>.sha256`
    # sidecar first, then the legacy SHA256SUMS of a pre-sidecar release.
    def expected_sha256(name)
      sidecar_sha256(name) || legacy_sums[name] || raise(missing_asset_error(name))
    end

    def missing_asset_error(name)
      TebakoPythonBuilder::Error.new(
        "#{name} not found in #{REPO} release #{@release}: no #{name}.sha256 sidecar " \
        "and no legacy SHA256SUMS entry (#{@base_url})", 122
      )
    end

    # The asset's own `<asset>.sha256` sidecar's declared sha256, or nil
    # when the sidecar is absent (404 / missing mirror file: a pre-sidecar
    # release). The sidecar body is strictly one `sha256sum` line naming
    # the asset itself — anything else is a named error.
    def sidecar_sha256(name)
      sidecar = "#{name}.sha256"
      cached = File.join(@cache_dir, @release, sidecar)
      ensure_cached(cached, "#{@base_url}/#{sidecar}")
      return nil unless File.file?(cached)

      parse_sidecar(cached, name)
    end

    def ensure_cached(dest, url)
      return if File.file?(dest)

      body = optional_body(url)
      return if body.nil?

      FileUtils.mkdir_p(File.dirname(dest))
      File.binwrite(dest, body)
    end

    # A fetch whose 404 is an answer, not a transient failure: the
    # propagation budget never delays an absent optional asset.
    def optional_body(url)
      TebakoPythonBuilder::BuildHelpers.read_url(url, code: 122, optional: true)
    rescue TebakoPythonBuilder::NotFoundError
      nil
    end

    def parse_sidecar(path, name)
      body = File.read(path)
      sha256, file = body.strip.split(/\s+/, 2)
      unless sha256&.match?(/\A[0-9a-f]{64}\z/i) && file&.sub(/\A\*/, "") == name
        FileUtils.rm_f(path)
        raise TebakoPythonBuilder::Error.new(
          "#{File.basename(path)}: not a trust-anchor sidecar for #{name} (got #{body.inspect})", 122
        )
      end
      sha256.downcase
    end

    def file_mirror?
      URI.parse(@base_url).scheme == "file"
    end

    def mirror_dir
      URI.parse(@base_url).path.sub(%r{\A/([A-Za-z]:/)}, '\1')
    end

    def mirror_index
      names = Dir.glob(File.join(mirror_dir, "*.sha256"))
                 .map { |path| File.basename(path).delete_suffix(".sha256") }
      return legacy_sums if names.empty?

      names.to_h { |name| [name, sidecar_sha256(name)] }
    end

    def release_index
      assets = TebakoPythonBuilder::BuildHelpers.release_assets(REPO, @release, code: 122)
      names = assets.map { |asset| asset["name"].to_s }
      listing_digests(assets, names) || sidecar_index(names) || legacy_sums
    end

    # The listing's per-asset digests for the release's tarballs — nil
    # unless every tarball carries one (a partial map would silently drop
    # a version; the caller falls back instead).
    def listing_digests(assets, names)
      digests = assets.each_with_object({}) do |asset, acc|
        digest = asset["digest"].to_s
        acc[asset["name"].to_s] = digest.delete_prefix("sha256:") if digest.start_with?("sha256:")
      end
      tarballs = names.select { |name| name.end_with?(".tar.gz") }
      return nil unless tarballs.any? && tarballs.all? { |name| digests[name] }

      tarballs.to_h { |name| [name, digests[name]] }
    end

    # The sidecar-era fallback when the listing carries no digests: fetch
    # each published `<asset>.sha256` sidecar.
    def sidecar_index(names)
      sidecars = names.select { |name| name.end_with?(".tar.gz.sha256") }
      return nil if sidecars.empty?

      sidecars.to_h do |name|
        [name.delete_suffix(".sha256"), sidecar_sha256(name.delete_suffix(".sha256"))]
      end
    end

    # The legacy index: a pre-sidecar release's SHA256SUMS monolith
    # (invariant 7). Absent from a mirror/release that never published one
    # reads as an empty index — the caller names the missing asset.
    def legacy_sums
      @legacy_sums ||= read_legacy_sums
    end

    def read_legacy_sums
      sums = File.join(@cache_dir, @release, "SHA256SUMS")
      unless File.file?(sums)
        body = optional_body("#{@base_url}/SHA256SUMS")
        return {} if body.nil?

        FileUtils.mkdir_p(File.dirname(sums))
        File.binwrite(sums, body)
      end
      parse_sums(File.read(sums))
    end

    def parse_sums(text)
      text.each_line.with_object({}) do |line, acc|
        sha256, file = line.strip.split(/\s+/, 2)
        acc[file.sub(/\A\*/, "")] = sha256.downcase if file && sha256 =~ /\A[0-9a-f]{64}\z/i
      end
    end
  end
end
