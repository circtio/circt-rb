# frozen_string_literal: true

# Before loading circt-sim-ruby, define a hierarchy and multiple independent
# clocked designs. The interpreter must also work when attached this late.
require 'circt/dsl'

class Decoder < CIRCT::Component
  include CIRCT::DSL::Behavior
  input :sel, width: 2
  input :a, width: 4
  output :y, width: 4
  output :valid
  output :priority, width: 4

  behavior do
    shifted = local(:shifted, a[2..0].concat(lit(0, width: 1)), width: 4)
    case_of sel do |branches|
      branches.when([0, 1]) do
        y <= shifted
        valid <= 1
      end
      branches.when(2) { y <= ~a }
      branches.default do
        y <= 0
        valid <= 0
      end
    end
    if_chain do |branches|
      branches.when_cond(sel == 1) { priority <= a }
      branches.when_cond(sel < 2) { priority <= shifted }
    end
  end
end

class EnabledMemory < CIRCT::Component
  include CIRCT::DSL::Memory
  input :clk
  input :enable
  input :write
  input :addr
  input :data, width: 4
  output :q, width: 4
  memory :bank, depth: 2, width: 4, initial: [1, 2]
  sync_write :bank, clock: :clk, enable: [:write, :&, :enable], addr: :addr, data: :data
  sync_read :q, from: :bank, clock: :clk, addr: :addr
end

class SharedClock < CIRCT::SequentialComponent
  include CIRCT::DSL::Sequential
  input :clk
  input :addr
  output :q
  output :value, width: 4
  sequential clock: :clk do
    q <= addr
  end

  include CIRCT::DSL::Memory
  memory :bank, depth: 2, width: 4, initial: [5, 9]
  sync_read :value, from: :bank, clock: :clk, addr: :addr
end

class DecodeState < CIRCT::SequentialComponent
  include CIRCT::DSL::StateMachine
  input :clk
  input :rst
  input :start
  output :busy
  state_machine clock: :clk, reset: :rst do
    state :idle, value: 0 do
      output busy: 0
      transition to: :run, when_cond: :start
    end
    state :run, value: 1 do
      output busy: 1
      transition to: :idle, after: 2
    end
    initial_state :idle
  end
end

class Delay < CIRCT::SequentialComponent
  include CIRCT::DSL::Sequential
  parameter :bits, default: 2
  input :clk
  input :rst_n
  input :d, width: :bits
  output :q, width: :bits
  sequential clock: :clk, reset: :rst_n, reset_values: {q: 0} do
    q <= d
  end
end

class Pipeline < CIRCT::Component
  parameter :bits, default: 4
  input :clk
  input :rst_n
  input :d, width: :bits
  output :q, width: :bits
  instance :first, Delay, bits: :bits
  instance :last, Delay, bits: :bits
  port :clk => [:first, :clk], :rst_n => [:first, :rst_n], :d => [:first, :d]
  port :clk => [:last, :clk], :rst_n => [:last, :rst_n]
  port [:first, :q] => [:last, :d]
  port [:last, :q] => :q
end

def tick(dut, **inputs)
  inputs.each { |name, value| dut.set_input(name, value) }
  [0, 1].each do |clk|
    dut.set_input(:clk, clk)
    dut.propagate
  end
end

abort 'Declared designs started simulation' if defined?(CIRCT::Sim::Simulator)
decoder = Decoder.new
events = []
decoder.outputs.fetch(:y).on_change { |value| events << value.to_i }
decoder.set_input(:a, 6)
raise 'A direct read returned a stale output' unless decoder.get_output(:y) == 12
raise 'A direct read advanced the simulation' unless decoder.cycle.zero? && events.empty?
[[12, 1, 12], [12, 1, 6], [9, 0, 0], [0, 0, 0]].each_with_index do |values, index|
  decoder.set_input(:sel, index)
  decoder.propagate
  observed = %i[y valid priority].map { |port| decoder.get_output(port) }
  raise 'Incorrect branch result' unless observed == values
end
raise 'A direct read consumed a wire event' unless events == [12, 9, 0]

class PriorityRead < CIRCT::Component
  clocked!
  input :index, width: 12
  output :value, width: 12
  output :saved, width: 12
  output :negative, type: sint(4)
  behavior do
    q = reg(:q, uint(12), preset: 13)
    q <= index
    saved <= q
    negative <= lit(-1, type: sint(4))
    choice = lit(0, width: 12)
    3072.times { |i| choice = mux(index == i, lit(i + 1, width: 12), choice) }
    value <= choice
  end
end

