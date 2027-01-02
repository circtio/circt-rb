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

  def hierarchy
    runs = []
    cell = Class.new(CIRCT::Component) do
      module_name 'Stage'
      parameter :bits, default: 3
      input :d, width: :bits
      input :select, default: 1
      output :q, type: uint(:bits)
      behavior do
        runs << param(:bits)
        q <= mux(select, d, 0)
      end
    end
    board = Class.new(CIRCT::Component) do
      parameter :n, default: 5
      input :type, width: :n
      output :result, width: :n
      instance :first, cell, bits: :n
      instance :second, cell, bits: :n
      instance :third, cell
      wire type: [[:first, :d], [:third, :d]]
      port [:first, :q] => [:second, :d]
      port [:second, :q] => :result
    end
    dut = board.elaborate(top_name: 'System')
    raise 'Redundant child execution' unless runs == [5, 3]
    raise 'Incorrect specialization sharing' unless dut.children.values.uniq.size == 2
    2.times do
      graph = dut.native_graph
      raise 'Hierarchy order' unless graph[:modules].map { |m| m[:name] } == %w[Stage Stage_1 System]
      raise 'Missing clockless inputs' unless graph[:modules].last[:body].size == 7
    end
    raise 'Generator replay on export' unless runs == [5, 3]
    board.elaborate(n: 6)
    raise 'Stale specialization' unless runs == [5, 3, 6, 3]

    clocked = Class.new(CIRCT::Component) { clocked! }
    parent = Class.new(CIRCT::Component) do
      clocked!
      instance :nested, clocked
    end.elaborate
    nested = parent.children.values.first
    raise 'Inferred reset was overridden' unless nested[:reset].type.kind == :reset
    raise 'Exposing a child with abstract reset' if nested.module_options[:public]
    raise 'Missing concrete reset at root' unless parent[:reset].type.kind == :bool

    stub = Class.new(CIRCT::Component) do
      external 'clk_device'
      input :clk, type: :clock
      output :q, type: :clock
    end.elaborate(top_name: 'clk_device')
    wrapper = Class.new(CIRCT::Component) do
      input :clk
      output :q
      instance :imported, cell, bits: 8
      port :clk => [:imported, :clk]
      port [:imported, :q] => :q
    end
    bound = wrapper.elaborate(bindings: {imported: stub})
    raise 'Lost external binding' unless bound.children.values == [stub]
    raise 'Missing parameter assertion' unless bound.items[bound.children.keys.first][:parameters] == {'bits' => '8'}
    raise 'Missing clock cast' unless bound.items.any? { |e| e[:name] == :asClock }
    reject(/instance|binding/i) { board.elaborate(bindings: {missing: stub}) }
  end

  def projection
    generator = Class.new(CIRCT::Component) do
      clocked!
      parameter :bits, default: 8
      input :a, type: uint(:bits)
      wire :tmp, -> { self[:a].type }
      output :echo, -> { self[:tmp].type }
      behavior { tmp <= a; echo <= tmp }
    end
    pins = generator.component_port_defs(bits: 5).to_h { |pin| [pin[:name], pin[:width]] }
    signals = generator._signal_defs(bits: 5)
    dut = generator.elaborate(bits: 5)
    raise 'Port inspection differs from elaboration' unless pins == dut.ports.transform_values(&:width)
    raise 'Wire inspection cannot reuse port types' unless signals == [{name: :tmp, width: 5}]
    reject(/duplicate|conflicting/i) { Class.new(generator) { input :a, width: 3 }.elaborate }
    reject(/duplicate|conflicting/i) { Class.new(generator) { input :a, type: sint(8) }.elaborate }
  end

  def arithmetic
    dut = Class.new(CIRCT::Component) do
      input :a, width: 8
      input :by, width: 32
      input :b, width: 8, type: :sint
      wire :add, width: 8
      wire :freeze, width: 8
      output :fixed, width: 8
      output :joined, width: 16
      output :neg, width: 8
      output :signed, width: 8
      output :small
      output :held
      output :rev, width: 3
      behavior do
        add <= a + 1
        freeze <= a + 2
        shifted = local(:wide_shift, a << by)
        fixed <= shifted >> 1
        signed <= b.as_uint.shrs(by)
        neg <= lit(-2, width: 8)
        small <= (a <= 7)
        held <= a.slt(0)
        rev <= a[3...0]
        joined <= cat(add, freeze)
      end
    end.elaborate
    raise 'Dynamic left shift width' unless dut[:wide_shift].width == 8
    raise 'Dynamic left shift expanded' unless dut.items.any? { |i| i[:name] == :dshlw }
    raise 'Lost unsigned mask' unless dut.items.any? { |i| i[:op] == :literal && i[:value] == '254' }
    raise 'Descending slice endpoints' unless dut.items.any? { |i| i[:name] == :bits && i[:params] == [3, 1] }
    raise 'Lost user location' unless dut.items.all? { |i| i[:loc][0].end_with?('single_elaboration.rb') }
  end

  def choices
    decoder = Class.new(CIRCT::Component) do
      input :sel, width: 2
      input :wide, width: 12
      output :y, width: 4
      output :after, width: 12
      output :mask, width: 12
      output :code, width: 12
      behavior do
        case_of sel do |arms|
          arms.when([0, 1]) do
            y <= wide
            if_chain do |branch|
              branch.when_cond(sel == 0) { y <= y + 1 }
              branch.else_do { y <= y + 2 }
            end
            after <= y
          end
          arms.default { y <= 0; after <= 0 }
        end
        mask <= mux(sel == 2, -1, wide)
        code <= case_select(sel, {0 => 3, 1 => -2}, default: wide)
      end
    end.elaborate
    raise 'Wrong branch count' unless decoder.body.size == 4
    raise 'Unsigned mask width' unless decoder.items.any? { |item| item[:value] == '4095' }
    raise 'Case choice width' unless decoder.items.any? { |item| item[:value] == '4094' }

    scatter = Class.new(CIRCT::Component) do
      input_vec :words, count: 3, width: 4
      input :sel, width: 2
      output_vec :result, count: 3, width: 4
      output :before, width: 4
      behavior do
        words.each_with_index { |word, index| result[index] = word + 1 }
        before <= result[sel]
        result[sel] = words[-1] ^ words[4]
      end
    end.elaborate
    raise 'Missing ordered lane writes' unless scatter.body.size == 4
    raise 'Incomplete scatter origins' unless scatter.drivers[scatter[:result].id].map(&:last).uniq.size == 1
    reject(/combinational default/) do
      Class.new(CIRCT::Component) do
        input :sel
        output_vec :q, count: 2
        behavior { q[sel] = 1 }
      end.elaborate
    end
  end

  def state
    dut = Class.new(CIRCT::SequentialComponent) do
      parameter :initial, default: 5
      input :clk
      input :clr_n
      input :enable
      input :d, width: 8
      output :q, width: 8
      output :r, width: 8
      output :held, width: 8
      sequential clock: :clk, reset: :clr_n, reset_values: {q: :initial}, initial_values: {q: 2} do
        q <= mux(enable, d, q)
        r <= q
      end
      behavior { held <= mux(enable, d, held) }
    end.elaborate(initial: 7)
    raise 'Lost register targets' unless dut.state_registers.keys == %i[q r]
    q = dut.items.fetch(dut.state_registers[:q].id)
    raise 'Lost independent initialization' unless q[:preset] == ['2'] && dut.items[q[:init]][:value] == '7'
    raise 'Reset type' unless dut.types[q[:reset]].kind == :async_reset
    raise 'Lost latch' unless dut.latches.keys == [:held]
    raise 'Missing latch annotation' unless dut.module_options[:annotations].include?(kind: :latch, signal: :held)
    raise 'Wrong clock type' unless dut.types[q[:clock]].kind == :clock
    raise 'Reset metadata mixed with preset' unless dut.state_defaults == {q: 7}

    defaults = Class.new(CIRCT::Component) do
      parameter :mask, default: 0xff
      input :clk
      input :rst
      output :v, width: 8
      output :count, type: sint(8)
      output :lanes, type: vec(2, sint(4))
      sequential(clock: :clk, reset_values: {v: 0xfa, lanes: [15, 1]}) do
        v <= v
        lanes <= lanes
      end
      sequential(clock: :clk, reset: :rst, reset_values: {count: :mask}) { count <= count }
    end.elaborate
    expected = {v: 250, count: -1, lanes: [-1, 1]}
    raise 'Lost two-state defaults' unless defaults.state_defaults == expected
    v = defaults.items[defaults.state_registers[:v].id]
    raise 'Resetless defaults changed the hardware' if v.key?(:reset) || v.key?(:init) || v.key?(:preset)
    count = defaults.items[defaults.state_registers[:count].id]
    raise 'Incorrect signed reset' unless defaults.items[count[:init]][:value] == '-1'

  end

  def derived_edges
    order = []
    dut = Class.new(CIRCT::Component) do
      input :clk
      input :d
      wire :internal_clock
      output :relay
      output :next_clock
      output :q
      sequential(clock: :internal_clock) do
        order << 1
        q <= d
      end
      sequential(clock: :relay) do
        order << 2
        next_clock <= d
      end
      sequential(clock: :clk) do
        order << 3
        relay <= d
      end
      behavior { internal_clock <= next_clock }
    end.elaborate
    raise 'Replayed clock generators' unless order == [1, 2, 3]
    raise 'Generated clock order' unless dut.state_registers.keys == %i[relay next_clock q]
  end

  def scoped_names
    pins = [:hash, :extend, :initialize, :class, :pending?, :'data-from-x']
    seen = []
    dut = Class.new(CIRCT::Component) do
      input :clk
      input :slow
      output :q, width: 9
      wire :stage, width: 9
      pins.each { |key| input key, width: 9 }
      sequential clock: :clk do
        pins.each { |key| seen << __send__(key) }
        local(:stage, public_send('data-from-x'), width: 9)
        q <= stage
      end
      sequential clock: :slow do
        seen << stage
        stage <= q
      end
    end.elaborate
    raise 'Named pins were shadowed' unless seen.zip([*pins, :stage]).all? { |signal, key| signal.equal?(dut[key]) }
    driver = dut.drivers.fetch(dut.state_registers.fetch(:q).id).first[2]
    raise 'Local did not shadow wire' unless dut.items.fetch(driver)[:arg] == dut[:'data-from-x'].id
  end

  def check
    # Source import sessions evaluate each generated tree in a fresh
    # namespace. Its temporary Ruby object address must never enter RTL.
    2.times do
      namespace = Module.new
      group = namespace.const_set(:GeneratedBlock, Module.new)
      probe = group.const_set(:SessionProbe, Class.new(CIRCT::Component) { input :data })
      raise "Unstable module name #{probe.module_name}" unless probe.module_name == 'generated_block_session_probe'
      raise unless probe.elaborate.native_graph.fetch(:top) == 'generated_block_session_probe'
    end
    scoped_names
    derived_edges
    state
    choices
    arithmetic
    hierarchy
    projection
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
