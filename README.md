# CIRCT Ruby SDK

Ruby elaborates components into one typed graph for interpretation and
compilation. [Run the Rust graph interpreter](#run-the-graph-interpreter-in-irb)
in IRB, [use the standalone Ruby interpreter](#start-with-the-ruby-interpreter)
without native dependencies, or [set up the SDK](#set-up-the-sdk) to compile designs.

## Install from RubyGems

Use Ruby 3.1 or newer. The [published prerelease](https://rubygems.org/gems/circt/versions/0.2.0.pre.1)
predates this branch's graph interpreter. To try the new simulator,
follow the source instructions below. Building `fiddle` requires a C
compiler, Make and the development headers for Ruby and libffi. For the
system Ruby on Debian or Ubuntu, install `build-essential`, `ruby-dev`
and `libffi-dev`.

```sh
gem install circt -v 0.2.0.pre.1
ruby -rcirct -e 'puts CIRCT::VERSION'
circt --help
```

The version check should print `0.2.0.pre.1`. If you installed the earlier
`0.0.1.pre.1` verifier, the same install command adds the full SDK.
For a Bundler project, put `gem 'circt', '0.2.0.pre.1'` in your Gemfile
and run `bundle install`. The unrelated `rhdl` gem is unnecessary.

Add the [board libraries](https://github.com/circtio/circt-rb-examples)
with `gem install circt-examples -v 0.2.0.pre.1`. See the
[toolchain requirements](#set-up-the-sdk) before compiling hardware.

## Run the graph interpreter in IRB

In this checkout the full `circt` gem uses Rust for interactive hardware
simulation. The focused `circt-graph-interpreter` package provides the same
simulator without the compiler. No FIRRTL generation, native code generation
or external process is involved when stepping a design.

Clone [the matching runtime](https://github.com/circtio/circt-runtime/tree/c4432707d7ef24c53848f30c4fcb68b73bbecd24)
beside this repository as described in [Set up the SDK](#set-up-the-sdk).
Use a current stable Rust toolchain to build the library once. Run these
commands from `circt-rb`.

```sh
cargo build --release --locked --lib --manifest-path gems/circt-graph-interpreter/ext/graph/Cargo.toml --target-dir pkg/graph
irb -Igems/circt-support/lib -Igems/circt-dsl/lib -Igems/circt-sim-ruby/lib -Igems/circt-graph-interpreter/lib -rcirct/graph_interpreter
```

The source checkout finds the library in `pkg/graph/release` automatically.
Installed gems use their own extension or bundled library. Set
`CIRCT_GRAPH_LIBRARY` to override either with an explicit library path.
The source gem builds the library at installation time or copies that
override. Running it needs no Cargo or compiler.

```ruby
class Counter < CIRCT::Component
  clocked!
  output :count, uint(8)
  behavior do
    n = reg(:n, uint(8), init: 0)
    n <= n.add_wrap(1)
    count <= n
  end
end

dut = Counter.new
dut.reset.step(cycles: 5)
p [dut.backend, dut.peek(:count)] # [:graph, 5]
dut.close
```

Pass `backend: :ruby` to run the same generator on the reference interpreter.
Software peripherals with a custom Ruby `propagate` and state machines with
host predicates use Ruby automatically. Missing libraries, ABI mismatches
and unsupported hardware raise errors. The [graph API](gems/circt-graph-interpreter)
also runs parsed graphs, batches vectors and saves session state.

## Start with the Ruby interpreter

For IRB, install just the simulator and its two pure Ruby dependencies.
These packages work without a compiler, Bundler, Rust or CIRCT tools.

```sh
gem install circt-sim-ruby -v 0.2.0.pre.1
irb -rcirct/sim/ruby
```

To use the source checkout instead, start IRB from `circt-rb`.

```sh
irb -Igems/circt-support/lib -Igems/circt-dsl/lib -Igems/circt-sim-ruby/lib -rcirct/sim/ruby
```

Paste this example into the shell, or save it as `inverter.rb`.

```ruby
require 'circt/sim/ruby'

class Inverter < CIRCT::Component
  input :a
  output :y
  behavior { y <= ~a }
end

dut = Inverter.new('inv')
dut.set_input(:a, 0)
dut.propagate
puts dut.get_output(:y) # 1
```

Run the file with RubyGems disabled, or test an isolated installation.

```sh
ruby --disable-gems -Igems/circt-support/lib -Igems/circt-dsl/lib -Igems/circt-sim-ruby/lib inverter.rb
ruby test/reference_shell.rb
```

To install the reference interpreter locally from this checkout, build
the support, frontend and simulator gems in dependency order.

```sh
out="$(mktemp -d)"
for name in circt-support circt-dsl circt-sim-ruby; do
  (cd "gems/$name" && gem build "$name.gemspec" --output "$out/$name.gem")
  gem install --local --no-document "$out/$name.gem"
done
irb -rcirct/sim/ruby
```

Existing programs can keep `require 'circt/dsl'`. Declaring and elaborating
hardware loads neither interpreter. A RubyGems session loads the graph
interpreter when it first runs hardware. If the gem or the native library
is missing, it reports the error. Use `require 'circt/sim/ruby'`
before instantiation for a standalone reference session, or explicitly
pass `backend: :ruby` for a single component. The full `circt` gem includes
both interpreters. `RHDL_MINIMAL_RUNTIME=1` still gives umbrella users the
Ruby-only runtime. The standalone simulator needs no environment flag.

## Set up the SDK

Use this checkout to develop the SDK or run its test suite. CI uses
Ruby 3.3. Clone these repositories into the same parent directory
with Git symlinks enabled. If you already have
[circt-workspace](https://github.com/circtio/circt-workspace) with its submodules,
start in `packages/circt-rb` and skip the clone commands.

```sh
git clone -b codex/portable-graph https://github.com/circtio/circt-rb.git
git clone https://github.com/circtio/circt-host.git
git -C circt-host checkout --detach c4793902a63d5478c2d7b69f46540a48d01e4165
git clone https://github.com/circtio/circt-runtime.git
git -C circt-runtime checkout --detach c4432707d7ef24c53848f30c4fcb68b73bbecd24
cd circt-rb
bundle install
bundle exec circt --help
ruby test/packages.rb
```

The pinned host supplies the hardware compiler and its C API. The source gem
includes the locked Rust sources and builds them on the first compilation.
The Gemfile resolves every SDK gem from `gems/`. The test builds the gems
in strict mode, verifies their installed files and runs each entry point,
the CLI and both interactive interpreters in fresh Ruby processes. Run it with
plain `ruby` after installing the bundle. It needs Cargo or a prebuilt
graph library, and works without the CIRCT toolchain. With a sibling
`circt-rb-examples` checkout, add `--integration` to run IRB, RISC-V and
Game Boy checks and replay the portable typed suite on Rust.

## Compile and simulate

Install the shared-library distribution of
[firtool-1.162.0](https://github.com/llvm/circt/releases/tag/firtool-1.162.0)
and put its `bin` on PATH. Set `CIRCT_ROOT` to the unpacked prefix. The full
workspace also provides `bundle exec rake deps:circt` from its root. Install
stable Rust and Cargo for source builds. The RTL backends also use a C++17
compiler. On macOS 15 or later use the Apple Silicon shared archive.
Intel Macs require an x86-64 shared build from the pinned sources.

A local platform gem can bundle the library and its three worker programs.
It still needs the pinned CIRCT installation. These commands build and
test a package for the current machine without uploading it.

```sh
bin=$(ruby -Igems/circt-support/lib -Igems/circt-core/lib -rcirct/core -e 'print CIRCT::NativeCore.bin_dir')
ruby tools/package_core.rb "$bin" pkg
ruby test/prebuilt.rb pkg/circt-core-*.gem
```

Set `CIRCT_HOST_BIN` to an existing directory with all four binaries to
use your own build. Without this override, Ruby checks a platform gem's
manifest or caches the locked source build. The interpreter runs in IRB
without loading the compiler library.

In this checkout the Verilator backend requires
[Verilator 5.048](https://github.com/verilator/verilator/releases/tag/v5.048).
Run `bundle exec rake deps:verilator` at the workspace root or put that release
on PATH. Leave `VERILATOR_ROOT` unset so the compiler finds its own runtime.
The backend checks both the compiler and its headers before building or
reusing compiled RTL. Other backends work without Verilator.

For native simulation in this checkout, install stable Rust and Cargo,
then run `bundle exec circt-native build rust interpreter` once. Save the following as
`half_adder.rb` and run `ruby half_adder.rb` in a fresh process. In a
Bundler project, prefix both commands with `bundle exec`. The checks
raise an exception on a wrong sum or carry.

```ruby
require 'circt/components'
require 'circt/sim/rust'
require 'circt/test'

design = CIRCT.compile(CIRCT::HDL::HalfAdder, frontend: :ruby)
CIRCT::Session.open(design, backend: :interpreter) do |sim|
  CIRCT::Test.check(sim, [
    { inputs: { a: 1, b: 0 }, outputs: { sum: 1, cout: 0 } },
    { inputs: { a: 1, b: 1 }, outputs: { sum: 0, cout: 1 } }
  ])
end
```

A session opened with a block closes on return or error. For clocked
circuits use `sim.step(:clk)` or pass `commit: true` on a test vector that
drives a rising edge. The [counter check](test/conformance.rb) compares
the same vectors on the pure Ruby and Rust graph interpreters, then
replays them on a saved and reloaded Rust model with an empty PATH.
Use `CIRCT::Codegen.verilog(design)` to export a verified design.

## Write a typed generator

Run `bundle exec irb` from this checkout to try optional types. This
example works without Rust, CIRCT or Scala.

```ruby
require 'circt/sim/ruby'

class Adder < CIRCT::Component
  parameter :bits, default: 8
  input :a, width: :bits
  input :b, type: uint(:bits)
  output :sum, type: uint
  output :with_carry, type: uint
  behavior do
    sum <= a.add_wrap(b)
    with_carry <= a + b
  end
end

definition = Adder.elaborate(bits: 4)
dut = Adder.from_definition(definition)
dut.poke(:a, 15).poke(:b, 1)
dut.evaluate.expect(:sum, 0).expect(:with_carry, 16)
```

The two inputs have the same type. `+` keeps the carry by default, so
`with_carry` is five bits. `add_wrap` makes `sum` four bits.
To change the rule for a component family, define
`def self.add(lhs, rhs) = lhs.add_wrap(rhs)` on its base class.
`add_full` and `add_wrap` bypass that hook. Use `clocked!` inside a
component to add implicit `clock` and `reset` ports.

With the compiler installed, run the same inputs through a compiled engine.

```ruby
require 'circt'

CIRCT::Test.simulate_raw(Adder, parameters: {bits: 4}, backend: :verilator) do |sim|
  sim.poke(:a, 15).poke(:b, 1)
  sim.expect(:sum, 0).expect(:with_carry, 16)
end
puts definition.compile.firrtl
```

Use `circt/components` for queues, arbiters and memories. Use
`CIRCT::Test.simulate` to reset a clocked generator before the first
sample. See the [typed guide](https://github.com/circtio/circt-docs/blob/main/docs/public/basics/typed-generators.md)
and [compatibility table](https://github.com/circtio/circt-docs/blob/main/docs/public/reference/chisel-compatibility.md)
for executable examples and simulator limits.

## Inspect or supply FIRRTL

Ruby elaborates the hierarchy and passes hardware operations to the shared
compiler. Rust emits the annotated FIRRTL circuit and a worker runs the
CIRCT passes that produce verified HW, Comb and Seq MLIR.
FIRRTL export and import require the compiler toolchain described above.

```ruby
require 'circt/components'

design = CIRCT.compile(CIRCT::HDL::HalfAdder, frontend: :ruby, fresh: true)
puts design.firrtl
puts design.mlir
replay = CIRCT.compile(design.firrtl, frontend: :firrtl)
raise 'Hardware changed' unless replay.bytecode == design.bytecode
```

To compile output from another language, use `require 'circt/core'` and
`CIRCT.compile(File.read('board.fir'), frontend: :firrtl)`. Existing
`:mlir` clients can continue sending HW assembly or bytecode. See the
[FIRRTL guide](https://github.com/circtio/circt-docs/blob/main/docs/public/reference/compiler.md#compile-firrtl)
for clock, memory and metadata handling.

## Import editable Ruby

The SDK checkout can raise Verilog, SystemVerilog, FIRRTL and CHIRRTL into
Ruby. Use the pinned compiler tools. Source-aware Verilog also needs the
Python binding for Slang.

```sh
python3 -m venv .venv-circt
.venv-circt/bin/python -m pip install pyslang==10.0.0
export CIRCT_SLANG_PYTHON="$PWD/.venv-circt/bin/python"
bundle exec circt import --mode verilog --source-aware --input Echo.sv --top Echo --out build/echo
```

For elaborated FIRRTL, use `bundle exec circt import --mode firrtl --input Top.fir --out build/top`.
This route works without Python. It labels each generated module as a fixed
configuration. Both routes write Ruby and `import_report.json`.

```ruby
require 'circt/import'
require 'circt/raise'

report = CIRCT::Import.from_source('Top.fir', frontend: :firrtl)
abort report.diagnostics.map(&:message).join("\n") unless report.success?
files = CIRCT::Raise.to_dsl(report, out_dir: 'build/top', strict: true)
abort files.diagnostics.map(&:message).join("\n") unless files.success?
```

The [source import guide](https://github.com/circtio/circt-docs/blob/main/docs/public/reference/import.md#generate-ruby-from-source)
includes `Echo.sv`, the parameter API and an in-memory FIRRTL example.

## Select packages

`require 'circt'` loads the SDK, including the built-in simulator adapters.
Use `circt-dsl` alone to declare and elaborate generators. Install
`circt-core` to compile designs. After `require 'circt/dsl'`, the first
call to `CIRCT.compile` loads the compiler automatically. You can also
load it explicitly with `require 'circt/core'`.
Compile a `CIRCT::Component` class or its elaborated definition without
installing a simulator. For reference simulation, use
`circt-sim-ruby`. The `:graph` and `:ruby` backends interpret the elaborated
graph in Rust and Ruby, respectively.
The `:interpreter` backend runs compiled designs in Rust.

Example machines live in
[their own gems](https://github.com/circtio/circt-rb-examples).

| Gem | Require | Main interface |
| --- | --- | --- |
| [circt](gems/circt) | `circt` | SDK umbrella and `rhdl` compatibility |
| [circt-support](gems/circt-support) | `circt/support` | Shared namespace, version and pure Ruby helpers |
| [circt-core](gems/circt-core) | `circt/core` | Compiler, design, verifier and host |
| [circt-import](gems/circt-import) | `circt/import` | Source and MLIR import reports, VHDL and mixed sources |
| [circt-raise](gems/circt-raise) | `circt/raise` | Source reports and MLIR to editable Ruby components |
| [circt-synth](gems/circt-synth) | `circt/synth` | Gate lowering |
| [circt-dsl](gems/circt-dsl) | `circt/dsl` | Hardware declarations and elaboration |
| [circt-sim-ruby](gems/circt-sim-ruby) | `circt/sim/ruby` | Standalone Ruby reference simulator |
| [circt-graph-interpreter](gems/circt-graph-interpreter) | `circt/graph_interpreter` | Interactive Rust graph interpreter |
| [circt-components](gems/circt-components) | `circt/components` | Component library |
| [circt-sim](gems/circt-sim) | `circt/sim` | Models, sessions, registry and native build CLI |
| [circt-sim-rust](gems/circt-sim-rust) | `circt/sim/rust` | Interpreter, JIT and compiler |
| [circt-sim-arcilator](gems/circt-sim-arcilator) | `circt/sim/arcilator` | Arcilator |
| [circt-sim-verilator](gems/circt-sim-verilator) | `circt/sim/verilator` | Verilator |
| [circt-sim-gates](gems/circt-sim-gates) | `circt/sim/gates` | Gate-level lane simulators |
| [circt-test](gems/circt-test) | `circt/test` | Reusable pin vectors |
| [circt-diagram](gems/circt-diagram) | `circt/diagram` | Schematics, hierarchy and SVG |
| [circt-debug](gems/circt-debug) | `circt/debug` | Probes and breakpoints |
| [circt-tui](gems/circt-tui) | `circt/tui` | Interactive terminal debugger |
| [circt-cli](gems/circt-cli) | `circt/cli` | `circt` command and task classes |

The SDK preserves existing `RHDL::` classes. For example, `CIRCT::HDL`
and `RHDL::HDL` refer to the same component library. Existing scripts can
use `require 'rhdl'`. The workspace also provides `bundle exec rhdl`. New callers can
use `require 'circt/examples/cpu8'` for the optional educational CPU.

## Build a gem

Build from a gem's directory with Git symlinks enabled. To build
`circt-core`, check out `circt-host` beside `circt-rb`. For
`circt-graph-interpreter`, `circt-sim-rust` and `circt-sim-gates`, also check out `circt-runtime`
beside `circt-rb`. Missing native source trees cause the build to fail.
The gemspecs materialize their source files in the package. Consumers of a
built gem need no checkout links.

After changing the graph crate's dependencies, regenerate its standalone
manifest and lockfile with `ruby tools/graph_manifest.rb --write`. The
package check compares them against Cargo's normalized source package.

```sh
cd gems/circt-core
gem build --strict circt-core.gemspec
```

From the [workspace](https://github.com/circtio/circt-workspace) root,
`bundle exec rake packages:check` also tests the example gems. See the
[developer guide](https://github.com/circtio/circt-docs) for adding emitters
and backends and the [Ruby guides](https://github.com/circtio/circt-docs/tree/main/docs)
for the language and simulation APIs.
