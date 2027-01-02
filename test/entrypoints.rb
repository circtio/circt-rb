# frozen_string_literal: true

# Use a fresh interpreter for every require. RubyGems may otherwise activate
# a gem left out of the dependencies, hiding a broken focused installation.
require 'rbconfig'
require 'rubygems'

# Test the isolation boundary even on machines with no other SDK installed.
abort "Unexpected consumer gem paths: #{Gem.path}" unless Gem.path == [Gem.dir]
%w[CIRCT_WORKSPACE_ROOT CIRCT_EXAMPLES_ROOT RHDL_MINIMAL_RUNTIME].each do |name|
  abort "Consumer inherited #{name}" if ENV.key?(name)
end
abort 'Found a CPU board before installing examples' unless Gem::Specification.find_all_by_name('circt-cpu8').empty?

entries = {
  'circt/support' => 'CIRCT::VERSION',
  'circt/core' => 'CIRCT::Compiler',
  'circt/import' => 'CIRCT::Import',
  'circt/raise' => 'CIRCT::Raise',
  'circt/synth' => 'CIRCT::Synth',
  'circt/dsl' => 'CIRCT::Component',
  'circt/components' => 'CIRCT::HDL::HalfAdder',
  'circt/sim/ruby' => 'CIRCT::Sim::Simulator',
  'circt/graph_interpreter' => 'CIRCT::GraphInterpreter',
  'circt/sim' => 'CIRCT::Session',
  'circt/sim/rust' => 'CIRCT::Sim::Native::IR::Simulator',
  'circt/sim/verilator' => 'CIRCT::Sim::Native::Verilog::Verilator::Runtime',
  'circt/sim/arcilator' => 'CIRCT::Sim::Native::MLIR::Arcilator::Runtime',
  'circt/sim/gates' => 'CIRCT::Sim::Native::Netlist::Simulator',
  'circt/test' => 'CIRCT::Test',
  'circt/diagram' => 'CIRCT::Diagram',
  'circt/debug' => 'CIRCT::Debug',
  'circt/tui' => 'CIRCT::TUI',
  'circt/cli' => 'CIRCT::CLI',
  'circt' => 'CIRCT::Verifier'
}

# Even a prebuilt package or a populated user cache cannot supply a
# compiler to these shell probes. Calling the bridge must fail immediately.
env = { 'RUBYOPT' => nil, 'BUNDLE_GEMFILE' => nil, 'RUBYLIB' => nil, 'PATH' => '',
        'CIRCT_HOST_BIN' => File.expand_path('nonexistent-compiler') }
entries.each do |entry, constant|
  code = <<~'RUBY'
    require 'rubygems'
    entry, constant = ARGV
    name = entry.tr('/_', '-')
    gem name, '= 0.2.0.pre.1'
    declared = Gem.loaded_specs.keys
    require entry
    Object.const_get(constant)
    spec = Gem.loaded_specs.fetch(name)
    source = File.join(spec.full_gem_path, 'lib', "#{entry}.rb")
    abort "#{entry} came from outside the installed package" unless $LOADED_FEATURES.include?(source)
    extra = (Gem.loaded_specs.keys - declared).grep(/\Acirct(?:-|$)/)
    abort "#{entry} loaded undeclared dependencies: #{extra}" unless extra.empty?

    if defined?(CIRCT::Backends)
      expected = {
        'circt/sim/rust' => %i[interpreter jit compiler],
        'circt/sim/arcilator' => [:arcilator],
        'circt/sim/verilator' => [:verilator],
        'circt' => %i[interpreter jit compiler arcilator verilator]
      }
      actual = CIRCT::Backends.default.entries.keys
      abort "Unexpected backends for #{entry}: #{actual}" unless expected.fetch(entry, []).sort == actual.sort
    end

    if entry == 'circt/core'
      require 'circt/verifier'
      require 'rhdl/codegen/source/component_tree'
      abort 'Core pulled in the Ruby interpreter' if defined?(RHDL::Sim::Component)
      abort 'Missing host sources' unless CIRCT::Host::SOURCES.all? { |file| File.file?(file) && !File.symlink?(file) }
    elsif %w[circt/support circt/dsl circt/components circt/sim/ruby].include?(entry)
      abort "#{entry} pulled in a compiler" if defined?(CIRCT::Compiler) || defined?(RHDL::Codegen) || defined?(Fiddle)
      abort "#{entry} installed a compiler" if declared.include?('circt-core')
      unless entry == 'circt/sim/ruby'
        abort "#{entry} pulled in the interpreter" if defined?(CIRCT::Sim::Simulator) || defined?(CIRCT::Typed::Frame)
        abort "#{entry} installed the interpreter" if declared.include?('circt-sim-ruby')
      end
    elsif entry == 'circt/graph_interpreter'
      abort 'Graph interpreter installed a compiler' if declared.include?('circt-core')
      abort 'Graph interpreter loaded a compiler' if defined?(CIRCT::Compiler) || defined?(RHDL::Codegen)
      library = CIRCT::GraphInterpreter::Library.load.file
      abort 'Library is outside the installed gem home' unless library.start_with?(Gem.dir + File::SEPARATOR)
    elsif entry == 'circt/test'
      gate = Class.new(CIRCT::Component) do
        input :d
        output :q
        behavior { q <= ~d }
      end
      CIRCT::Test.simulate_raw(gate, backend: :ruby) do |dut|
        abort 'Explicit Ruby loaded the graph library' if defined?(CIRCT::GraphInterpreter)
        dut.poke(:d, 1).expect(:q, 0)
      end
      CIRCT::Test.simulate_raw(gate) do |dut|
        abort 'Test harness ignored installed Rust interpreter' unless dut.backend == :graph
        dut.poke(:d, 0).expect(:q, 1)
      end
    elsif entry == 'circt/sim'
      require 'fiddle'
      version = Gem.loaded_specs.fetch('fiddle').version.to_s
      abort "Activated Fiddle #{version} but loaded #{Fiddle::VERSION}" unless Fiddle::VERSION == version
    elsif entry == 'circt/sim/verilator'
      tool = RHDL::Codegen::Verilog::Toolchain
      abort 'Wrong Verilator pin' unless tool.compatible?('Verilator 5.048 2026-04-26')
      abort 'Accepted a different release' if tool.compatible?('Verilator 5.048-devel')
      begin
        tool.check!
        abort 'Missing Verilator went undetected'
      rescue LoadError => e
        raise unless e.message.include?(tool::VERSION)
      end
    elsif entry == 'circt'
      require 'rhdl'
      require 'rhdl/cli'
      abort 'Missing Ruby interpreter' unless defined?(CIRCT::Typed::Frame) && defined?(CIRCT::Sim::Simulator)
      abort 'Incompatible legacy require' unless CIRCT::HDL.equal?(RHDL::HDL)
      gate = Class.new(CIRCT::Component) do
        input :d
        output :q
        behavior { q <= ~d }
      end
      dut = gate.new
      abort 'Full SDK did not select the graph interpreter' unless dut.backend == :graph
      dut.poke(:d, 1).expect(:q, 0)
      dut.close
      ENV['CIRCT_GRAPH_LIBRARY'] = File.expand_path('missing-graph-library')
      begin
        gate.new
        abort 'Full SDK silently substituted a hardware interpreter'
      rescue CIRCT::GraphInterpreter::Error => e
        raise unless e.message.include?('missing-graph-library')
      end
      abort 'Lost explicit Ruby simulation' unless gate.new(backend: :ruby).backend == :ruby
    end
  RUBY
  system(env, RbConfig.ruby, '-e', code, entry, constant, exception: true)
