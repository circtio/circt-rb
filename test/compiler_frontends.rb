# frozen_string_literal: true

# The native compiler and Ruby frontend work together even when a consumer
# has no reference simulator installed. Exercise inferred and explicit declarations.
require 'circt/dsl'

class UnannotatedXor < CIRCT::Component
  parameter :bits, default: 8
  input :a, width: :bits
  input :b, width: :bits
  output :y, width: :bits
  behavior { y <= a ^ b }
end

class AnnotatedXor < CIRCT::Component
  parameter :bits, default: 8
  input :a, type: uint(:bits)
  input :b, width: :bits, type: :uint
  output :y, type: uint(:bits)
  behavior { y <= a ^ b }
end

if ARGV.include?('--isolated')
  abort 'Ruby simulator installed' unless Gem::Specification.find_all_by_name('circt-sim-ruby').empty?
  abort 'DSL loaded a compiler at declaration' if defined?(CIRCT::Compiler)
end

[UnannotatedXor, AnnotatedXor].each do |generator|
  # The first direct call must activate the compiler on its own, without
  # requiring circt/core or relying on a component method to load it first.
  design = CIRCT.compile(generator, frontend: :ruby, parameters: {bits: 5}, fresh: true)
  direct = generator.to_circt_design(parameters: {bits: 5}, fresh: true)
  raise "Wrong ports for #{generator}" unless design.interface.map(&:width) == [5, 5, 5]
  raise "Wrong hardware for #{generator}" unless design.operations.map(&:name).include?('comb.xor')
  raise "Compiler disagreed with #{generator}" unless direct.bytecode == design.bytecode
end

abort 'Compiled through the Ruby interpreter' if defined?(CIRCT::Typed::Frame) || defined?(CIRCT::Sim::Simulator)
abort 'Activated the Ruby simulator' if Gem.loaded_specs.key?('circt-sim-ruby')
puts 'Compiled unannotated and annotated hardware without the Ruby simulator.'
