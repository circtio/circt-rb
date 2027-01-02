# frozen_string_literal: true

# Run in an empty project. A pure compiler client can ingest and export
# verified designs without a Ruby hardware frontend or a simulator.
require 'circt/core'
firrtl = <<~FIR
  FIRRTL version 5.1.0
  circuit External:
    public module External:
      input a: UInt<8>
      input b: UInt<8>
      output y: UInt<8>
      connect y, xor(a, b)
FIR
external = CIRCT.compile(firrtl, frontend: :firrtl)
raise 'FIRRTL input was lost' unless external.firrtl == firrtl && external.top_name == 'External'
raise 'Missing hardware' unless external.operations.map(&:name).include?('comb.xor')
File.write('tiny.sv', 'module tiny(input [7:0] a, b, output [7:0] y); assign y = a ^ b; endmodule')
compiled = CIRCT.compile('tiny.sv', frontend: :systemverilog, top: 'tiny')
raise 'Unexpected frontend dependency' if defined?(CIRCT::DSL)
raise 'Wrong export' unless CIRCT::Codegen.verilog(compiled).include?('module tiny')
raise 'Unexpected component discovery' unless CIRCT::Codegen.discover_components.empty?
begin
  CIRCT.compile('missing.vhd', frontend: :vhdl)
  raise 'Expected explicit import dependency'
rescue CIRCT::FrontendError => error
  raise unless error.message.include?('circt/import')
end

require_relative 'compiler_frontends'
require 'circt/import'
report = CIRCT::Import.from_mlir(compiled.bytecode, top: 'tiny', strict: true)
raise 'Typed import failed' unless report.success? && report.modules.map(&:name) == ['tiny']

require 'circt/raise'

def check_raised_xor(component, a, b)
  definition = component.elaborate
  %i[ruby graph].each do |engine|
    definition.simulate(backend: engine) do |dut|
      raise "Expected #{engine}, got #{dut.backend}" unless dut.backend == engine
      dut.set_input(:a, a)
      dut.set_input(:b, b)
      dut.propagate
      raise "Wrong #{engine} result for #{definition.name}" unless dut.get_output(:y) == (a ^ b)
    end
  end
end

# Check that source readers survive a real gem install. The Verilog path
# additionally uses the optional, pinned Python environment in CI.
sources = { 'External' => CIRCT::Import.from_firrtl(firrtl) }
if ENV['CIRCT_SLANG_PYTHON']
  sources['tiny'] = CIRCT::Import.from_source('tiny.sv', frontend: :systemverilog, top: 'tiny')
end
sources.each do |name, source|
  fresh = CIRCT::Raise.to_components(source, top: name, strict: true)
  raise fresh.diagnostics.map(&:message).join("\n") unless fresh.success?

  cell = fresh.components.fetch(name)
  check_raised_xor(cell, 0xc3, 0x3c)

  design = cell.to_circt_design(top_name: name, fresh: true)
  raise "Unexpected replay of #{name}" unless design.source_map.values.uniq == [:generated]
end

raised = CIRCT::Raise.to_components(compiled.mlir, top: 'tiny', strict: true)
raise 'Could not raise verified MLIR' unless raised.success?

component = raised.components.fetch('tiny')
check_raised_xor(component, 0x5a, 0xff)

# Re-enter through Ruby elaboration, never reuse the original import's MLIR.
regenerated = CIRCT.compile(component, frontend: :ruby, top: 'regenerated', fresh: true)
raise 'Missing FIRRTL stage' unless regenerated.provenance.fetch('lowering') == 'firrtl'
replayed = CIRCT.compile(regenerated.firrtl, frontend: :firrtl)
raise 'Inconsistent FIRRTL lowering' unless replayed.bytecode == regenerated.bytecode
raise 'Unexpected design identity' unless regenerated.top_name == 'regenerated' &&
                                         regenerated.fingerprint != compiled.fingerprint

require 'circt/sim/rust'
[external, regenerated, replayed].each do |design|
  CIRCT::Session.open(design, backend: :interpreter) do |sim|
    sim.poke(:a, 0x5a).poke(:b, 0xff).evaluate.expect(:y, 0xa5)
  end
end
puts 'Verified standalone FIRRTL input, import, Ruby re-elaboration and native simulation.'
