# frozen_string_literal: true

ENV['BACKENDS'] ? require('circt') : require('circt/components')

module GeneratorTests
  extend CIRCT::Typed::Types

  LINK = CIRCT::Typed::Interface.new(
    sink: flipped(decoupled(uint(6))), source: decoupled(uint(6))
  )
  class Passthrough < CIRCT::Component
    implements LINK, latency: 0
    behavior { source.connect(sink) }
  end

  class Generator < CIRCT::Component
    input :x, uint(6)
    input :flag, bool
    input :index, uint(3)
    output :samples, vec(2, vec(3, uint(6)))
    output :updated, uint
    output :progress, vec(4, uint(6))
    output :repeated, vec(3, uint(2))
    output :counts, uint(3)
    output :permitted, bool
    behavior do
      matrix = vec_tabulate(2, 3) { |i, j| x.add_wrap(i * 3).add_wrap(j) }
      samples <= matrix
      repeated <= vec_fill(3) { x.take(2) }
      progress <= vec_iterate(x, 4) { |v| v.add_wrap(2) }
      updated <= x.bit_set(index, flag)
      counts <= cat(pop_count_at_least(2, x), pop_count_greater_than(3, x), pop_count_equal(4, x))
      permitted <= flag.implies(x.extract(0))
      raise if x.literal? || x.literal_value
      raise unless lit(-2).literal_value == -2 && lit(true).literal?
    end
  end

  def self.run(generator, **params)
    if ENV['BACKENDS']
      ENV.fetch('BACKENDS').split(',').each do |backend|
        CIRCT::Test.simulate_raw(generator, backend: backend.to_sym, parameters: params) { |d| yield d }
      end
    else
      yield generator.new(**params)
    end
  end

  def self.exercise
    LINK.validate!(Passthrough)
    raise unless Passthrough.interface_properties[:latency] == 0
    raise unless LINK.stub('IdleLink').elaborate.ports.size == 2
    raise unless LINK.external('OffChip').elaborate.module_options[:external][:defname] == 'OffChip'
    bad = Class.new(CIRCT::Component) do
      io :sink, flipped(decoupled(uint(5)))
      io :source, decoupled(uint(5))
      behavior { source <= sink }
    end
    begin
      LINK.validate!(bad)
      raise 'Accepted the wrong field width'
    rescue CIRCT::Typed::Error => e
      raise unless e.message.include?('sink')
    end
    run(LINK.wrap('TopLink', Passthrough)) do |dut|
      dut.poke(:sink, valid: 1, bits: 60).poke(:source, ready: 0)
      dut.expect_partial(:source, valid: 1, bits: 60).expect([:sink, :ready], 0)
      dut.poke(:source, ready: 1).expect([:sink, :ready], 1)
    end
    run(Generator) do |dut|
      raise unless dut.port_width(:updated) == 8
      64.times do |x|
        f = (x >> 1) & 1
        i = x & 7
        total = x.digits(2).sum
        counts = (total >= 2 ? 4 : 0) | (total > 3 ? 2 : 0) | (total == 4 ? 1 : 0)
        dut.drive(x: x, index: i, flag: f)
        dut.expect(:samples, Array.new(6) { |j| (x + j) & 63 }.each_slice(3).to_a)
        dut.expect(:repeated, [x & 3] * 3).expect(:progress, Array.new(4) { |j| (x + j * 2) & 63 })
        dut.expect(:counts, counts).expect(:permitted, (f == 0 || x.odd?) ? 1 : 0)
        # The inverted six-bit input is zero-extended to the width of
        # the dynamic mask before being inverted a second time.
        dut.expect(:updated, f == 1 ? (x | (1 << i)) : ((x | 0xc0) & ~(1 << i)))
      end
    end
    opts = {entries: 3, has_flush: true, sync: true, flow: true, pipe: true, shadow_type: uint(10)}
    raise if CIRCT::IP::Queue.elaborate(**opts, layers: []).ports.key?(:shadow)
    run(CIRCT::IP::Queue, **opts) do |dut|
      dut.reset.poke(:flush, 0).poke(:deq, ready: 0)
      3.times do |i|
        dut.poke(:enq, valid: 1, bits: 31 + i).poke(:tag, 513 + i)
        dut.expect(:shadow, valid: 1, bits: 513).step
      end
      dut.poke(:enq, valid: 0).poke(:deq, ready: 1)
      3.times do |i|
        dut.expect_partial(:deq, valid: 1, bits: 31 + i).expect(:shadow, valid: 1, bits: 513 + i).step
      end
      dut.expect_partial(:shadow, valid: 0)
      dut.poke(:deq, ready: 0).poke(:enq, valid: 1, bits: 4).poke(:tag, 400).step
      dut.poke(:flush, 1).poke(:enq, valid: 0).step.expect_partial(:shadow, valid: 0)
    end
    puts 'Checked reusable interfaces, wrappers, vector generation, bit updates and queue shadow tags.'
  end
end
GeneratorTests.exercise
