# frozen_string_literal: true

ENV['BACKENDS'] ? require('circt') : require('circt/components')

module IPTests
  extend CIRCT::Typed::Types
  PACKET = bundle(address: uint(3), data: uint(12))

  def self.run(generator, **params)
    if ENV['BACKENDS']
      ENV.fetch('BACKENDS').split(',').each do |name|
        CIRCT::Test.simulate(generator, backend: name.to_sym, parameters: params) { |dut| yield dut }
      end
    else
      yield generator.new(**params).reset
    end
  end

  def self.queue(entries, pipe, flow, sync)
    run(CIRCT::IP::Queue, type: PACKET, entries: entries, pipe: pipe, flow: flow, sync: sync, has_flush: true) do |dut|
      words = []
      random = Random.new(1404)
      pending = nil
      accepted = 0
      taken = 0
      dropped = 0
      240.times do |cycle|
        pending ||= {address: random.rand(8), data: cycle} if cycle < 215 && random.rand(5) > 0
        ready = cycle >= 215 || random.rand(3) > 0
        flush = cycle % 71 == 17
        dut.poke(:enq, valid: !pending.nil?, bits: pending || {address: 0, data: 0})
        dut.poke(:deq, ready: ready).poke(:flush, flush).evaluate
        dut.expect(:count, words.size)
        has_word = !words.empty? || ((flow || entries.zero?) && !pending.nil?)
        space = entries.zero? ? ready : (words.size < entries || (pipe && ready))
        dut.expect([:enq, :ready], space).expect([:deq, :valid], has_word)
        dut.expect([:deq, :bits], words.first || pending) if has_word
        if space && pending
          words << pending
          accepted += 1
          pending = nil
        end
        if has_word && ready
          words.shift || raise('Unexpected dequeue')
          taken += 1
        end
        raise 'Overflow' if words.size > entries
        if flush
          dropped += words.size
          words.clear
        end
        dut.step
      end
      raise 'Packet conservation' unless words.empty? && accepted == taken + dropped && taken > 50
    end
  end

  [[0, false, false, false], [1, true, true, false], [3, false, false, false],
   [5, false, true, true], [4, true, true, true]].each { |args| queue(*args) }

  run(CIRCT::IP::LockingRRArbiter, ports: 3, lock_count: 2) do |dut|
    dut.poke(:requests, 3.times.map { |i| {valid: true, bits: i + 50} })
    dut.poke([:out, :ready], true)
    [1, 1, 2, 2, 0, 0, 1, 1].each do |i|
      dut.expect(:chosen, i).expect([:out, :bits], i + 50)
      3.times { |j| dut.expect([:requests, j, :ready], i == j) }
      dut.step
    end
  end
  run(CIRCT::IP::LockUntilReleaseRRArbiter, ports: 2) do |dut|
    dut.poke(:requests, [{valid: true, bits: 1}, {valid: true, bits: 2}])
    dut.poke(:release, [true, false]).poke([:out, :ready], true)
    dut.step(cycles: 2).expect(:chosen, 1)
    dut.poke([:requests, 1, :valid], false).step.expect(:chosen, 1).expect([:out, :valid], false)
    dut.poke([:requests, 1, :valid], true).poke([:release, 1], true).step.expect(:chosen, 0)
  end
  run(CIRCT::IP::Pipe, type: PACKET, latency: 3) do |dut|
    dut.poke(:enq, valid: true, bits: {address: 5, data: 1234})
    dut.step.expect([:deq, :valid], false)
    dut.poke([:enq, :valid], false).step.expect([:deq, :valid], false)
    dut.step.expect(:deq, {valid: 1, bits: {address: 5, data: 1234}})
    dut.step.expect([:deq, :valid], false)
  end
  run(CIRCT::IP::Counter, modulus: 5, start: 2, stride: 3) do |dut|
    dut.poke(:enable, true)
    [2, 5, 8, 11, 14, 2, 5].each do |n|
      dut.expect(:value, n).expect(:wrap, n == 14).step
    end
  end
  run(CIRCT::IP::ShiftRegister, latency: 3, init: 0) do |dut|
    dut.poke(:enable, true).poke(:d, 11).step
    dut.poke(:d, 35).poke(:enable, false).step(cycles: 3).expect(:q, 0)
    dut.poke(:enable, true).step(cycles: 2).expect(:q, 11)
    dut.step.expect(:q, 35)
  end
  %i[fibonacci galois].each do |kind|
    run(CIRCT::IP::LFSR, width: 8, kind: kind) do |dut|
      dut.poke(:increment, true)
      sequence = 255.times.map do
        n = dut.peek(:value)
        dut.step
        n
      end
      raise 'Unexpected period' unless sequence.uniq.sort == (1..255).to_a
      dut.expect(:value, 1)
      dut.poke(:reseed, valid: true, bits: 57).step.expect(:value, 57)
      dut.poke([:reseed, :valid], false).poke(:increment, false).step.expect(:value, 57)
    end
  end
  run(CIRCT::IP::SRAM, type: vec(2, uint(8)), depth: 16, read_ports: 2, write_ports: 1,
      readwrite_ports: 1, masked: true, read_under_write: :old) do |dut|
    dut.poke(:writers, [{enable: true, address: 5, data: [42, 94], mask: [1, 1]}]).step
    dut.poke(:writers, [{enable: true, address: 5, data: [43, 91], mask: [1, 0]}])
    dut.poke(:readers, [{enable: true, address: 5}, {enable: true, address: 5}])
    dut.step.expect([:readers, 0, :data], [42, 94])
    dut.poke([:writers, 0, :enable], false)
    dut.poke(:shared, [{write: true, enable: true, address: 6, data: [7, 22], mask: [1, 1]}])
    dut.step.expect([:readers, 1, :data], [43, 94])
    dut.poke([:shared, 0, :write], false).step.expect([:shared, 0, :result], [7, 22])
  end
  puts 'Checked queue conservation, grant locking, pipeline latency, counters, random generators and masked SRAM.'
end
