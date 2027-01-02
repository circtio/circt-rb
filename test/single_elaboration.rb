# frozen_string_literal: true

# Run under plain CRuby before installing either consumer of the graph.
require 'circt/dsl'

module SingleElaboration
  module_function

  def reject(message)
    yield
    raise "Accepted invalid hardware, expected #{message.inspect}"
  rescue CIRCT::Typed::Error => e
    raise unless message.match?(e.message) && e.message.include?(File.basename(__FILE__))
  end

  def adder(annotation)
    Class.new(CIRCT::Component) do
      parameter :bits, default: 8
      parameter :next_bits, default: -> { @bits + 1 }
      input :a, width: :bits
      case annotation
      when :absent then input :b, width: :bits
      when :symbol then input :b, width: :bits, type: :uint
      when :type then input :b, type: uint(:bits)
      end
      output :sum, type: uint(:next_bits)
      behavior { sum <= a + b }
    end
  end

  def aggregates
    link = Class.new(CIRCT::Component) do
      parameter :count, default: 2
      input_vec :a, count: :count, width: 7
      input :sel, type: uint(2)
      input :rx, type: bundle(bits: vec(:count, uint(7)), valid: bool)
      io :tx, type: bundle(bits: uint(7), ready: flipped(bool))
      output :chosen, width: 7
      vec :stages, count: :count, width: 7
      behavior do
        param(:count).times { |i| stages[i] <= a[i] }
        tx.bits <= mux(tx.ready, stages[sel], rx.bits[sel])
        chosen <= a_0
      end
    end
    [2, 3, 1].each do |n|
      dut = link.elaborate(count: n)
      raise 'Vector length leaked' unless dut.ports[:a].type.length == n
      raise 'Lost field orientation' unless CIRCT::Typed.input_leaf?(dut[:tx], [:ready])
      raise 'Lost nested path' unless dut.pin_aliases[:"rx_bits_#{n - 1}"] == [:rx, :bits, n - 1]
      raise 'Bad selected type' unless dut[:chosen].width == 7
    end
    reject(/flattened port/i) { Class.new(link) { input :a_2 }.elaborate(count: 3) }
    reject(/read-only/i) { Class.new(link) { behavior { connect(tx.ready, true) } }.elaborate }

    declaration = Class.new(CIRCT::Component) do
      parameter :bits, default: 3
      input :toggle, default: false, type: :bool
      input :x, width: :bits, default: ->(n) { (1 << n) - 1 }
      input :y, width: :bits, type: :sint
      wire :s, type: sint(:bits)
      behavior { s <= y }
    end.elaborate(bits: 5)
    raise 'Lost per-instance default' unless declaration.port_defaults == {toggle: false, x: 31}
    raise 'Wire mismatch' unless declaration[:s].type.signed? && declaration[:s].width == 5
  end

  def check
    aggregates
    callback = Class.new(CIRCT::Component) do
      input :a
      output :y
      def propagate = set_output(:y, in_val(:a))
    end.elaborate
    reject(/simulation-only propagate/) { callback.native_graph }
    definitions = %i[absent symbol type].map { |kind| adder(kind).elaborate }
    definitions.each do |dut|
      raise 'Unexpected definition' unless dut.is_a?(CIRCT::Typed::Definition)
      raise 'Unexpected pins' unless dut.ports.values.map(&:width) == [8, 8, 9]
      raise 'Lost value identity' unless dut.values.all? { |v| v.instance_of?(CIRCT::Typed::Value) && v.owner.equal?(dut) }
      graph = dut.native_graph
      raise 'Unexpected graph format' unless graph.fetch(:format) == 'circt.construction.v2'
      raise 'Lost full addition' unless graph[:modules].first[:items].last[:name] == :add
    end
    raise 'Width annotation changed the circuit' unless definitions.map { |d| d.items.map { |i| i.except(:loc) } }.uniq.one?

    generator = definitions.first.klass
    raise 'Specialization leaked' unless [3, 5, 3].map { |n| generator.elaborate(bits: n).ports[:sum].width } == [4, 6, 4]
    wrapped = Class.new(generator) do
      def self.add(lhs, rhs) = lhs.add_wrap(rhs)
    end
    raise 'Wrapping policy was ignored' unless wrapped.elaborate.items.last[:name] == :add_wrap
    reject(/recursive/i) do
      Class.new(generator) { def self.add(lhs, rhs) = lhs + rhs }.elaborate
    end
    reject(/expression|value/i) do
      Class.new(generator) { def self.add(_lhs, _rhs) = 3 }.elaborate
    end
    foreign = definitions.first[:a]
    reject(/expression|value/i) do
      Class.new(generator) { define_singleton_method(:add) { |_lhs, _rhs| foreign } }.elaborate
    end
    reject(/width/i) do
      Class.new(CIRCT::Component) { input :a, width: 4, type: uint(5) }.elaborate
    end
    reject(/signed|connect|incompatible/i) do
      Class.new(CIRCT::Component) do
        input :a, type: sint(4)
        output :y, width: 4
        behavior { y <= a }
      end.elaborate
    end

    raise 'Unexpected compiler' if defined?(RHDL::Codegen) || defined?(CIRCT::Compiler)
    raise 'Unexpected interpreter' if defined?(CIRCT::Typed::Frame) || defined?(CIRCT::Sim::Simulator)
    puts 'Checked unified hardware declarations, per-instance widths and custom addition.'
  end
end

SingleElaboration.check
