# frozen_string_literal: true

require "spec_helper"

require "json"
require "open3"

# The matrix engine's flavor planning (scripts/compute_matrix.rb): the
# filter-only platform slices (macos, linux-musl) never touch the release
# API, so these run offline. The plan values are the contract the build
# workflow provisions from (jit_llvm) and the flavor skip notes are the
# loud no-silent-gap rule.
RSpec.describe "scripts/compute_matrix.rb" do
  def script
    File.join(REPO_ROOT, "scripts", "compute_matrix.rb")
  end

  def run_matrix(platform:, python_filter:)
    env = { "PLATFORM_FILTER" => platform, "PYTHON_FILTER" => python_filter, "ARCH_FILTER" => "all" }
    out, err, status = Open3.capture3(env, script)
    [out, err, status]
  end

  def legs_for(platform, python_filter)
    out, err, status = run_matrix(platform: platform, python_filter: python_filter)
    expect(status.exitstatus).to eq(0), "compute_matrix failed: #{err}"
    [JSON.parse(out).fetch("include"), err]
  end

  it "plans the 3.15 jit lines with LLVM 21 on linux-gnu" do
    legs, = legs_for("linux-gnu", "3.15.2-jit,3.15.3-jit")
    expect(legs.map { |l| [l["python"], l["arch"]] }).to eq(
      [["3.15.2-jit", "x86_64"], ["3.15.3-jit", "x86_64"], ["3.15.2-jit", "arm64"], ["3.15.3-jit", "arm64"]]
    )
    expect(legs.map { |l| l["jit_llvm"] }.uniq).to eq(["21"])
    expect(legs.map { |l| l["flavor"] }.uniq).to eq(["jit"])
    expect(legs.map { |l| l["reference_python"] }.uniq).to eq(["3.15.2", "3.15.3"])
    expect(legs.map { |l| l["reference_line"] }.uniq).to eq(["3.15"])
  end

  it "skips the 3.15 jit line on macos/x86_64 loudly (no LLVM 21 macOS-X64 prebuilt) and keeps arm64" do
    legs, err = legs_for("macos", "3.15.3-jit")
    expect(legs.map { |l| l["arch"] }).to eq(["arm64"])
    expect(legs.first["jit_llvm"]).to eq("21")
    expect(err).to include("3.15.3-jit skipped on macos/x86_64")
    expect(err).to include("LLVM 21")
  end

  it "keeps the older jit lines on macos/x86_64 (LLVM 18/19 have prebuilts)" do
    legs, = legs_for("macos", "3.13.15-jit,3.14.7-jit")
    expect(legs.map { |l| [l["python"], l["arch"]] }).to eq(
      [["3.13.15-jit", "x86_64"], ["3.14.7-jit", "x86_64"], ["3.13.15-jit", "arm64"], ["3.14.7-jit", "arm64"]]
    )
  end

  it "plans free-threaded lines on every POSIX env row with no LLVM and the ft flavor" do
    legs, = legs_for("macos", "3.14.7-ft,3.15.3-ft")
    expect(legs.map { |l| [l["python"], l["arch"]] }).to eq(
      [["3.14.7-ft", "x86_64"], ["3.15.3-ft", "x86_64"], ["3.14.7-ft", "arm64"], ["3.15.3-ft", "arm64"]]
    )
    expect(legs.map { |l| l["jit_llvm"] }.uniq).to eq([""])
    expect(legs.map { |l| l["flavor"] }.uniq).to eq(["ft"])
    expect(legs.map { |l| l["reference_python"] }.uniq).to eq(["3.14.7", "3.15.3"])
  end

  it "skips free-threaded lines on windows loudly before any source-asset read" do
    legs, err = legs_for("windows", "3.14.7-ft")
    expect(legs).to eq([])
    expect(err).to include("3.14.7-ft skipped on windows/")
    expect(err).to include("MSVC-only")
  end

  it "skips jit lines on linux-musl loudly (upstream target whitelist) while free-threaded lines build" do
    jit_legs, = legs_for("linux-musl", "3.14.7-jit")
    expect(jit_legs).to eq([])
    ft, = legs_for("linux-musl", "3.14.7-ft")
    expect(ft.map { |l| l["arch"] }).to eq(%w[x86_64 arm64])
  end
end
