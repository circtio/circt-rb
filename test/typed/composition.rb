# frozen_string_literal: true

require 'circt' if ENV['BACKENDS']
require 'circt/test'

class Composition < CIRCT::TypedRawComponent
  input :select, bool
  input :a, bundle(word: uint(3), tag: vec(2, sint(4)))
  input :b, bundle(word: uint(7), tag: vec(2, sint(8)))
  output :selected, bundle(word: uint(7), tag: vec(2, sint(8)))
  output :masked, bundle(word: uint(7), tag: vec(2, sint(8)))
  behavior do
    selected <= mux(select, a, b)
    masked <= and_each(select, b)
    scan = flat_io(bundle(value: flipped(uint(7)), left: uint(7), right: uint(7)))
    without_io do
      scan[:left] <= scan_left_or(scan[:value])
      scan[:right] <= scan_right_or(scan[:value])
    end
  end
end

class FlatHandshake < CIRCT::TypedRawComponent
  flat_io flipped(decoupled(uint(9)))
  io :tx, decoupled(uint(9))
  behavior do
    tx.bits <= bits
    tx.valid <= valid
    ready <= tx.ready
  end
end

class VectorClock < CIRCT::TypedComponent
  input :d, uint(5)
  output :q, uint(5)
  output :observed, bool
  output :second, uint(5)
  behavior do
    q <= reg_next(d, init: 9)
    observed <= clock.as_uint.as_bool
    child = instance(:child, EdgeChild)
    child.d <= d
    second <= child.x
  end

  class EdgeChild < CIRCT::TypedComponent
    input :d, uint(5)
    output :x, uint(5)
    behavior do
      x <= reg_next(d, init: 0)
      cover(d == 4, name: :sampled)
    end
  end
end

def check_composition(backend)
  CIRCT::Test.simulate_raw(Composition, backend: backend) do |dut|
    narrow = {word: 7, tag: [-8, 6]}
    wide = {word: 113, tag: [121, -115]}
    dut.drive(a: narrow, b: wide)
    128.times do |value|
      enabled = value.odd?
      dut.drive(value: value, select: enabled)
      dut.expect(:selected, enabled ? narrow : wide)
      dut.expect(:masked, enabled ? wide : {word: 0, tag: [0, 0]})
      dut.expect(:left, (-(value & -value)) & 127)
      dut.expect(:right, (1 << value.bit_length) - 1)
    end
  end

  CIRCT::Test.simulate_raw(FlatHandshake, backend: backend) do |dut|
    dut.drive(bits: 300, valid: true, tx: {ready: false})
    dut.expect_partial(:tx, bits: 300, valid: true).expect(:ready, false)
    dut.poke([:tx, :ready], true).expect(:ready, true)
    loc = dut.definition.mirror[:ready].drivers.fetch(0).location
    raise 'driver does not point to the assignment' unless File.readlines(__FILE__)[loc.last - 1].include?('ready <= tx.ready')
  end

  CIRCT::Test.simulate(VectorClock, backend: backend) do |dut|
    vectors = [
      {inputs: {clock: 0, d: 13}, outputs: {q: 9, observed: 0, second: 0}},
      {inputs: {clock: 1}, outputs: {q: 9, observed: 1, second: 0}},
      {inputs: {d: 4}, commit: true, outputs: {q: 4, observed: 1, second: 4}},
      {inputs: {d: 5}, commit: true, outputs: {q: 4, observed: 1, second: 4}}
    ]
    result = CIRCT::Test.check(dut, vectors)
    raise 'settle changed state' unless result == vectors.map { |v| v[:outputs] } && dut.cycle == 3
    raise 'coverage sampled at the wrong edge' unless dut.coverage == {'child.sampled' => 1}
    dut.step.expect(:q, 5).expect(:second, 5)
    dut.poke(:clock, 0).evaluate.poke(:clock, 1).evaluate.poke(:d, 4).commit
    raise 'failed to rearm' unless dut.coverage == {'child.sampled' => 2}
  end
  puts "Checked nested selection widths, flat IO, bit scans and vector timing on #{backend}."
end

begin
  Class.new(CIRCT::TypedRawComponent) do
    behavior { without_io { input :forbidden, uint(1) } }
  end.elaborate
  raise 'without_io allowed a port'
rescue CIRCT::Typed::Error => e
  raise unless e.message.include?('without_io')
end
ENV.fetch('BACKENDS', 'ruby').split(',').each { |backend| check_composition(backend.to_sym) }
