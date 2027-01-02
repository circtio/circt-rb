# frozen_string_literal: true

# The only automatic fallback is a software callback. Deliberately remove
# the library to distinguish that policy from catching a native load error.
require 'circt/graph_interpreter'

class SoftwareDevice < CIRCT::Component
  input :d, width: 8
  output :q, width: 8

  def initialize(name = nil)
    super
    @counter = 0
  end

  def propagate
    @counter += 1
    out_set(:q, in_val(:d) + @counter)
  end
end

class RubyPredicate < CIRCT::Component
  input :clk
  input :enable
  output :active
  state_machine clock: :clk do
    state :idle, value: 0 do
      output active: 0
      transition to: :busy, when_cond: -> { in_val(:enable) == 1 }
    end
    state :busy, value: 1 do
      output active: 1
    end
    initial_state :idle
  end
end

class HardwareDevice < CIRCT::Component
  input :d, width: 8
  output :q, width: 8
  behavior { q <= ~d }
end

def reject(error)
  yield
  raise "Expected #{error}"
rescue error
  true
end

ENV['CIRCT_GRAPH_LIBRARY'] = File.expand_path('absent_graph_library')
software = SoftwareDevice.new('host')
software.set_input(:d, 7)
software.propagate
raise unless software.get_output(:q) == 8 && software.peek(:q) == 8 && software.backend == :ruby
raise unless SoftwareDevice.new(backend: :ruby).backend == :ruby
reject(CIRCT::Typed::Unsupported) { SoftwareDevice.new(backend: :graph) }
machine = RubyPredicate.new
raise unless machine.backend == :ruby
machine.poke(:enable, 1).poke(:clk, 1).commit.expect(:active, 1)
reject(CIRCT::Typed::Unsupported) { RubyPredicate.new(backend: :graph) }
reject(CIRCT::GraphInterpreter::Error) { HardwareDevice.new }
reject(CIRCT::GraphInterpreter::Error) { HardwareDevice.new(backend: :graph) }
reject(CIRCT::GraphInterpreter::Error) { HardwareDevice.elaborate.simulate { raise } }
reject(CIRCT::Typed::Unsupported) { HardwareDevice.new(backend: :bogus) }
HardwareDevice.new(backend: :ruby).poke(:d, 0x55).expect(:q, 0xaa)
puts 'Verified callback selection and hard failure for a missing graph interpreter.'
