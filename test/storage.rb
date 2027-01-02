# frozen_string_literal: true

# The two storage APIs must meet before either simulation or native compilation.
require 'circt/dsl'

class ScratchPad < CIRCT::Component
  include CIRCT::DSL::Memory
  input :addr, width: 3
  input :clk
  input :enable, width: 2
  input :din, width: 8
  output :q, width: 8
  output :comb, width: 8
  output :decoded, width: 2
  memory :ram, depth: 3, width: 8, initial: [0x121, 0x12] do |mem|
    mem.write_port clock: :clk, enable: [:enable, :&, [:din, :^, 1]], addr: :addr, data: :din
    mem.sync_read_port clock: :clk, enable: :enable, addr: :addr, output: :q
  end
  behavior { comb <= mem_read_expr(:ram, addr, width: 8) }
  lookup_table :decode do |t|
    t.input :addr, width: 3
    t.output :decoded, width: 2
    t.entry 1, decoded: 2
    t.default decoded: 1
  end
end

definition = ScratchPad.elaborate
ops = definition.native_graph.fetch(:modules).last.fetch(:items)
ram = ops.select { |op| op[:op] == :memory }
raise 'expected one shared bank' unless ram.size == 1 && ram.first[:initial] == %w[33 18 0]
raise 'missing user memory location' unless File.readlines(__FILE__).fetch(ram.first[:loc].last - 1).include?('memory :ram')
raise 'unexpected compiler or interpreter' if defined?(RHDL::Codegen) || defined?(CIRCT::Typed::Frame)
require 'circt/sim/ruby'
one, two = 2.times.map { ScratchPad.from_definition(definition) }
one.poke(:addr, 1).expect(:comb, 18).expect(:decoded, 2)
one.poke(:enable, 3).poke(:din, 42).poke(:clk, 1).commit.expect(:q, 18).expect(:comb, 42)
two.poke(:addr, 1).expect(:comb, 18)
one.poke(:clk, 0).evaluate.poke(:enable, 2).poke(:clk, 1).commit.expect(:q, 18)
one.poke(:clk, 0).evaluate.poke(:enable, 1).poke(:addr, 5).poke(:din, 64)
one.poke(:clk, 1).commit.expect(:q, 0).expect(:comb, 0).expect(:decoded, 1)
one.poke(:addr, 1).expect(:comb, 42)

class ConcurrentWriters < CIRCT::Component
  clocked!
  parameter :initialized, default: false
  input :address, width: 2
  input :words, type: vec(3, uint(8))
  output :result, width: 8
  behavior do
    image = param(:initialized) ? [4, 5, 6, 7] : nil
    bank = memory(:bank, uint(8), depth: 4, initial: image)
    3.times { |i| bank.write(address, words[i]) }
    result <= bank.read(address)
  end
end

bank = ConcurrentWriters.new
bank.poke(:address, 2).poke(:words, [3, 3, 3]).step.expect(:result, 3)
bank.poke(:words, [3, 5, 3]).step
begin
  bank.peek(:result)
  raise 'A later write masked a conflicting word'
rescue CIRCT::Typed::UnknownValue
  # No single word represents the three simultaneous writes.
end
bank.poke(:words, [5, 5, 5]).step.expect(:result, 5)

# Initialized storage is a vector register with source-ordered updates.
image = ConcurrentWriters.new(initialized: true)
image.poke(:address, 2).expect(:result, 6)
image.poke(:words, [3, 9, 1]).step.expect(:result, 1)
image.poke(:address, 1).expect(:result, 5)
puts 'Checked memory declaration, collision timing, hold, wide address guards, table defaults and independent frames.'
