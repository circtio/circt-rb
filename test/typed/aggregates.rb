# frozen_string_literal: true

if ENV['BACKENDS']
  require 'circt'
else
  require 'circt/dsl'
end

module Records
  extend CIRCT::Typed::Types
  MODE = enum(idle: 0, send: 3, stop: 5)
  PACKET = bundle(mode: MODE, data: vec(2, uint(5)), side: mixed_vec(bool, sint(4)))
  CHANNEL = bundle(valid: bool, bits: PACKET, ready: flipped(bool))

  class Stage < CIRCT::Component
    io :rx, flipped(CHANNEL)
    io :tx, CHANNEL
    behavior { tx <= rx }
  end

  class Link < CIRCT::Component
    parameter :count, default: 2
    io :rx, flipped(CHANNEL)
    io :tx, CHANNEL
    input :address, uint(1)
    output :state, MODE
    output :payload, uint
    output :selected, uint
    output :copy, PACKET
    output :ack, bool
    output :equal, bool
    behavior do
      prev = rx
      param(:count).times do |i|
        cell = instance(:"cell_#{i}", Stage)
        connect(cell.rx, prev, mode: :aligned)
        connect(cell.rx, prev, mode: :flipped)
        prev = cell.tx
      end
      tx <= prev
      payload <= prev.bits.as_uint
      selected <= prev.bits.data[address]
      copy <= payload.as_type_of(PACKET)
      equal <= (copy == prev.bits)
      state <= :idle
      switch(prev.bits.mode) do
        on(:idle) { state <= :stop }
        on(:send) { state <= :send }
        default { state <= :idle }
      end
      ack <= prev.fire
    end
  end

  class Clocks < CIRCT::Component
    clocked!
    input :slow, clock
    input :hard_reset, async_reset
    output :fast_count, uint(4)
    output :slow_count, uint(4)
    behavior do
      fast = reg(:x, uint(4), init: 0)
      with_clock_and_reset(slow, hard_reset) do
        delayed = reg(:y, uint(4), init: 9)
        delayed <= fast
        slow_count <= delayed
      end
      fast <= fast.add_wrap(1)
      fast_count <= fast
    end
  end

  def self.check_link(dut)
    [0, 1].product([0, 1], [0, 1], MODE.codes.keys).each do |valid, ready, address, mode|
      bits = {mode: MODE.codes[mode], data: [13, 24], side: [1, -3]}
      dut.poke(:rx, valid: valid, bits: bits.merge(mode: mode))
      dut.poke(:tx, ready: ready)
      dut.poke(:address, address)
      dut.evaluate
      dut.expect([:rx, :ready], ready)
      dut.expect([:tx, :valid], valid)
      dut.expect([:tx, :bits], bits)
      dut.expect(:payload, (MODE.codes[mode] << 15) | (24 << 10) | (13 << 5) | (13 << 1) | 1)
      dut.expect(:selected, bits[:data][address])
      dut.expect(:copy, bits)
      dut.expect(:equal, true)
      dut.expect(:ack, valid & ready)
      dut.expect(:state, {idle: :stop, send: :send, stop: :idle}.fetch(mode))
    end
  end

  def self.check_clocks(dut)
    dut.poke(:hard_reset, 1)
    dut.reset
    dut.expect(:fast_count, 0).expect(:slow_count, 9)
    dut.poke(:hard_reset, 0)
    dut.step(cycles: 3)
    dut.expect(:fast_count, 3).expect(:slow_count, 9)
    dut.step(:clock, :slow)
    dut.expect(:fast_count, 4).expect(:slow_count, 3)
    dut.step(:slow)
    dut.expect(:fast_count, 4).expect(:slow_count, 4)
    dut.poke(:reset, 1).poke(:hard_reset, 1).evaluate
    dut.expect(:fast_count, 4).expect(:slow_count, 9)
  end

  if ENV['BACKENDS']
    ENV.fetch('BACKENDS').split(',').each do |name|
      CIRCT::Test.simulate_raw(Link, backend: name.to_sym) { |dut| check_link(dut) }
      CIRCT::Test.simulate_raw(Clocks, backend: name.to_sym) { |dut| check_clocks(dut) }
      puts "Checked nested interfaces, hierarchy and clocks on #{name}."
    end
  else
    [0, 1, 3].each { |n| check_link(Link.new(count: n)) }
    check_clocks(Clocks.new)
    puts 'Checked nested interfaces, hierarchy and clocks in Ruby.'
  end
end
