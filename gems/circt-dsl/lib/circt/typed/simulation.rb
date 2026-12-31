# frozen_string_literal: true

module CIRCT
  module Typed
    # One frame per hardware instance, even when instances share a generated
    # definition. A sample reads only the old state of the whole hierarchy.
    class Frame
      attr_reader :definition, :inputs, :path

      def initialize(definition, parent = nil, instance = nil)
        @definition, @parent, @instance = definition, parent, instance
        @inputs, @state, @levels = {}, {}, {}
        @path = parent ? "#{parent.path}#{parent.definition.items[instance][:name]}." : ''
        @children = definition.children.to_h { |id, child| [id, Frame.new(child, self, id)] }
        @registers = definition.items.each_index.select { |i| item(i)[:op] == :reg }
        @writes = definition.items.select { |e| e[:op] == :write }
        @reads = definition.items.each_index.select { |i| item(i)[:op] == :read && item(item(i)[:memory])[:sync] }
        @registers.each do |id|
          values = item(id)[:preset]
          next unless values
          type(id).each_leaf.with_index do |(path, _, _), i|
            @state[[id, *path]] = Integer(values.fetch(i), 10)
          end
        end
        @banks = {}
        definition.items.each_with_index do |op, id|
          next unless op[:op] == :memory && op[:initial]
          op[:initial].each_with_index { |value, address| @banks[[id, address]] = Integer(value, 10) }
        end
        clear
      end

      def clear
        @memo, @busy = {}, {}
        @children.each_value(&:clear)
      end

      def item(id) = @definition.items.fetch(id)
      def type(id) = @definition.types.fetch(id)

      def read(id, path = [])
        key = [id, *path]
        return @memo[key] if @memo.key?(key)
        raise Error, "Combinational loop at #{@definition.name}.#{item(id)[:name]} #{path}" if @busy[key]
        @busy[key] = true
        value = evaluate(id, path)
        @busy.delete(key)
        @memo[key] = type(id)[*path].cast(value)
      end

      def evaluate(id, path)
        expr = item(id)
        case expr[:op]
        when :literal then Integer(expr[:value])
        when :field then read(expr[:arg], [expr[:name], *path])
        when :at then read(expr[:arg], [expr[:index], *path])
        when :index
          index = read(expr[:by])
          return if index.nil? || index >= type(expr[:arg]).length
          read(expr[:arg], [index, *path])
        when :node, :domain_cast, :probe, :read_probe, :contract then read(expr[:arg], path)
        when :prim then primitive(expr)
        when :input, :output
          port = @definition.values[id]
          if Typed.input_leaf?(port, path)
            @parent ? @parent.driver(@instance, [expr[:name], *path]) : @inputs.fetch([id, *path], 0)
          else
            driver(id, path)
          end
        when :wire then driver(id, path)
        when :read
          return @state[id] if item(expr[:memory])[:sync]
          @banks[[expr[:memory], read(expr[:addr])]] if read(expr[:enable]) == 1
        when :reg
          if async?(expr[:reset]) && read(expr[:reset]) == 1
            read(expr[:init], path)
          else
            @state[[id, *path]]
          end
        when :instance
          child = @children.fetch(id)
          port = child.definition.ports.fetch(path.first)
          child.read(port.id, path.drop(1))
        else raise Unsupported, "Ruby evaluation does not support #{expr[:op]}"
        end
      end

      def async?(id)
        return false unless id
        return true if type(id).kind == :async_reset
        return false unless type(id).kind == :reset && @parent

        @parent.async_input?(@instance, item(id)[:name])
      end

      def async_input?(instance, name)
        driver = @definition.drivers.fetch(instance, []).reverse_each.find { |path, _, _| path == [name] }
        driver && async?(driver.fetch(2))
      end

      def driver(id, path, hold = nil)
        @definition.drivers.fetch(id, []).reverse_each do |keys, guards, src|
          next unless keys.size == path.size && keys.each_with_index.all? do |key, k|
            (key.is_a?(Value) ? read(key.id) : key) == path[k]
          end
          taken = guards.all? do |cond, positive|
            test = read(cond)
            return if test.nil?
            (test == 1) == positive
          end
          return src && read(src) if taken
        end
        hold
      end

      def primitive(expr)
        op = expr[:name]
        left, right, other = expr[:args]
        a = read(left)
        if op == :mux
          return if a.nil?
          return read(a == 1 ? right : other)
        end
        b = right && read(right)
        return 0 if op == :and && (a == 0 || b == 0)
        return if a.nil? || (right && b.nil?)
        n, low = expr[:params]
        case op
        when :add_wrap, :add then a + b
        when :sub_wrap, :sub then a - b
        when :mul then a * b
        when :div, :rem
          return if b.zero?
          q = a.abs / b.abs
          q = -q if a.negative? != b.negative?
          op == :div ? q : a - b * q
        when :neg then -a
        when :not then ~a
        when :and then a & b
        when :or then a | b
        when :xor then a ^ b
        when :eq then a == b ? 1 : 0
        when :neq then a != b ? 1 : 0
        when :lt then a < b ? 1 : 0
        when :leq then a <= b ? 1 : 0
        when :gt then a > b ? 1 : 0
        when :geq then a >= b ? 1 : 0
        when :shl then a << n
        when :shr then a >> n
        when :dshl then a << b
        when :dshr then a >> [b, type(left).width].min
        when :bits then a >> low
        when :head then a >> (type(left).width - n)
        when :tail, :pad, :asUInt, :asSInt, :asClock, :asAsyncReset, :cvt then a
        when :cat then (a << type(right).width) | (b & ((1 << type(right).width) - 1))
        when :andr then type(left).cast(-1) == a ? 1 : 0
        when :orr then a.zero? ? 0 : 1
        when :xorr then (a & ((1 << type(left).width) - 1)).to_s(2).count('1') & 1
        else raise Unsupported, "Unknown primitive #{op}"
        end
      end

      # Sample every port before accepting any writes. A disabled
      # synchronous read, a same-cell write conflict, or an undefined
      # collision yields an unknown reference result.
      def sample_ports(commit, clocks, next_state)
        edge = lambda do |port|
          clk = port[:clock]
          level = clocks[clk] ||= read(clk)
          commit && level == 1 && @levels.fetch(clk, 0).zero?
        end
        writes = {}
        @writes.each do |port|
          next unless edge.call(port) && read(port[:enable]) == 1
          mem, addr = port[:memory], read(port[:addr])
          next unless addr && addr < item(mem)[:depth]
          key = [mem, addr]
          writes[key] = writes.key?(key) ? nil : type(mem).cast(read(port[:data]))
        end
        @reads.each do |id|
          port = item(id)
          next unless edge.call(port)
          mem = port[:memory]
          key = [mem, read(port[:addr])]
          next_state[id] = if read(port[:enable]) != 1
                             nil
                           elsif !writes.key?(key) || item(mem)[:read_under_write] == :old
                             @banks[key]
                           elsif item(mem)[:read_under_write] == :new
                             writes[key]
                           end
        end
        writes
      end

      def sample(commit, changes, events)
        @children.each_value { |child| child.sample(commit, changes, events) }
        next_state = {}
        clocks = {}
        @registers.each do |id|
          reg = item(id)
          clk = reg[:clock]
          level = clocks[clk] ||= read(clk)
          edge = commit && level == 1 && @levels.fetch(clk, 0).zero?
          rst = reg[:reset]
          active = rst && read(rst) == 1
          next unless edge || (active && async?(rst))
          type(id).each_leaf do |path, leaf, _|
            key = [id, *path]
            next_state[key] = leaf.cast(active ? read(reg[:init], path) : driver(id, path, @state[key]))
          end
        end
        definition.checks.each do |event|
          clk = event[:clock]
          level = clocks[clk] ||= read(clk)
          next unless commit && level == 1 && @levels.fetch(clk, 0).zero? && read(event[:enable]) == 1
          ids = [event[:predicate], *event[:args]].compact
          events << [event.merge(name: "#{path}#{event[:name]}"), ids.map { |i| read(i) }]
        end
        writes = sample_ports(commit, clocks, next_state) unless @writes.empty? && @reads.empty?
        changes << lambda do
          @banks.merge!(writes) if writes
          @state.merge!(next_state)
          clocks.each { |clk, value| @levels[clk] = value if commit || value == 0 }
        end
      end
    end

    def self.input_leaf?(port, path)
      input = port.direction == :source
      ty = port.type
      path.each do |key|
        ty = ty[key]
        input = !input if ty.flipped?
      end
      input
    end

    # The same aggregate traversal is used for the reference interpreter
    # and the leaf pins of a compiled model.
    module PortAccess
      def port_type(name) = definition.ports.fetch(name.to_sym).type
      def port_width(name) = port_type(name).width

      def pin(name)
        root, *path = Array(name)
        port = definition.ports.fetch(root.to_sym) { raise Error, "Unknown port #{root}" }
        [port, port.type.canonical_path(path)]
      end

      def poke(name, value)
        port, path = pin(name)
        type = port.type[*path]
        if type.aggregate?
          keys = type.keys.to_a
          if value.is_a?(Hash)
            value.each { |key, v| poke([*Array(name), key], v) }
          elsif value.is_a?(Array) && keys.size == value.size
            keys.zip(value).each { |key, v| poke([*Array(name), key], v) }
          else
            raise Error, "Invalid aggregate input #{name}"
          end
        else
          raise Error, "Cannot drive output #{name}" unless Typed.input_leaf?(port, path)
          write_leaf(port, path, type.check(value))
        end
        self
      end
      alias set_input poke

      def peek(name)
        port, path = pin(name)
        type = port.type[*path]
        return type.keys.map { |k| peek([*Array(name), k]) } if %i[vec mixed_vec].include?(type.kind)
        return type.keys.to_h { |k| [k, peek([*Array(name), k])] } if type.fields
        value = read_leaf(port, path)
        raise UnknownValue, "#{name} has no defined value at cycle #{cycle}" if value.nil?

        type.cast(value)
      end
      alias get_output peek

      def expect(name, expected, message = nil)
        actual = peek(name)
        type = pin(name).then { |p, path| p.type[*path] }
        return self if expectation_matches?(type, actual, expected)
        loc = caller_locations(1, 1).first
        raise Failure, "#{context} #{name} expected=#{expected} actual=#{actual} #{message} at #{loc.path}:#{loc.lineno}"
      end

      # A full aggregate expectation must include every field. Interpret
      # Boolean and enum literals at each leaf exactly as for a scalar.
      def expectation_matches?(type, actual, expected)
        return actual == type.code(expected) unless type.aggregate?
        if actual.is_a?(Array)
          return false unless expected.is_a?(Array) && expected.size == actual.size
          actual.each_index.all? { |i| expectation_matches?(type[i], actual[i], expected[i]) }
        else
          return false unless expected.is_a?(Hash) && expected.size == actual.size
          actual.all? { |key, v| expected.key?(key) && expectation_matches?(type[key], v, expected.fetch(key)) }
        end
      end
      private :expectation_matches?

      def step(*clocks, cycles: 1)
        clocks = [:clock] if clocks.empty?
        raise Error, 'Expected a positive cycle count' unless cycles.is_a?(Integer) && cycles.positive?
        clocks.each do |c|
          port, path = pin(c)
          raise Error, "Expected an input clock at #{c}" unless Typed.input_leaf?(port, path) && port.type[*path].kind == :clock
        end
        cycles.times do
          clocks.each { |c| poke(c, 0) }
          evaluate
          clocks.each { |c| poke(c, 1) }
          commit
        end
        self
      end

      def reset(pin = :reset, clock: :clock, active_low: false, cycles: 1)
        poke(pin, active_low ? 0 : 1)
        step(*Array(clock), cycles: cycles)
        poke(pin, active_low ? 1 : 0)
        evaluate
      end
    end
  end
end
