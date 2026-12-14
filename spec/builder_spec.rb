# frozen_string_literal: true

require "spec_helper"

require "fileutils"
require "tmpdir"

# Builder#default_output is the era gate's compose-side consumer
# (tebako#716): the local-build package name carries the language segment
# exactly when the build's tebako version is a >= 0.3.0 line — PackageName
# owns the gate itself (package_name_spec.rb); here the wiring is locked.
RSpec.describe TebakoPythonBuilder::Builder do
  def builder(tebako_version)
    described_class.new(repo_root: REPO_ROOT, python_version: "3.13.15", tebako_version: tebako_version,
                        prefix: File.join(Dir.pwd, ".build"), output: nil,
                        src_release: "v0.0.0", link_unit_release: "v0.0.0")
  end

  it "composes the language segment into the default package name on a >= 0.3.0 line" do
    expect(File.basename(builder("0.3.0").default_output))
      .to match(/\Atebako-runtime-0\.3\.0-python-3\.13\.15-.+(\.exe)?\z/)
  end

  it "composes the lang-less default name for a <= 0.2.x line (the immutable era)" do
    name = File.basename(builder("0.2.7").default_output)
    expect(name).to match(/\Atebako-runtime-0\.2\.7-3\.13\.15-.+(\.exe)?\z/)
    expect(name).not_to include("python-3.13.15")
  end

  # The package-artifact gate (tamatebako/tebako-runtime-python#139):
  # run 49187839942's windows-arm64 leg reported a successful build with
  # no runtime exe produced (the killed `make -j 4` read back as exit 0
  # through the emulated msys2 status chain), and the failure surfaced
  # one step later at the spec 34 §7.3 sign staging. The gate is what
  # makes the tool's exit 0 mean the artifacts exist: the whole package
  # set present and non-empty, and the exe of the host's executable kind
  # (Platform#exe_magics).
  describe "#assert_package_artifacts" do
    def gated_builder(dir, exe)
      FileUtils.mkdir_p(File.dirname(exe))
      described_class.new(repo_root: REPO_ROOT, python_version: "3.13.15", tebako_version: "0.3.6",
                          prefix: File.join(dir, ".build"), output: exe,
                          src_release: "v0.0.0", link_unit_release: "v0.0.0")
    end

    def write_exe(exe, bytes)
      File.binwrite(exe, bytes)
    end

    def write_image(exe)
      File.binwrite("#{exe}.tfs", "LMFS\0image-bytes")
    end

    let(:host_magic) { TebakoPythonBuilder::Platform.new.exe_magics.first }

    it "passes when the whole package set exists and the exe is of the host's kind" do
      Dir.mktmpdir do |dir|
        exe = File.join(dir, "runtime-packages", "tebako-runtime-test")
        b = gated_builder(dir, exe)
        write_exe(exe, host_magic + "\0more-bytes".b)
        write_image(exe)
        expect { b.assert_package_artifacts }.not_to raise_error
      end
    end

    it "fails named (132) when the run produced nothing — the #139 shape" do
      Dir.mktmpdir do |dir|
        exe = File.join(dir, "runtime-packages", "tebako-runtime-test")
        b = gated_builder(dir, exe)
        expect { b.assert_package_artifacts }
          .to raise_error(TebakoPythonBuilder::Error, /the build produced nothing.*#{Regexp.escape(exe)}/) { |e|
            expect(e.error_code).to eq(132)
          }
      end
    end

    it "fails named (132) when the exe exists but the env image is absent" do
      Dir.mktmpdir do |dir|
        exe = File.join(dir, "runtime-packages", "tebako-runtime-test")
        b = gated_builder(dir, exe)
        write_exe(exe, host_magic + "\0more-bytes".b)
        expect { b.assert_package_artifacts }
          .to raise_error(TebakoPythonBuilder::Error, /\.tfs/) { |e| expect(e.error_code).to eq(132) }
      end
    end

    it "fails named (132) on an empty exe (a truncated artifact is nothing)" do
      Dir.mktmpdir do |dir|
        exe = File.join(dir, "runtime-packages", "tebako-runtime-test")
        b = gated_builder(dir, exe)
        write_exe(exe, "")
        write_image(exe)
        expect { b.assert_package_artifacts }
          .to raise_error(TebakoPythonBuilder::Error, /the build produced nothing/) { |e|
            expect(e.error_code).to eq(132)
          }
      end
    end

    it "fails named (132) when the exe is not of the host's executable kind" do
      Dir.mktmpdir do |dir|
        exe = File.join(dir, "runtime-packages", "tebako-runtime-test")
        b = gated_builder(dir, exe)
        write_exe(exe, "NOPE-not-an-executable")
        write_image(exe)
        expect { b.assert_package_artifacts }
          .to raise_error(TebakoPythonBuilder::Error, /wrong-kind artifact/) { |e|
            expect(e.error_code).to eq(132)
          }
      end
    end
  end
end
