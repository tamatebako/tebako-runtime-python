# frozen_string_literal: true

require "spec_helper"

require "yaml"

# The per-platform build workflow's structural locks. tebako#716's era gate
# (spec 05 §2's era law): the language segment of the package name is a
# COMPUTED output of the compute job, keyed on the run's own tebako version
# (never a repo-wide constant) so a mop-up rerun of a <= 0.2.x line keeps
# composing old-era names. Every compose site of the package name in the
# workflow threads that output — a site that drops the infix composes a name
# the gem's era-gated uploader/audit never expects, and vice versa. Locked
# here so a drift fails loudly.
RSpec.describe ".github/workflows/_build-platform.yml" do
  let(:workflow_path) { File.join(REPO_ROOT, ".github", "workflows", "_build-platform.yml") }
  let(:workflow) { YAML.load_file(workflow_path) }

  it "gates the package-name language segment on the run's tebako version (tebako#716)" do
    compute = workflow.fetch("jobs").fetch("compute")
    expect(compute.dig("outputs", "lang_infix")).to eq("${{ steps.emit.outputs.lang_infix }}")
    step = compute.fetch("steps").find { |s| s["id"] == "emit" }
    expect(step.fetch("run")).to include("cat VERSION", "0.3.0", "lang_infix=python-")
    text = File.read(workflow_path)
    compose = text.scan(/tebako-runtime-\$\{\{ needs\.compute\.outputs\.tebako_version \}\}-(.{0,70})/)
    expect(compose).not_to be_empty
    compose.flatten.each do |tail|
      expect(tail).to start_with("${{ needs.compute.outputs.lang_infix }}"),
                      "a tebako-runtime-<ver>- compose site does not thread the lang_infix output"
    end
  end

  # The silent-build gate (tamatebako/tebako-runtime-python#139): run
  # 49187839942's windows-arm64 leg reported a successful build with no
  # runtime exe produced (the killed `make -j 4` read back as exit 0
  # through the emulated msys2 status chain), surfacing one step later at
  # the spec 34 §7.3 sign staging. The build step must itself gate the
  # artifact it exists to produce: compose the leg's contract exe path,
  # retry the build ONCE on a reported-success miss (the flake is
  # transient), then fail by name — and assert the artifact's kind.
  it "the windows build step fails by name when the build produced nothing (#139)" do
    build = workflow.fetch("jobs").fetch("build")
    step = build.fetch("steps").find { |s| s["id"] == "build-windows" }
    run = step.fetch("run")
    expect(run).to include('exe="runtime-packages/tebako-runtime-${{ needs.compute.outputs.tebako_version }}-' \
                           '${{ needs.compute.outputs.lang_infix }}${{ matrix.python }}-${{ matrix.host_id }}.exe"')
    expect(run).to include("retrying the build once")
    expect(run).to include("no runtime executable at $exe — the build produced nothing")
    expect(run).to include('[ -s "$exe" ] || { echo "::error::')
    expect(run).to include('[ "$(head -c 2 "$exe")" = "MZ" ]')
  end
end
