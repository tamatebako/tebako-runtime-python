# frozen_string_literal: true

require "spec_helper"

require "tebako_release"
$LOAD_PATH.unshift(File.join(REPO_ROOT, "scripts"))
require "release_adapter"

# The adapter's lang_name is the tebako-release gem's compose/audit hook for
# tebako#716's language segment. The gate reads the version being published
# in THIS run off TEBAKO_VERSION — the exact channel the gem's uploader
# reads (@version, uploader.rb) — so a catalog/mop-up rerun of a <= 0.2.x
# line composes old-era names even with this adapter merged, and a 0.3.0+
# run on any ref composes new-era names. Locked here so the gate can never
# drift to a repo-wide constant (the VERSION file) or an unconditional
# "python".
RSpec.describe PythonReleaseAdapter do
  subject(:adapter) { described_class.new }

  around do |example|
    saved = ENV.fetch("TEBAKO_VERSION", nil)
    example.run
  ensure
    saved.nil? ? ENV.delete("TEBAKO_VERSION") : ENV["TEBAKO_VERSION"] = saved
  end

  it "declares the language segment when the run publishes a >= 0.3.0 line" do
    ENV["TEBAKO_VERSION"] = "0.3.0"
    expect(adapter.lang_name).to eq("python")
  end

  it "declares nil (the pre-tebako#716 spelling) when the run publishes a <= 0.2.x line" do
    ENV["TEBAKO_VERSION"] = "0.2.7"
    expect(adapter.lang_name).to be_nil
  end

  it "fails named when the run's version channel is unset (the uploader's own contract)" do
    ENV.delete("TEBAKO_VERSION")
    expect { adapter.lang_name }.to raise_error(KeyError, /TEBAKO_VERSION/)
  end

  # The additive capabilities display line: the manifest token for the
  # free-threaded flavor is free_threaded (the shared vocabulary:
  # jit | free_threaded | musl | sdk | windows_signed), and jit stays jit.
  it "publishes the flavor capability tokens (plain lines publish none)" do
    expect(adapter.capabilities(version: "3.14.7", platform_id: "linux-gnu-x86_64")).to eq([])
    expect(adapter.capabilities(version: "3.15.3-jit", platform_id: "linux-gnu-x86_64")).to eq(["jit"])
    expect(adapter.capabilities(version: "3.14.7-ft", platform_id: "linux-gnu-x86_64"))
      .to eq(["free_threaded"])
  end

  # The audit's expected-package filter mirrors the matrix engine's loud
  # skips: a skipped combination must never become an expected release
  # asset.
  it "excludes the skipped flavor/platform pairs from the audit expectation" do
    expect(adapter.capable_pair?("macos", "x86_64", "3.15.3-jit")).to be(false)
    expect(adapter.capable_pair?("macos", "arm64", "3.15.3-jit")).to be(true)
    expect(adapter.capable_pair?("macos", "x86_64", "3.14.7-jit")).to be(true)
    expect(adapter.capable_pair?("linux-musl", "x86_64", "3.14.7-jit")).to be(false)
    expect(adapter.capable_pair?("linux-musl", "x86_64", "3.14.7-ft")).to be(true)
    expect(adapter.capable_pair?("windows", "x86_64", "3.14.7-jit")).to be(false)
    expect(adapter.capable_pair?("windows", "x86_64", "3.14.7-ft")).to be(false)
    expect(adapter.capable_pair?("linux-gnu", "x86_64", "3.14.7-ft")).to be(true)
  end

  it "exposes the line grammar including the -ft suffix to the release machinery" do
    source = adapter.version_grammar_source
    expect(source).to eq(TebakoPythonBuilder::PythonVersion::LINE_GRAMMAR_SOURCE)
    expect(Regexp.new("\\A#{source}\\z")).to match("3.14.7-ft")
    expect(Regexp.new("\\A#{source}\\z")).to match("3.15.3-jit")
  end
end
