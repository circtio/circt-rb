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

class HostAndHardware < CIRCT::Component
  input :d, width: 8
  output :q, width: 8
  behavior { q <= ~d }

  def propagate
    out_set(:q, in_val(:d) + 1)
  end
end

class ClockedHost < CIRCT::Component
  clocked!
  output :q, uint(8)

  def initialize
    super
    @prev_clk = @counter = 0
  end

  def propagate
    level = in_val(:clock)
    @counter += 1 if @prev_clk.zero? && level == 1
    @prev_clk = level
    out_set(:q, @counter)
  end
end

class WithSoftware < CIRCT::Component
  clocked!
  input :d, uint(8)
  output :first, uint(8)
  output :second, uint(8)
  output :edges, uint(8)
  behavior do
    left = instance(:left, SoftwareDevice)
    right = instance(:right, SoftwareDevice)
    timer = instance(:timer, ClockedHost)
    left.d <= d
    right.d <= left.q
    first <= left.q
    second <= right.q
    edges <= timer.q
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
software.poke(:d, 10).commit.expect(:q, 12)
raise 'A commit must run a software callback once' unless software.cycle == 1
definition = SoftwareDevice.elaborate(top_name: 'Host')
definition.simulate do |model|
  raise 'Software host elaborated twice' unless model.definition.equal?(definition)
  model.poke(:d, 8).commit.expect(:q, 9)
  model.commit.expect(:q, 10)
end
reject(CIRCT::Typed::Unsupported) { definition.simulate(backend: :graph) { raise } }
reject(CIRCT::Typed::Unsupported) { WithSoftware.new(backend: :graph) }
WithSoftware.elaborate.simulate do |model|
  raise 'Missed a nested host callback' unless model.backend == :ruby
  %i[left right timer].each do |name|
    raise 'Lost software instance name' unless model.subcomponents[name].name == "#{model.name}.#{name}"
  end
  model.poke(:d, 10).step.expect(:first, 11).expect(:second, 1).expect(:edges, 1)
  # No side effects on peeks and settling. Both callbacks sample the
  # previous frame even when their instances are wired in sequence.
  model.evaluate.evaluate.expect(:first, 11).expect(:second, 1)
  model.poke(:d, 18).step.expect(:first, 20).expect(:second, 13).expect(:edges, 2)
  raise 'Software callback ran more than once' unless model.subcomponents[:left].cycle == 2
  raise 'Lost the nested input' unless model.subcomponents[:right].in_val(:d) == 11
end
WithSoftware.new.poke(:d, 1).step.expect(:first, 2).expect(:second, 1).expect(:edges, 1)
HostAndHardware.new.poke(:d, 2).commit.evaluate.expect(:q, 3)
ClockedHost.elaborate.simulate do |model|
  model.step(cycles: 3).expect(:q, 3)
  raise unless model.cycle == 3
end
HostAndHardware.elaborate.simulate(backend: :ruby) { |m| m.poke(:d, 2).commit.expect(:q, 253) }
reject(CIRCT::GraphInterpreter::Error) { HostAndHardware.elaborate.simulate { raise } }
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
