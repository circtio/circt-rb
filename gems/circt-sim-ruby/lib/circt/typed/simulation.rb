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
  end

  class TypedRawComponent
    attr_reader :definition, :cycle, :name

    def initialize(name = nil, choices: {}, layers: nil, **parameters)
      definition = self.class.elaborate(choices: choices, layers: layers, **parameters)
      initialize_definition(name || definition.name, definition)
    end

    def initialize_definition(name, definition)
      @name, @definition = name, definition
      @definition.require_simulation!(:ruby)
      @frame = Typed::Frame.new(@definition)
      @cycle = 0
    end

    private :initialize_definition

    def backend = :ruby

    def write_leaf(port, path, value)
      @frame.inputs[[port.id, *path]] = value
      @frame.clear
    end

    def read_leaf(port, path) = @frame.read(port.id, path)

    def evaluate = sample(false)
    def commit = sample(true)
    def propagate = sample(true)

    def sample(commit)
      check_deadline if commit
      changes, events = [], []
      @frame.sample(commit, changes, events)
      changes.each(&:call)
      @frame.clear
      @cycle += 1 if commit
      @waves&.capture(self)
      process_events(events)
      self
    end
  end
end
