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

require "digest"
require "fileutils"
require "json"
require "net/http"
require "open3"
require "uri"

module TebakoPythonBuilder
  # Build helpers (tebako-runtime-ruby's BuildHelpers plus the shared
  # download core every fetcher uses — SourceFetcher, LinkUnit, TfsTool —
  # so the Net::HTTP discipline (redirect bound, timeouts, named failures)
  # exists exactly once).
  module BuildHelpers
    MAX_REDIRECTS = 5

    # A fetch's transient-failure budget: 14 attempts with a bounded
    # backoff schedule (sleeps 5 10 20 30 45 then 60 s — 590 s of
    # waiting, ~10 minutes with transfer time; an in-flight transfer is
    # never capped by the budget, read_timeout guards only a truly stuck
    # connection) for the failures a retry can honestly fix —
    # transport-level errors and the propagation/transient HTTP class
    # (403, 404, 408, 409, 425, 429, 5xx). A fresh release's CDN answers
    # 403/404 while the asset propagates (read-after-write — the jruby
    # v2.8.103 tag run's image leg died fetching a live asset,
    # tebako-packages/hello-runtimes#45 is the same class), and every
    # pin-roll PR opens within minutes of the release it pins. Every
    # other 4xx is permanent and fails closed on the first attempt. Each
    # failed attempt is named on stderr as it happens, so the raw log
    # carries the cause even when a later annotation channel drops it.
    READ_URL_ATTEMPTS = 14
    READ_URL_BACKOFF_SLEEPS = [5, 10, 20, 30, 45, 60, 60, 60, 60, 60, 60, 60, 60].freeze
    READ_URL_RETRYABLE_STATUSES = [403, 404, 408, 409, 425, 429].freeze
    READ_URL_RETRYABLE_ERRORS = [
      EOFError, Net::HTTPBadResponse, OpenSSL::SSL::SSLError, SocketError,
      SystemCallError, Timeout::Error
    ].freeze

    class << self
      def run_with_capture(args, env: {}, chdir: nil)
        args = args.compact
        puts "   ... @ #{args.join(" ")}"
        spawn_opts = chdir ? { chdir: chdir } : {}
        out, st = Open3.capture2e(env, *args, **spawn_opts)
        log_capture(args, out, st)
        if st.signaled? || !st.exitstatus.zero?
          raise TebakoPythonBuilder::Error, "Failed to run #{args.join(" ")} (#{st}):\n #{out}"
        end

        out
      end

      def run_with_capture_v(args, env: {}, chdir: nil)
        if verbose?
          args_v = args.dup
          args_v.push("--verbose")
          puts run_with_capture(args_v, env: env, chdir: chdir)
        else
          run_with_capture(args, env: env, chdir: chdir)
        end
      end

      # Every captured command's full output lands in the build log: the
      # GH step log carries the `... @` lines alone, so a GREEN leg's
      # configure/make answers exist only here — python#79 needed the
      # published macos-x86_64 build's configure probes and they were
      # nowhere. TEBAKO_BUILD_LOG overrides the default .build/build.log;
      # the log is evidence, never the build's failure mode.
      def log_capture(args, out, status)
        path = ENV.fetch("TEBAKO_BUILD_LOG", File.join(".build", "build.log"))
        FileUtils.mkdir_p(File.dirname(path))
        File.open(path, "a") do |f|
          f.puts "\n=== @ #{args.join(' ')} (exit #{status.exitstatus || 'signaled'}) ==="
          f.write(out)
        end
      rescue SystemCallError, Errno::Error
        nil
      end

      # Sets up temporary environment variables and yields to the
      # block. When the block exits, the environment variables are set
      # back to their original values.
      def with_env(hash)
        old = {}
        hash.each do |k, v|
          old[k] = ENV.fetch(k, nil)
          ENV[k] = v
        end
        begin
          yield
        ensure
          hash.each_key { |k| ENV[k] = old[k] }
        end
      end

      def verbose?
        %w[yes true].include?(ENV.fetch("VERBOSE", nil))
      end

      def sha256_file(path)
        Digest::SHA256.file(path).hexdigest
      end

      # Download url to dest (creating the parent dir); a failure deletes
      # the partial file and raises with the caller's exit code.
      def download(url, dest, code:)
        FileUtils.mkdir_p(File.dirname(dest))
        File.binwrite(dest, read_url(url, code: code))
        dest
      rescue TebakoPythonBuilder::Error
        FileUtils.rm_f(dest)
        raise
      end

      # `retry_extra_statuses` names ADDITIONAL 4xx codes THIS caller
      # treats as transient, on top of the default propagation class
      # (READ_URL_RETRYABLE_STATUSES). A code outside both lists fails
      # closed on the first attempt.
      #
      # `optional: true` marks an OPTIONAL asset (the per-asset `.sha256`
      # sidecar a pre-sidecar release never published): its 404 answers
      # IMMEDIATELY as NotFoundError instead of riding the propagation
      # budget, so the legacy SHA256SUMS fallback is never delayed by a
      # ten-minute wait for a file that does not exist.
      def read_url(url, code:, redirects_left: MAX_REDIRECTS, headers: {}, retry_extra_statuses: [], optional: false) # rubocop:disable Metrics/MethodLength
        uri = URI.parse(url)
        return read_file_url(uri, code) if uri.scheme == "file"
        if redirects_left.zero?
          raise TebakoPythonBuilder::Error.new("too many redirects fetching #{url}", code)
        end

        READ_URL_ATTEMPTS.times do |attempt|
          begin
            response = http_get(uri, headers)
          rescue *READ_URL_RETRYABLE_ERRORS => e
            next if retry_attempt(url, attempt + 1, "#{e.class}: #{e.message}")

            raise TebakoPythonBuilder::Error.new("#{e.class}: #{e.message} fetching #{url}", code)
          end
          case response
          when Net::HTTPSuccess then return response.body
          when Net::HTTPRedirection
            return read_url(URI.join(url, response["location"]).to_s, code: code,
                            redirects_left: redirects_left - 1, headers: headers,
                            retry_extra_statuses: retry_extra_statuses, optional: optional)
          else
            status = response.code.to_i
            if status == 404 && optional
              raise TebakoPythonBuilder::NotFoundError.new("#{response.code} #{response.message} fetching #{url}", code)
            end
            if retryable_status?(status, retry_extra_statuses) && retry_attempt(url, attempt + 1, "#{response.code} #{response.message}")
              next
            end

            raise TebakoPythonBuilder::Error.new("#{response.code} #{response.message} fetching #{url}", code)
          end
        end
      end

      # True when the HTTP status is one a retry can honestly fix.
      def retryable_status?(status, extra = [])
        READ_URL_RETRYABLE_STATUSES.include?(status) || extra.include?(status) || status >= 500
      end

      # Names a failed attempt on stderr and sleeps out the backoff; true
      # while another attempt remains, false once the budget is spent (the
      # caller then raises the named failure).
      def retry_attempt(url, attempt, reason)
        return false if attempt >= READ_URL_ATTEMPTS

        delay = READ_URL_BACKOFF_SLEEPS[attempt - 1] || 60
        warn "attempt #{attempt}/#{READ_URL_ATTEMPTS} failed fetching #{url}: #{reason} — retrying in #{delay}s"
        sleep delay
        true
      end

      def read_file_url(uri, code)
        # RFC 8089: a Windows drive letter rides the file URL path as
        # /D:/...; a mingw/ucrt ruby needs D:/... (the slashed form is
        # EINVAL to File.binread). This is URL decoding, not a fallback.
        path = uri.path.sub(%r{\A/([A-Za-z]:/)}, '\1')
        File.binread(path)
      rescue Errno::ENOENT
        raise TebakoPythonBuilder::NotFoundError.new("not found: #{path}", code)
      end

      def http_get(uri, headers = {})
        http = Net::HTTP.new(uri.host, uri.port)
        http.use_ssl = uri.scheme == "https"
        http.open_timeout = 15
        http.read_timeout = 600
        http.start do |session|
          session.get(uri.request_uri.empty? ? "/" : uri.request_uri, headers)
        end
      end

      # The GitHub release API's asset listing for a tag: the raw asset
      # objects (name, digest, ...). The release lookup rides the default
      # propagation budget: this endpoint answers 404 transiently (API
      # propagation and shared-IP rate limits), and one such answer used
      # to kill every matrix leg.
      #
      # 403 is in the default retryable class too, for a sharper reason
      # than propagation: GitHub answers a spent quota with 403
      # (`x-ratelimit-remaining: 0`), not 429 — and the token budget is
      # per-token across every leg, so treating it as a dead upstream
      # stopped a whole matrix on one exhausted minute
      # (tebako-runtime-python#67).
      def release_assets(repo, tag, code:) # rubocop:disable Metrics/MethodLength
        url = "https://api.github.com/repos/#{repo}/releases/tags/#{tag}"
        headers = { "Accept" => "application/vnd.github+json" }
        token = ENV.fetch("GITHUB_TOKEN", nil) || ENV.fetch("GH_TOKEN", nil)
        headers["Authorization"] = "Bearer #{token}" if token && !token.empty?

        data = JSON.parse(read_url(url, code: code, headers: headers))
        data["assets"] || []
      rescue JSON::ParserError => e
        raise TebakoPythonBuilder::Error.new("unparseable release API response for #{repo}@#{tag}: #{e.message}", code)
      end

      # The GitHub release API's per-asset digest map for a tag:
      # { asset_name => "<sha256 hex>" } (digest-bearing assets only).
      # The release API's digest field is the link-unit's trust anchor
      # (tebako-runtime-ruby ci/link-unit-download.sh): the product
      # releases ship no SHA256SUMS covering the link-unit assets.
      # GITHUB_TOKEN/GH_TOKEN, when present, rides the request (CI rate
      # limits); the release is public, so an unauthenticated read works
      # at interactive rates.
      def release_asset_digests(repo, tag, code:)
        release_assets(repo, tag, code: code).each_with_object({}) do |asset, acc|
          digest = asset["digest"].to_s
          acc[asset["name"]] = digest.delete_prefix("sha256:") if digest.start_with?("sha256:")
        end
      end
    end
  end
end