end

# Legacy tool entry points must also work in a fresh interpreter, without
# the umbrella gem loading the Ruby simulator or debugger on their behalf.
%w[rhdl/debug rhdl/tui].each do |entry|
  program = <<~'RUBY'
    require ARGV.first
    sim = if ARGV.first == 'rhdl/tui'
            RHDL::TUI::SimulatorTUI.new.simulator
          else
            RHDL::Debug::DebugSimulator.new
          end
    abort 'Missing debug simulator' unless sim.is_a?(RHDL::Sim::Simulator)
    sim.add_clock(RHDL::Sim::Clock.new('clk'))
    sim.probe(RHDL::Sim::Wire.new('data', width: 8))
    abort 'Debugger loaded a compiler' if defined?(CIRCT::Compiler) || defined?(RHDL::Codegen)
  RUBY
  system(env, RbConfig.ruby, '-e', program, entry, exception: true)
end

# Check lazy selection after requiring just the DSL, explicit Ruby, and
# the three pure Ruby lib directories alone on the load path.
paths = %w[circt-support circt-dsl circt-sim-ruby].map do |name|
  File.join(Gem::Specification.find_by_name(name, '= 0.2.0.pre.1').full_gem_path, 'lib')
end
reference = <<~'RUBY'
  require 'circt/dsl'
  abort 'declaration loaded a backend' if defined?(CIRCT::GraphInterpreter) || defined?(CIRCT::Typed::Frame)
  require 'circt/sim/ruby' if ARGV.first == 'reference'
  class AndGate < CIRCT::Component
    include CIRCT::DSL::Behavior
    input :a
    input :b
    output :y
    behavior { y <= a & b }
  end
  gate = AndGate.new('and')
  [0, 1].product([0, 1]).each do |a, b|
    gate.set_input(:a, a)
    gate.set_input(:b, b)
    gate.propagate
    abort 'wrong reference result' unless gate.get_output(:y) == (a & b)
  end
  expected = ARGV.first == 'graph' ? :graph : :ruby
  abort "expected #{expected}, got #{gate.backend}" unless gate.backend == expected
  abort 'implicit simulation loaded the compiler' if defined?(CIRCT::Session)
  abort 'reference loaded Fiddle' if expected == :ruby && defined?(Fiddle)
  gate.close
  if RHDL.minimal_runtime?
    abort 'minimal reference loaded compiler or gems' if defined?(Gem) || defined?(CIRCT::Compiler) || defined?(CIRCT::NativeCore)
  end
RUBY
system(env, RbConfig.ruby, '-e', reference, 'graph', exception: true)
system(env, RbConfig.ruby, '-e', reference, 'reference', exception: true)
system(env, RbConfig.ruby, '--disable-gems', '-I', paths.join(File::PATH_SEPARATOR), '-e', reference, exception: true)
system(env.merge('RHDL_MINIMAL_RUNTIME' => '1'), RbConfig.ruby, '--disable-gems', '-I',
       paths.join(File::PATH_SEPARATOR), '-e', reference, exception: true)
system(env.merge('RHDL_MINIMAL_RUNTIME' => '1'), RbConfig.ruby, '--disable-gems', '-I',
       paths.join(File::PATH_SEPARATOR), File.join(__dir__, 'vector_ports.rb'), exception: true)
puts "Loaded #{entries.length} SDK gems independently and ran the tool-free interpreter."
