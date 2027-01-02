# frozen_string_literal: true

ENV['BACKENDS'] ? require('circt') : require('circt/dsl')

module ReflectionTests
  extend CIRCT::Typed::Types
  WORD = mixed_vec(uint(3), sint(5))

  class Stage < CIRCT::Component
    clocked!
    parameter :bits, default: 8
    input :advance, bool
    input :d, uint(:bits)
    output :q, uint
    behavior do
      saved = reg(:saved, uint(bits), init: 0)
      when_(advance) { saved <= d.add_wrap(1) }.otherwise { saved <= d }
      q <= saved
      cover(advance, name: :advances)
    end
  end

  class Board < CIRCT::Component
    clocked!
    io :sender, flipped(decoupled(WORD))
    output :done, WORD
    behavior do
      a = instance(:a, Stage)
      b = instance(:b, Stage)
      a.d <= sender.bits.as_uint
      a.advance <= sender.valid
      b.d <= a.q
      b.advance <= false
      sender.ready <= true
      done <= b.q.as_type_of(WORD)
    end
  end

  class History < CIRCT::Component
    clocked!
    input :sample, uint(4)
    input :addr, uint(4)
    output :previous, uint(4)
    behavior do
      bank = sync_read_mem(:history, uint(4), depth: 16)
      bank.write(addr, sample)
      previous <= bank[addr]
    end
  end

  def self.run
    design = Board.elaborate
    before = Marshal.dump(design.native_graph)
    root = design.mirror
    raise unless root.ports.map(&:name) == %i[clock reset sender done]
    raise unless root.instances(Stage).map(&:path) == [[:a], [:b]]
    raise unless root.instances(Board, deep: true).empty?
    raise unless root.definitions(Stage).size == 1
    raise unless root[:a].parent.equal?(root) && root[:a].parameters == {bits: 8}
    raise unless root[:a].ports.map(&:name) == %i[clock reset advance d q]
    raise unless root[:a, :q].width == 8 && root[:a, :saved].register?
    raise unless root.registers.empty? && root.registers(deep: true).size == 2
    raise unless root[:a, :saved].clock.path == [:a, :clock] && root[:a, :saved].reset.name == :reset
    raise unless root[:a, :saved].source_location.first.end_with?('reflection.rb')
    raise unless root[:a].operations(:add_wrap).size == 1 && root.checks(:cover, deep: true).size == 2
    raise unless root[:a, :saved].drivers.map { |d| d.guards.first.last } == [true, false]
    raise unless root[:a, :saved].drivers.last.source.path == [:a, :d]
    raise unless root[:b, :d].drivers.first.source.path == [:a, :q]
    raise unless root[:sender, :ready].direction == :output
    raise unless root[:sender].leaves.map(&:direction) == %i[output input input input]
    raise unless root[:sender, :bits, 1].width == 5 && root[:sender, :bits, 1].type.signed?
    raise unless root[:sender, :bits, 1].path == [:sender, :bits, :_1]
    raise unless root[:sender, :bits].type.equivalent?(WORD)
    raise if root[:sender, :bits].type.equivalent?(mixed_vec(uint(4), sint(5)))
    raise if WORD.equivalent?(WORD.flipped)
    raise unless WORD.equivalent?(WORD.flipped, directions: false)
    raise if uint(8).equivalent?(sint(8)) || uint(8).equivalent?(uint)
    raise unless History.mirror.memories(sync: false).empty?
    mem = History.mirror[:history]
    raise unless mem.depth == 16 && mem.readers.size == 1 && mem.writers.size == 1
    raise unless mem.writers.first.clock.name == :clock && mem.readers.first.address.name == :addr
    raise 'Reflection mutated the circuit' unless before == Marshal.dump(design.native_graph)

    exercise = lambda do |dut|
      dut.poke([:sender, :bits, 0], 3).poke([:sender, :bits, 1], -6).poke([:sender, :valid], 1)
      dut.step(cycles: 2).expect([:done, 0], 4).expect([:done, 1], -6)
    end
    if ENV['BACKENDS']
      ENV.fetch('BACKENDS').split(',').each do |name|
        CIRCT::Test.simulate(Board, backend: name.to_sym, &exercise)
      end
    else
      exercise.call(Board.new.reset)
    end
    puts 'Checked hierarchy, types, directions, guards, memory ports, checks and MixedVec indexing.'
  end
end
ReflectionTests.run
