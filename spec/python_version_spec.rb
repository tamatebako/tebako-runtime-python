# frozen_string_literal: true

require "spec_helper"

require "yaml"

RSpec.describe TebakoPythonBuilder::PythonVersion do
  def line(version)
    described_class.new(version)
  end

  describe "the line grammar" do
    it "parses a plain x.y.z line" do
      v = line("3.14.7")
      expect(v.base_version).to eq("3.14.7")
      expect(v.flavor).to be_nil
      expect(v.flavored?).to be(false)
      expect(v.jit?).to be(false)
      expect(v.free_threaded?).to be(false)
      expect(v.major_minor).to eq([3, 14])
      expect(v.source_line).to eq("3.14")
    end

    it "parses the -jit flavor" do
      v = line("3.14.7-jit")
      expect(v.base_version).to eq("3.14.7")
      expect(v.flavor).to eq("jit")
      expect(v.flavored?).to be(true)
      expect(v.jit?).to be(true)
      expect(v.free_threaded?).to be(false)
    end

    it "parses the -ft flavor (suffix grammar, not CPython's ABI-tag t)" do
      v = line("3.14.7-ft")
      expect(v.base_version).to eq("3.14.7")
      expect(v.flavor).to eq("ft")
      expect(v.flavored?).to be(true)
      expect(v.free_threaded?).to be(true)
      expect(v.jit?).to be(false)
    end

    it "rejects the upstream ABI-tag spelling as a line (3.14.7t)" do
      expect { line("3.14.7t") }
        .to raise_error(TebakoPythonBuilder::Error) { |e|
          expect(e.error_code).to eq(109)
          expect(e.message).to include("Expected format: x.y.z, x.y.z-jit or x.y.z-ft")
        }
    end

    it "enforces one flavor per line — the combined spelling is named and rejected" do
      %w[3.14.7-jit-ft 3.14.7-ft-jit].each do |combined|
        expect { line(combined) }.to raise_error(TebakoPythonBuilder::Error) { |e|
          expect(e.error_code).to eq(109)
          expect(e.message).to include("cannot combine")
          expect(e.message).to include("GH-133171")
        }
      end
    end

    it "rejects a jit line below the 3.13 floor (PEP 744)" do
      expect { line("3.12.14-jit") }.to raise_error(TebakoPythonBuilder::Error) { |e|
        expect(e.error_code).to eq(109)
        expect(e.message).to include("PEP 744")
      }
    end

    it "rejects a free-threaded line below the 3.13 floor (PEP 703)" do
      expect { line("3.12.14-ft") }.to raise_error(TebakoPythonBuilder::Error) { |e|
        expect(e.error_code).to eq(109)
        expect(e.message).to include("PEP 703")
      }
    end

    it "keeps the grammar source in step with the catalog schema and catalog entries" do
      grammar = Regexp.new("\\A#{described_class::LINE_GRAMMAR_SOURCE}\\z")
      %w[3.14.7 3.13.15-jit 3.15.3-jit 3.14.7-ft 3.15.3-ft].each do |version|
        expect(grammar).to match(version)
      end
      %w[3.14.7t 3.14.7-jit-ft 3.14.7-beta].each do |version|
        expect(grammar).not_to match(version)
      end
      schema = YAML.load_file(File.join(REPO_ROOT, "schema", "contract.schema.yml"))
      expect(schema.dig("$defs", "versions", "items", "pattern"))
        .to eq("^\\d+\\.\\d+\\.\\d+(-(?:jit|ft))?$")
      %w[3.15.2-jit 3.15.3-jit 3.14.7-ft 3.15.3-ft].each do |version|
        expect(TebakoPythonBuilder::Contract.new.catalog).to include(version)
      end
    end
  end

  describe "derived names and ABI facets" do
    it "keeps the plain line's stdlib dir, DLL and ABI line flavor-free" do
      v = line("3.14.7")
      expect(v.abi_thread).to eq("")
      expect(v.abi_line).to eq("3.14")
      expect(v.api_version).to eq("3.14")
      expect(v.libdir_name).to eq("python3.14")
      expect(v.msys_dll_name).to eq("libpython3.14.dll")
    end

    it "carries CPython's t ABI flag for a free-threaded line" do
      v = line("3.14.7-ft")
      expect(v.abi_thread).to eq("t")
      expect(v.abi_line).to eq("3.14t")
      expect(v.api_version).to eq("3.14t")
      expect(v.libdir_name).to eq("python3.14t")
      expect(v.msys_dll_name).to eq("libpython3.14t.dll")
    end

    it "leaves the jit line's ABI spelling unchanged (the JIT is not an ABI tag)" do
      v = line("3.15.3-jit")
      expect(v.abi_thread).to eq("")
      expect(v.abi_line).to eq("3.15")
      expect(v.libdir_name).to eq("python3.15")
      expect(v.msys_dll_name).to eq("libpython3.15.dll")
    end
  end

  describe "capabilities" do
    it "publishes the shared vocabulary tokens additively" do
      expect(line("3.14.7").capabilities).to eq([])
      expect(line("3.13.15-jit").capabilities).to eq(["jit"])
      expect(line("3.14.7-ft").capabilities).to eq(["free_threaded"])
    end
  end

  describe "the JIT LLVM plan table" do
    it "maps each catalog jit line to the source's LLVM major" do
      expect(line("3.13.15-jit").jit_llvm_major).to eq(18)
      expect(line("3.14.7-jit").jit_llvm_major).to eq(19)
      expect(line("3.15.2-jit").jit_llvm_major).to eq(21)
      expect(line("3.15.3-jit").jit_llvm_major).to eq(21)
    end

    it "returns nil off the jit flavor" do
      expect(line("3.14.7").jit_llvm_major).to be_nil
      expect(line("3.14.7-ft").jit_llvm_major).to be_nil
    end

    it "fails named for a jit line whose toolchain is not in the table" do
      expect { line("3.16.0-jit").jit_llvm_major }.to raise_error(TebakoPythonBuilder::Error) { |e|
        expect(e.error_code).to eq(109)
        expect(e.message).to include("no known JIT toolchain for the 3.16 line")
      }
    end
  end

  describe "platform gates" do
    it "skips jit on linux-musl and windows (upstream target whitelist)" do
      v = line("3.14.7-jit")
      expect(v.jit_unavailable_reason("linux-musl", "x86_64")).to include("JIT target whitelist rejects *-linux-musl")
      expect(v.jit_unavailable_reason("windows", "x86_64")).to include("MSVC windows only")
      expect(v.jit_unavailable_reason("linux-gnu", "x86_64")).to be_nil
      expect(v.jit_unavailable_reason("macos", "arm64")).to be_nil
      expect(v.jit_unavailable_reason("macos", "x86_64")).to be_nil
    end

    it "skips the 3.15 jit line on macos/x86_64 (no prebuilt LLVM 21) but builds it on macos/arm64" do
      v = line("3.15.3-jit")
      reason = v.jit_unavailable_reason("macos", "x86_64")
      expect(reason).to include("LLVM 21")
      expect(reason).to include("macOS-X64")
      expect(v.jit_unavailable_reason("macos", "arm64")).to be_nil
      expect(v.jit_unavailable_reason("linux-gnu", "x86_64")).to be_nil
      expect(v.jit_unavailable_reason("linux-gnu", "arm64")).to be_nil
    end

    it "returns no jit gate reason for plain or free-threaded lines" do
      expect(line("3.14.7").jit_unavailable_reason("linux-musl", "x86_64")).to be_nil
      expect(line("3.14.7-ft").jit_unavailable_reason("linux-musl", "x86_64")).to be_nil
    end

    it "skips free-threaded lines on windows only (the mingw series has no free-threaded arm)" do
      v = line("3.14.7-ft")
      expect(v.free_threaded_unavailable_reason("windows", "x86_64")).to include("MSVC-only")
      expect(v.free_threaded_unavailable_reason("linux-gnu", "x86_64")).to be_nil
      expect(v.free_threaded_unavailable_reason("linux-musl", "arm64")).to be_nil
      expect(v.free_threaded_unavailable_reason("macos", "x86_64")).to be_nil
      expect(v.free_threaded_unavailable_reason("macos", "arm64")).to be_nil
    end

    it "returns no free-threaded gate reason for plain or jit lines" do
      expect(line("3.14.7").free_threaded_unavailable_reason("windows", "x86_64")).to be_nil
      expect(line("3.14.7-jit").free_threaded_unavailable_reason("windows", "x86_64")).to be_nil
    end
  end
end