priority = PriorityRead.new
raise 'The preset was hidden before propagation' unless priority.get_output(:saved) == 13
raise 'A direct read lost the signed bit pattern' unless priority.get_output(:negative) == 15 && priority.peek(:negative) == -1
{ 0 => 1, 3071 => 3072, 3072 => 0 }.each do |input, expected|
  priority.set_input(:index, input)
  raise 'Incorrect priority-chain result' unless priority.get_output(:value) == expected
end
priority.set_input(:clock, 1)
raise 'A direct read consumed the clock edge' unless priority.get_output(:saved) == 13
priority.propagate
raise 'The pending clock edge was lost' unless priority.get_output(:saved) == 3072

ram = EnabledMemory.new
tick(ram, addr: 1, enable: 1, write: 1, data: 9)
raise 'Read observed a pending write' unless ram.get_output(:q) == 2
tick(ram, enable: 0, data: 7)
tick(ram, write: 0)
raise 'Disabled memory write changed storage' unless ram.get_output(:q) == 9

mixed = SharedClock.new
tick(mixed, addr: 1)
raise 'Memory hid the register scheduler' unless mixed.get_output(:q) == 1 && mixed.get_output(:value) == 9

state = DecodeState.new
[1, 1, 0, 1].each do |expected|
  tick(state, start: 1)
  raise 'Incorrect delayed transition' unless state.get_output(:busy) == expected
end
state.set_input(:rst, 1)
state.propagate
raise 'State machine did not reset' unless state.get_output(:busy).zero?

pipe = Pipeline.new
[0, 9, 6].each_with_index do |expected, index|
  tick(pipe, rst_n: 1, d: [9, 6, 4][index])
  raise 'Pipeline lost pre-edge data' unless pipe.get_output(:q) == expected
end
pipe.set_input(:rst_n, 0)
pipe.propagate
raise 'Pipeline ignored asynchronous reset' unless pipe.get_output(:q).zero?

# Separate top-level frames must agree on the inputs at an edge, just like
# the two stages of Pipeline. The same edge also writes the sampled state.
[false, true].each do |reverse|
  first, last = Array.new(2) { Delay.new(bits: 4) }
  memory = EnabledMemory.new
  sim = RHDL::Sim::Simulator.new
  clock = sim.add_clock(RHDL::Sim::Clock.new('clk'))
  stages = [first, last, memory]
  stages.reverse! if reverse
  stages.each do |part|
    CIRCT::Component.connect(clock, part.inputs.fetch(:clk))
    sim.add_component(part)
  end
  CIRCT::Component.connect(first.outputs.fetch(:q), last.inputs.fetch(:d))
  CIRCT::Component.connect(first.outputs.fetch(:q), memory.inputs.fetch(:data))
  [first, last].each { |part| part.set_input(:rst_n, 1) }
  memory.set_input(:enable, 1)
  memory.set_input(:write, 1)
  [9, 6, 4].zip([0, 9, 6], [1, 0, 9]).each do |data, previous, older|
    first.set_input(:d, data)
    sim.run(1)
    raise 'External pipeline sampled new data' unless last.get_output(:q) == previous
    raise 'RAM sampled the wrong write data' unless memory.mem_read(:bank, 0) == previous
    raise 'RAM observed an extra write edge' unless memory.get_output(:q) == older
  end
  raise 'Unexpected clock count' unless clock.cycle_count == 3 && sim.time == 3
end

single = Delay.new
peripheral = Struct.new(:calls) { def propagate = self.calls += 1 }.new(0)
single.add_subcomponent(:monitor, peripheral)
sim = RHDL::Sim::Simulator.new
sim.add_component(single)
clock = sim.add_clock(RHDL::Sim::Clock.new('clk'))
CIRCT::Component.connect(clock, single.inputs.fetch(:clk))
sim.run(2)
raise 'Settling advanced a peripheral' unless peripheral.calls == 4

class RouterWidths < CIRCT::Component
  parameter :inputs, default: 4
  parameter :outputs, default: -> { @inputs + 1 }
  parameter :cycle, default: 7
  input :x, width: :inputs
  output :y, width: :outputs
  behavior { y <= x + param(:cycle) }
end

router = RouterWidths.new(inputs: 5)
router.poke(:x, 31).evaluate.expect(:y, 38)
raise 'Parameters replaced the simulator state' unless router.cycle.zero? && router.parameter_values[:cycle] == 7

abort 'Reference loaded a compiler' if defined?(RHDL::Codegen) || defined?(RHDL::Synth) || defined?(Fiddle)
puts 'Checked late-bound case logic, enabled memory, state machines and a two-stage register pipeline.'
