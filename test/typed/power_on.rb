# frozen_string_literal: true

require 'circt' if ENV['BACKENDS']
require 'circt/test'

class StateBlock < CIRCT::Component
  clocked!
  WORD = bundle(tag: sint(7), payload: vec(2, uint(80)))
  input :store, bool
  input :address, uint(2)
  input :inword, WORD
  output :remembered, WORD
  output :forced, uint(4)
  output :count, uint(12)
  output :contents, uint(8)
  output :fixed, uint(8)
  behavior do
    saved = reg(:saved, WORD)
    code = reg(:code, uint(4), preset: 13, init: 2)
    n = reg(:n, uint(12))
    storage = memory(:storage, uint(8), depth: 4)
    fixed <= memory(:constant, uint(8), depth: 4, initial: [12, 16, 18, 20])[address]
    n <= n.add_wrap(1)
    when_(store) do
      saved.tag <= inword.tag
      saved.payload[address[0]] <= inword.payload[address[0]]
      code <= 5
      storage[address] = 99
    end
    remembered <= saved
    forced <= code
    count <= n
    contents <= storage[address]
  end
end

class Startup < CIRCT::Component
  clocked!
  input :write_enable, bool
  input :addr, uint(2)
  input :d, StateBlock::WORD
  output :q, StateBlock::WORD
  output :count, uint(12)
  output :forced, uint(4)
  output :contents, uint(8)
  output :fixed, uint(8)
  behavior do
    child = instance(:state, StateBlock)
    child.store <= write_enable
    child.address <= addr
    child.inword <= d
    q <= child.remembered
    count <= child.count
    forced <= child.forced
    contents <= child.contents
    fixed <= child.fixed
  end
end

def observe_power_on(engine, seed)
  CIRCT::Test.simulate_raw(Startup, backend: engine, seed: seed, randomize: :all) do |dut|
    raise "Expected #{engine} initialization, got #{dut.backend}" unless dut.backend == engine
    dut.poke(:write_enable, 0).poke(:addr, 0).evaluate
    raise if dut.unknown_startup.empty?
    dut.expect(:forced, 13)
    record = dut.peek(:q)
    count = dut.peek(:count)
    contents = Array.new(4) do |i|
      dut.poke(:addr, i).evaluate.expect(:fixed, [12, 16, 18, 20][i])
      dut.peek(:contents)
    end
    dut.reset.expect(:forced, 2).expect(:q, record).expect(:count, (count + 1) & 4095)
    dut.poke(:write_enable, 1).poke(:addr, 1).poke(:d, tag: -3, payload: [0, 1 << 79]).step
    dut.expect(:q, tag: -3, payload: [record[:payload][0], 1 << 79]).expect(:forced, 5).expect(:contents, 99)
    dut.poke(:write_enable, 0).reset.expect(:forced, 2).expect(:contents, 99)
    [record, count, contents]
  end
end

reference = observe_power_on(:ruby, 676)
raise 'Seed had no effect' if observe_power_on(:ruby, 677) == reference
ENV.fetch('BACKENDS', 'ruby').split(',').each do |name|
  other = observe_power_on(name.to_sym, 676)
  raise "#{name} startup differs: #{reference.inspect} != #{other.inspect}" unless other == reference
  puts "Checked seeded power-on state and reset priority on #{name}."
end

# No test option should leak into subsequent elaborations.
fresh = Startup.new
fresh.expect(:forced, 13)
begin
  fresh.peek(:count)
  raise 'Randomization persisted'
rescue CIRCT::Typed::UnknownValue
end
