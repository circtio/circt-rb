# frozen_string_literal: true

ENV['BACKENDS'] ? require('circt') : require('circt/dsl')

module Interfaces
  extend CIRCT::Typed::Types
  MODE = enum(idle: 0, issue: 2, done: 5)

  class Adapter < CIRCT::TypedComponent
    io :inlet, flipped(decoupled(bundle(data: uint(8), debug: bool, tag: uint(4))))
    io :outlet, decoupled(bundle(data: uint(6), tag: uint(4)))
    input :code, uint(3)
    output :legal, bool
    output :busy, bool
    output :following, MODE
    output :prior, MODE

    behavior do
      outlet.connect(inlet, waive: [[:bits, :debug]], squeeze: [[:bits, :data]], exclude: [[:bits, :tag]])
      outlet.bits.tag <= 7
      state, ok = MODE.safe(code)
      legal <= ok
      busy <= state.one_of(:issue, :done)
      following <= mux(ok, state.next_enum, lit(:idle, type: MODE))
      last = reg_init(:last, :idle, type: MODE)
      when_(ok) { last <= state }
      prior <= last
    end
  end

  class Passive < CIRCT::TypedRawComponent
    input :snapshot, decoupled(uint(3))
    output :echo, decoupled(uint(3))
    behavior { echo.connect(snapshot, mode: :mono) }
  end

  def self.reject(pattern, &body)
    klass = Class.new(CIRCT::TypedRawComponent)
    klass.behavior(&body)
    klass.elaborate
    raise "Expected #{pattern.inspect}"
  rescue CIRCT::Typed::Error => e
    raise unless e.message.match?(pattern)
  end

  def self.errors
    reject(/narrow/) { output(:q, uint(2)).connect(input(:d, uint(4))) }
    reject(/narrow/) { output(:q, vec(2, uint(2))).connect(input(:d, vec(2, uint(4))), squeeze: [0]) }
    reject(/absent/) { output(:q, bundle(d: bool)).connect(input(:d, bundle(d: bool, e: bool))) }
    reject(/unknown.*typo/i) { output(:q, bundle(d: bool)).connect(input(:d, bundle(d: bool)), exclude: [:typo]) }
    reject(/direction/) { io(:dst, decoupled(bool)).connect(io(:src, flipped(bundle(ready: bool, valid: bool, bits: bool)))) }
    reject(/enum/) { MODE.safe(input(:d, sint(3))) }
    reject(/enum/) { input(:d, uint(8)).next_enum }
    reject(/distinct/) { input(:d, enum(:idle, :idle)) }
  end

  def self.run(backend)
    if ENV['BACKENDS']
      CIRCT::Test.simulate(Adapter, backend: backend) { |dut| check(dut) }
      CIRCT::Test.simulate_raw(Passive, backend: backend) { |dut| passive(dut) }
    else
      check(Adapter.new.reset)
      passive(Passive.new)
    end
    puts "Checked strict interface adaptation, flipped ready, enum legality and passive snapshots on #{backend}."
  end

  def self.passive(dut)
    s = {ready: 0, valid: 1, bits: 6}
    dut.poke(:snapshot, s).expect(:echo, s)
  end

  def self.check(dut)
    previous = :idle
    [0, 2, 3, 7, 5, 1, 0].each do |code|
      dut.poke(:inlet, {valid: true, bits: {data: 199, debug: 1, tag: 12}})
      dut.poke([:outlet, :ready], code[0]).poke(:code, code).evaluate
      dut.expect([:outlet, :bits, :data], 7).expect([:outlet, :bits, :tag], 7)
      dut.expect([:inlet, :ready], code[0]).expect([:outlet, :valid], true)
      dut.expect(:legal, [0, 2, 5].include?(code)).expect(:busy, [2, 5].include?(code))
      dut.expect(:following, {0 => :issue, 2 => :done}.fetch(code, :idle))
      dut.expect(:prior, previous).step
      previous = MODE.codes.key(code) || previous
      dut.expect(:prior, previous)
    end
  end
end

if $PROGRAM_NAME == __FILE__
  Interfaces.errors
  ENV.fetch('BACKENDS', 'ruby').split(',').each { |backend| Interfaces.run(backend.to_sym) }
end
