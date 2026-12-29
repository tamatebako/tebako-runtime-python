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

module TebakoPythonBuilder
  # CPython version model (the tebako-runtime-ruby RubyVersion analog —
  # version predicates and the derived name grammar; the source tarball
  # carries its own integrity metadata via its `.sha256` sidecar, so no
  # sha table lives here).
  #
  # The line grammar is x.y.z with an optional single FLAVOR suffix:
  #   x.y.z-jit  CPython 3.13+'s experimental copy-and-patch JIT
  #              (--enable-experimental-jit, PEP 744)
  #   x.y.z-ft   CPython 3.13+'s free-threaded build (--disable-gil, PEP 703;
  #              officially supported from 3.14, PEP 779)
  # A build ability rides the RELEASE LINE (the version string), never a
  # new selector axis — spec 28 §8's truffleruby native/jvm precedent.
  # Both flavors build the SAME pristine source with a different
  # configure-time ability. The line flows verbatim into the package/image
  # names (tebako-runtime-<tebako>-[<lang>-]3.13.15-jit-<triplet> — the
  # language segment rides only >= 0.3.0 lines, tebako#716), the release
  # index's python_version identity, and the L1 manifest's provides.version;
  # provides.language_version stays the BASE version (a flavored build
  # speaks exactly CPython 3.13.15 — pure-language constraints match the
  # language level).
  #
  # Suffix spelling: the release-line flavor is `-ft`, not CPython's ABI
  # tag `t` (3.14.7t): the `t` belongs to the ABI facet (sys.abiflags, the
  # EXT_SUFFIX stem cpython-314t-… and the lib/python3.14t stdlib dir),
  # while the release line follows the `-jit` suffix grammar spec 05 §5
  # and the schema's component grammar (leading decimals + optional
  # `-label`) admit. The two spellings therefore stay orthogonal: the line
  # says `3.14.7-ft`, the runtime's abi facet says `cpython-314t-…`.
  #
  # Comparison rule (owner: tpkg::versions::compare, spec 05 §5): a plain
  # component ranks ABOVE a suffixed one (`3.14.7 > 3.14.7-jit` and
  # `3.14.7 > 3.14.7-ft`); two suffixes order lexicographically (`-ft` <
  # `-jit`), so a flavored line never silently outranks its plain twin in a
  # newest-satisfying pick. A flavor line is selected by an exact pin
  # (the `TEBAKO_PYTHON_VERSION` env tier / `.tebako-tools.yaml` /
  # config `version:`, or a payload's exact `= 3.14.7-ft` constraint) —
  # the pin names the line exactly and never compares.
  #
  # The two flavors never combine: upstream's configure rejects
  # `--enable-experimental-jit --disable-gil` on 3.14 (AC_MSG_ERROR) and
  # still warns it "does not work correctly" on 3.15 (AC_MSG_WARN,
  # GH-133171). The grammar admits ONE flavor per line; a combined
  # spelling is a named parse error (109), never a leg that builds a
  # broken runtime.
  class PythonVersion
    # The one owner of the line grammar (spec 00 §10): the schema's
    # catalog pattern mirrors it (asserted by the lint gate passing on
    # the same strings), and the tebako-release gem's package-filename
    # parse interpolates LINE_GRAMMAR_SOURCE through this factory's
    # adapter (scripts/release_adapter.rb) — nothing re-derives it.
    LINE_GRAMMAR_SOURCE = '\d+\.\d+\.\d+(?:-(?:jit|ft))?'
    LINE_PATTERN = /\A(?<base>\d+\.\d+\.\d+)(?:-(?<flavor>jit|ft))?\z/.freeze
    # A combined flavor spelling: rejected by name with the upstream
    # reason (the LINE_PATTERN's named error alone would read as a typo).
    COMBINED_FLAVOR_PATTERN = /\A\d+\.\d+\.\d+-(?:jit-ft|ft-jit)\z/.freeze

    FLAVOR_JIT = "jit"
    FLAVOR_FREE_THREADED = "ft"

    # The additive `capabilities` tokens of a release-index entry (the
    # vocabulary shared with the release machinery: jit | free_threaded |
    # musl | sdk | windows_signed). The display token for the free-threaded
    # line is `free_threaded`; `jit` is the same word as its flavor.
    CAPABILITY_JIT = "jit"
    CAPABILITY_FREE_THREADED = "free_threaded"

    # The JIT exists upstream in CPython 3.13+ (PEP 744); a jit line
    # below the floor is a declaration bug — named error at parse, never
    # a configure surprise mid-leg.
    JIT_FLOOR = [3, 13].freeze

    # --disable-gil landed in CPython 3.13 (PEP 703); a free-threaded
    # line below the floor is the same declaration bug.
    FREE_THREADED_FLOOR = [3, 13].freeze

    # The LLVM major each line's JIT build requires (clang + llvm-readobj
    # at exactly this major — CPython's Tools/jit/_llvm.py matches
    # `version N.` exactly). The OWNER is the extracted CPython source
    # (Tools/jit/_llvm.py's _LLVM_VERSION, an integer on 3.13/3.14 and a
    # quoted string "21" on 3.15+); this table exists so the leg planner
    # (scripts/compute_matrix.rb) can provision the toolchain BEFORE any
    # source is fetched. PythonBuild asserts the two agree on every jit
    # build (the parity arm) — a drifted table is a named build error,
    # never a silently wrong toolchain.
    JIT_LLVM_MAJORS = { [3, 13].freeze => 18, [3, 14].freeze => 19, [3, 15].freeze => 21 }.freeze

    # JIT build plans whose build-time LLVM toolchain this factory cannot
    # provision on a particular (os, arch), keyed by line. The matrix
    # engine emits a loud skip naming the reason; PythonBuild's gate still
    # fails by name if a leg is forced. Today: LLVM 21 (the 3.15 JIT
    # line) has no official macOS-X64 prebuilt — llvm/llvm-project ships
    # only Linux and macOS-ARM64 LLVM 21.x binaries (the 21.1.x releases
    # carry no macOS-X64 tarball) and Homebrew ships no x86_64 macOS
    # llvm@21 bottle, while `brew install llvm@21` on the Intel runner
    # compiles from source past the job timeout (the 3.14.7-jit
    # macos-x86_64 precedent, run 48922407287). Upstream's JIT target
    # whitelist admits x86_64-apple-darwin, so this is a factory
    # provisioning gap, not a target-whitelist rejection — named here and
    # in README so it is never silent.
    JIT_TOOLCHAIN_GAPS = {
      [3, 15].freeze => {
        ["macos", "x86_64"].freeze =>
          "LLVM 21 ships no official macOS-X64 prebuilt (llvm/llvm-project publishes only Linux " \
          "and macOS-ARM64 LLVM 21.x binaries) and Homebrew has no x86_64 macOS llvm@21 bottle — " \
          "the 3.15 jit line cannot provision its build-time toolchain on macOS/Intel until a " \
          "pinned LLVM 21 macOS-X64 source exists"
      }.freeze
    }.freeze

    def initialize(python_version)
      @python_version = python_version
      parse_line
    end

    attr_reader :python_version, :base_version, :flavor

    def jit?
      @flavor == FLAVOR_JIT
    end

    def free_threaded?
      @flavor == FLAVOR_FREE_THREADED
    end

    def flavored?
      !@flavor.nil?
    end

    # The additive release-index capabilities this line publishes (the
    # adapter's truth source; readers ignore strings outside the shared
    # vocabulary). Plain lines publish none.
    def capabilities
      caps = []
      caps << CAPABILITY_JIT if jit?
      caps << CAPABILITY_FREE_THREADED if free_threaded?
      caps
    end

    # The LLVM major this jit line's build requires; nil for unflavored
    # and free-threaded lines; a named error for a jit line whose
    # toolchain this factory does not know yet (a new CPython line earns
    # its table entry in the PR that opens it).
    def jit_llvm_major
      return nil unless jit?

      JIT_LLVM_MAJORS.fetch(major_minor) do
        raise TebakoPythonBuilder::Error.new(
          "no known JIT toolchain for the #{source_line} line — " \
          "JIT_LLVM_MAJORS (mirroring the source's Tools/jit/_llvm.py) carries #{JIT_LLVM_MAJORS.keys.map { |k| k.join(".") }.join(", ")}",
          109
        )
      end
    end

    # The platform gate reason for a jit line, or nil when the leg is
    # buildable: CPython's JIT target whitelist (Tools/jit/_targets.py's
    # get_target) rejects *-linux-musl and admits MSVC windows only
    # (upstream), and the model's JIT_TOOLCHAIN_GAPS names the factory's
    # own toolchain-provisioning gaps. The matrix engine turns a non-nil
    # reason into a loud skip; the gate runs before any source download.
    def jit_unavailable_reason(os, arch)
      return nil unless jit?
      return "CPython's JIT target whitelist rejects *-linux-musl (upstream)" if os == "linux-musl"
      return "CPython's JIT target whitelist admits MSVC windows only (upstream)" if os == "windows"

      JIT_TOOLCHAIN_GAPS.fetch(major_minor, {}).fetch([os, arch], nil)
    end

    # The platform gate reason for a free-threaded line, or nil when the
    # leg is buildable. CPython's free-threaded Windows support is
    # MSVC-only upstream (CPython has no mingw support at all; the
    # factory's windows legs build the patched windows-msys scenario
    # series, which carries no free-threaded arm) — the matrix engine
    # skips windows loudly, like jit.
    def free_threaded_unavailable_reason(os, _arch)
      return nil unless free_threaded?
      return "CPython's free-threaded Windows build is MSVC-only upstream and the windows-msys " \
             "(mingw) source series carries no free-threaded arm" if os == "windows"

      nil
    end

    # The version's major.minor line as integers (3.13 for every 3.13.x,
    # flavored or not), so 4.x lines fall out naturally.
    def major_minor
      @major_minor ||= base_version.split(".").first(2).map(&:to_i)
    end

    # The CPython source line ("3.14"): the source-factory patch-series
    # directory key (patches/<line>/) and the release-reference line.
    # Flavor-independent by construction (a flavored line consumes the
    # same source tree).
    def source_line
      major_minor.join(".")
    end

    # The ABI thread flag CPython appends: "t" on a free-threaded build
    # (--disable-gil sets ABIFLAGS/ABI_THREAD and the stdlib dir),
    # "" otherwise. Flows into the stdlib directory name and the shared
    # libpython name — configure's own spellings.
    def abi_thread
      free_threaded? ? "t" : ""
    end

    # The abi_line the image manifest's provides block declares (spec 03
    # §2.2 — what native-extension payloads match their version constraint
    # against): the "3.13"-style line for the GIL-enabled build and
    # "3.13t" for the free-threaded ABI line, so a native-extension
    # payload never mistakes one ABI for the other. (The release shard
    # carries the additive `abi` facet with the exact EXT_SUFFIX stem,
    # whose free-threaded spelling is cpython-314t-….)
    def abi_line
      "#{source_line}#{abi_thread}"
    end

    # The interpreter API version the layout card declares (the schema's
    # required interpreter_api_version): python's "3.13"-style line
    # ("3.13t" for a free-threaded image). The era-2 driver parses but
    # does not gate on it.
    def api_version
      abi_line
    end

    # The stdlib directory name under the image's lib/: CPython's
    # `python<X.Y>` install layout (with the free-threaded build's `t`
    # suffix — the 3.13+ LIBDEST/BINLIBDEST rule, python3.14t), matching
    # the factory's configure (--prefix=<mount root>, default platlibdir).
    def libdir_name
      "python#{source_line}#{abi_thread}"
    end

    # The shared libpython name of the msys --enable-shared build
    # (libpython3.14.dll; free-threaded: libpython3.14t.dll — the
    # LDVERSION=3.14t spelling) — the PE name the exe's imports resolve.
    # The build stages it beside the runtime package as <package>.dll
    # (unique per leg); the store materializes it under THIS name at
    # install (the release manifest's dll.install_as), the layout card
    # declares it as runtime_dll (schema_minor 3), and tools/boot_smoke
    # materializes it in-leg. This method is the name's single owner
    # (invariant 10).
    def msys_dll_name
      "libpython#{source_line}#{abi_thread}.dll"
    end

    private

    # Parse the line into base + flavor, enforcing the grammar and the
    # per-flavor floors. Named errors, exit 109 — a malformed line is a
    # config bug, never a silently misparsed name.
    def parse_line
      if COMBINED_FLAVOR_PATTERN.match?(@python_version)
        raise TebakoPythonBuilder::Error.new(
          "the jit and ft flavors cannot combine ('#{@python_version}'): upstream's " \
          "--enable-experimental-jit with --disable-gil is unsupported (GH-133171 — 3.14 " \
          "configure rejects the pair with AC_MSG_ERROR, 3.15 warns it does not work correctly); " \
          "the line grammar admits one flavor per line", 109
        )
      end

      match = LINE_PATTERN.match(@python_version)
      unless match
        raise TebakoPythonBuilder::Error.new(
          "Invalid python version format '#{@python_version}'. Expected format: x.y.z, x.y.z-jit or x.y.z-ft", 109
        )
      end
      @base_version = match[:base]
      @flavor = match[:flavor]
      verify_flavor_floor(JIT_FLOOR, "jit", "PEP 744 landed in 3.13") if jit?
      verify_flavor_floor(FREE_THREADED_FLOOR, "ft", "--disable-gil landed in 3.13 (PEP 703)") if free_threaded?
    end

    def verify_flavor_floor(floor, flavor, why)
      return unless (major_minor <=> floor) < 0

      raise TebakoPythonBuilder::Error.new(
        "the #{flavor} flavor needs CPython >= #{floor.join(".")} (#{why}); " \
        "'#{@python_version}' is a declaration bug", 109
      )
    end
  end
end
