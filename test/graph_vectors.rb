# frozen_string_literal: true

# ruby --disable-gems test/graph_vectors.rb > vectors.json
# Drive each case from a fresh frame. Poke every input, evaluate (or commit
# when requested), then compare every output. Dots separate aggregate path
# segments. Values are decimal strings, with null for an unknown output.
%w[circt-support circt-dsl circt-sim-ruby].each do |gem|
  $LOAD_PATH.unshift(File.expand_path("../gems/#{gem}/lib", __dir__))
end if $PROGRAM_NAME == __FILE__
require 'json'
require 'circt/sim/ruby'

module GraphVectors
  class Widths < CIRCT::Component
    parameter :bits, default: 8
    input :a, uint(:bits)
    input :b, uint(:bits)
    output :wrapped, uint
    output :full, uint
    behavior do
      wrapped <= a.add_wrap(b)
      full <= a + b
    end
  end

  class Mux < CIRCT::Component
    input :select, bool
    input :a, uint(8)
    input :b, uint(8)
    output :y, uint(8)
    behavior { y <= mux(select, a, b) }
  end

  class Counter < CIRCT::Component
    clocked!
    input :enable, bool
    output :count, uint(4)
    behavior do
      n = reg(:state, uint(4), init: 0)
      when_(enable) { n <= n.add_wrap(1) }
      count <= n
    end
  end

  class Register < CIRCT::Component
    module_name 'Register'
    clocked!
    input :d, uint(8)
    output :q, uint(8)
    behavior do
      state = reg(:saved, uint(8), preset: 165, init: 2)
      state <= d
      q <= state
    end
  end

  class Nested < CIRCT::Component
    clocked!
    input :data, vec(2, uint(8))
    output :result, vec(2, uint(8))
    behavior do
      %i[left right].each_with_index do |name, i|
        child = instance(name, Register)
        child.d <= data[i]
        result[i] <= child.q
      end
    end
  end

  class Aggregate < CIRCT::Component
    input :packet, bundle(valid: bool, words: vec(3, uint(8)))
    input :index, uint(2)
    output :result, bundle(valid: bool, data: uint(8))
    behavior do
      result.valid <= packet.valid
      result.data <= mux(packet.valid, packet.words[index], 0)
    end
  end

  class RAM < CIRCT::Component
    parameter :initialized, default: false
    clocked!
    input :address, uint(2)
    input :data, uint(8)
    input :write, bool
    output :q, uint(8)
    behavior do
      image = param(:initialized) ? [3, 5, 8, 13] : nil
      bank = memory(:bank, uint(8), depth: 4, initial: image)
      bank.write(address, data, enable: write)
      q <= bank.read(address)
    end
  end

  class SyncRAM < CIRCT::Component
    clocked!
    input :address, uint(2)
    input :target, uint(2)
    input :data, uint(8)
    input :enable, bool
    input :write, bool
    output :q_old, uint(8)
    output :q_new, uint(8)
    output :q_undefined, uint(8)
    behavior do
      %i[old new undefined].each do |mode|
        bank = sync_read_mem(:"bank_#{mode}", uint(8), depth: 4, read_under_write: mode)
        bank.write(target, data, enable: write)
        self[:"q_#{mode}"] <= bank.read(address, enable: enable)
      end
    end
  end

  class SignedWide < CIRCT::Component
    input :lhs, sint(65)
    input :rhs, sint(65)
    input :unsigned_data, uint(129)
    output :sum, sint(66)
    output :wrapped, sint(65)
    output :less, bool
    output :wide, uint(130)
    behavior do
      sum <= lhs.add_full(rhs)
      wrapped <= lhs.add_wrap(rhs)
      less <= (lhs < rhs)
      wide <= unsigned_data.add_full(1)
    end
  end

  class Trace
    def initialize(name, klass, **params)
      @name = name
      @definition = klass.elaborate(top_name: klass.name.split('::').last, **params)
      @dut = klass.from_definition(@definition, backend: :ruby)
      raise "Expected Ruby oracle for #{name}, got #{@dut.backend}" unless @dut.backend == :ruby
      @inputs, @outputs, @vectors = {}, {}, []
      @definition.ports.each do |key, port|
        port.type.each_leaf do |path, _, _|
          table = CIRCT::Typed.input_leaf?(port, path) ? @inputs : @outputs
          table[[key, *path].join('.')] = [key, *path]
        end
      end
    end

    def sample(inputs, expected, commit: false)
      inputs = inputs.transform_keys(&:to_s)
      raise "Incomplete inputs for #{@name}" unless @inputs.keys.sort == inputs.keys.sort
      @inputs.each { |key, path| @dut.poke(path, inputs.fetch(key)) }
      commit ? @dut.commit : @dut.evaluate
      actual = @outputs.transform_values do |path|
        @dut.peek(path)
      rescue CIRCT::Typed::UnknownValue
        nil
      end
      unless actual == expected.transform_keys(&:to_s)
        raise "#{@name} vector #{@vectors.size} expected #{expected}, observed #{actual}"
      end
      @vectors << { inputs: inputs.transform_values(&:to_s), commit: commit,
                    outputs: actual.transform_values { |v| v&.to_s } }
    end

    def edge(inputs, before, after)
      sample(inputs.merge(clock: 0), before)
      sample(inputs.merge(clock: 1), before)
      sample(inputs.merge(clock: 1), after, commit: true)
    end

    def record
      graph = @definition.native_graph
      raise 'Wrong construction format' unless graph.fetch(:format) == 'circt.construction.v2'
      { name: @name, graph: portable(graph), vectors: @vectors }
    end

    private

    # All nodes originate in this script. Keep their source lines but
    # exclude checkout paths and leave the elaborated definition untouched.
    def portable(value)
      case value
      when Array then value.map { |entry| portable(entry) }
      when Hash
        node = value.transform_values { |entry| portable(entry) }
        if (loc = node[:loc])
          raise "Unexpected source #{loc.first}" unless File.expand_path(loc.first) == File.expand_path(__FILE__)
          loc[0] = 'test/graph_vectors.rb'
        end
        node
      else value
      end
    end
  end

  module_function

  def trace(name, klass, **params)
    fixture = Trace.new(name, klass, **params)
    yield fixture
    fixture.record
  end

  def arithmetic
    [1, 3, 8, 17, 65, 129].map do |bits|
      trace("widths_#{bits}", Widths, bits: bits) do |t|
        mask = (1 << bits) - 1
        [0, 1, mask].uniq.repeated_permutation(2) do |a, b|
          t.sample({a: a, b: b}, {wrapped: (a + b) & mask, full: a + b})
        end
      end
    end
  end

  def signed
    trace('signed_wide', SignedWide) do |t|
      sign = 1 << 64
      max = (1 << 129) - 1
      [[-sign, -sign, max], [sign - 1, sign - 1, 0], [-4, 7, 1 << 128],
       [1, -1, (1 << 65) + 7], [0, 0, 42]].each do |a, b, u|
        t.sample({lhs: a, rhs: b, unsigned_data: u},
                 {sum: a + b, wrapped: (a + b + sign) % (sign * 2) - sign, less: a < b ? 1 : 0, wide: u + 1})
      end
    end
  end

  def mux
    trace('mux', Mux) do |t|
      [0, 1].product([0, 165], [1, 255]).each do |sel, a, b|
        t.sample({select: sel, a: a, b: b}, {y: sel == 1 ? a : b})
      end
    end
  end

  def counter
    trace('counter', Counter) do |t|
      t.edge({reset: 1, enable: 1}, {count: nil}, {count: 0})
      17.times do |n|
        t.edge({reset: 0, enable: 1}, {count: n % 16}, {count: (n + 1) % 16})
        t.sample({clock: 1, reset: 0, enable: 1}, {count: (n + 1) % 16}, commit: true)
      end
      t.edge({reset: 0, enable: 0}, {count: 1}, {count: 1})
      t.edge({reset: 1, enable: 1}, {count: 1}, {count: 0})
    end
  end

  def register
    trace('register', Register) do |t|
      t.edge({reset: 0, d: 49}, {q: 165}, {q: 49})
      t.sample({clock: 1, reset: 0, d: 0}, {q: 49}, commit: true)
      t.edge({reset: 1, d: 255}, {q: 49}, {q: 2})
      t.edge({reset: 0, d: 0}, {q: 2}, {q: 0})
    end
  end

  def nested
    trace('nested', Nested) do |t|
      prior = {'result.0' => 165, 'result.1' => 165}
      [[0, 23, 97], [0, 42, 1], [1, 55, 99], [0, 255, 0]].each do |reset, left, right|
        after = {'result.0' => reset == 1 ? 2 : left, 'result.1' => reset == 1 ? 2 : right}
        t.edge({'data.0' => left, 'data.1' => right, reset: reset}, prior, after)
        prior = after
      end
    end
  end

  def aggregate
    trace('aggregate', Aggregate) do |t|
      words = [9, 92, 231]
      inputs = words.each_with_index.to_h { |word, index| ["packet.words.#{index}", word] }
      [0, 1].product([0, 1, 2, 3]).each do |valid, index|
        t.sample(inputs.merge('packet.valid' => valid, index: index),
                 {'result.valid' => valid, 'result.data' => valid == 1 ? words[index] : 0})
      end
    end
  end

  def ram(initialized)
    key = initialized ? 'ram_initialized' : 'ram_uninitialized'
    trace(key, RAM, initialized: initialized) do |t|
      words = initialized ? [3, 5, 8, 13] : Array.new(4)
      [[0, 0, 0], [3, 1, 251], [2, 1, 17], [3, 0, 99], [3, 1, 0], [1, 0, 0]].each do |addr, write, data|
        before = words[addr]
        words[addr] = data if write == 1
        t.edge({reset: 0, address: addr, data: data, write: write}, {q: before}, {q: words[addr]})
      end
    end
  end

  def sync_ram
    trace('sync_ram', SyncRAM) do |t|
      words = Array.new(4)
      prior = {q_old: nil, q_new: nil, q_undefined: nil}
      [[1, 0, 2, 2, 0], [0, 1, 2, 2, 24], [1, 0, 2, 2, 0],
       [1, 1, 2, 2, 91], [1, 1, 2, 1, 44], [1, 0, 1, 0, 0], [0, 0, 1, 0, 0]].each do |en, we, r, w, d|
        old = en == 1 ? words[r] : nil
        words[w] = d if we == 1
        after = {q_old: old, q_new: en == 1 ? words[r] : nil, q_undefined: we == 1 && r == w ? nil : old}
        t.edge({reset: 0, address: r, target: w, data: d, enable: en, write: we}, prior, after)
        prior = after
      end
    end
  end

  def cases
    [*arithmetic, mux, counter, register, nested, aggregate, ram(false), ram(true), sync_ram, signed]
  end
end

if $PROGRAM_NAME == __FILE__
  cases = GraphVectors.cases
  abort 'Loaded a compiler or native dependency' if defined?(CIRCT::NativeCore) || defined?(RHDL::Codegen) || defined?(Fiddle)
  puts JSON.generate(format: 'circt.graph-vectors.v1', cases: cases)
end
