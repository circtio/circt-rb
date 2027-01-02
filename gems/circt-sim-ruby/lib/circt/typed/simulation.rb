# frozen_string_literal: true

module CIRCT
  module Typed
    # Both interactive engines can export mutable memory images back to
    # the compiler without rewriting the underlying hardware declaration.
    module StorageSnapshot
      def storage_snapshot
        memories = {}
        definition.storage_ids.each_value do |id|
          words = banks.fetch(id).to_a
          initial = definition.items.fetch(id)[:initial]
          next if !initial && words.all?(&:zero?)
          type = definition.types.fetch(id)
          image = words.map { |word| type.cast(word).to_s }
          memories[id] = image unless image == initial
        end
        images = children.transform_values(&:storage_snapshot).compact
        {memories: memories, children: images} unless memories.empty? && images.empty?
      end
    end

    # One frame per hardware instance, even when instances share a generated
    # definition. A sample reads only the old state of the whole hierarchy.
    class Frame
      include StorageSnapshot
      EMPTY = [].freeze
      attr_reader :definition, :path, :children, :banks, :revision, :observers

      def initialize(definition, parent = nil, instance = nil)
        @definition, @parent, @instance = definition, parent, instance
        @inputs, @state, @levels = {}, {}, {}
        @revision = parent ? parent.revision : [0]
        @observers = parent ? parent.observers : []
        @memo, @busy = {}, {}
        @latches = definition.latches.values.to_h { |value| [value.id, 0] }
        @path = parent ? "#{parent.path}#{parent.definition.items[instance][:name]}." : ''
        @children = definition.children.to_h { |id, child| [id, Frame.new(child, self, id)] }
        @registers = definition.items.each_index.select { |i| item(i)[:op] == :reg }
        @writes = definition.items.select { |e| e[:op] == :write }
        @reads = definition.items.each_index.select { |i| item(i)[:op] == :read && item(item(i)[:memory])[:sync] }
        # The two-state Ruby shell starts classic registers at their
        # declared reset value. An explicit hardware preset wins below.
        definition.state_registers.each do |name, reg|
          value = definition.state_defaults[name]
          reg.type.each_leaf do |path, _, _|
            @state[leaf_key(reg.id, path)] = value.nil? ? 0 : path.reduce(value, :[])
          end
        end
        @registers.each do |id|
          values = item(id)[:preset]
          next unless values
          type(id).each_leaf.with_index do |(path, _, _), i|
            @state[leaf_key(id, path)] = Integer(values.fetch(i), 10)
          end
        end
        @banks = {}
        declared = definition.storage_ids.values
        definition.items.each_with_index do |op, id|
          next unless op[:op] == :memory
          # An unwritten typed memory is unknown. A class-declared RAM has
          # zero-filled storage for direct host access in the Ruby shell.
          @banks[id] = if op[:initial]
                         op[:initial].map { |value| Integer(value, 10) }
                       elsif declared.include?(id)
                         Array.new(op[:depth], 0)
                       else
                         {}
                       end
        end
      end

      # A generated clock may be high before the first testbench action.
      # Capture its resting level only after all children and pins exist.
      def initialize_clocks
        @children.each_value(&:initialize_clocks)
        clocks = (@registers + @reads).map { |id| item(id)[:clock] }
        clocks.concat(@writes.map { |port| port[:clock] })
        clocks.concat(@definition.checks.map { |event| event[:clock] })
        clocks.compact.uniq.each { |clk| @levels[clk] = read(clk) || 0 }
      end

      attr_writer :component

      # Software-only instances have no expression driving their outputs.
      # Their Ruby model publishes to ordinary wires on a committed sample.
      def attach_device(device)
        @device = device
        @device_inputs, @device_outputs, @device_clocks = {}, {}, {}
        definition.ports.each do |name, port|
          port.type.each_leaf do |suffix, leaf, _|
            pin = suffix.empty? ? name : [name, *suffix].join('_').to_sym
            if Typed.input_leaf?(port, suffix)
              @device_inputs[pin] = [port.id, suffix]
              @device_clocks[pin] = @device_inputs[pin] if leaf.kind == :clock
            else
              @device_outputs[leaf_key(port.id, suffix)] = pin
            end
          end
        end
      end

      def backend = :ruby
      def close = nil

      def advance(commit)
        changes, events = [], []
        sample(commit, changes, events)
        changes.each(&:call)
        clear
        events
      end

      def clear
        @revision[0] += 1
      end

      # Scalar values already have a unique item id. Only aggregate leaves
      # need an additional path in the input, state and evaluation tables.
      def leaf_key(id, path) = path.empty? ? id : [id, *path]

      def drive(id, path, value)
        @inputs[leaf_key(id, path)] = value
        clear
      end

      def register(name)
        @state.fetch(definition.state_registers.fetch(name).id)
      end

      def set_register(name, value)
        reg = definition.state_registers.fetch(name)
        @state[reg.id] = reg.type.cast(value)
        clear
      end

      def item(id) = @definition.items.fetch(id)
      def type(id) = @definition.types.fetch(id)

      def read(id, path = EMPTY)
        if @seen != @revision[0]
          @seen = @revision[0]
          @memo.clear
        end
        key = leaf_key(id, path)
        return @memo[key] if @memo.key?(key)
        if @busy[key]
          return @latches.fetch(id) if @latches.key?(id)
          raise Error, "Combinational loop at #{@definition.name}.#{item(id)[:name]} #{path}"
        end
        @busy[key] = true
        begin
          value = evaluate(id, path, key)
          ty = path.empty? ? type(id) : type(id)[*path]
          value = ty.cast(value)
          @latches[id] = value if @latches.key?(id)
          @memo[key] = value
        ensure
          @busy.delete(key)
        end
      end

      def evaluate(id, path, key)
        expr = item(id)
        case expr[:op]
        when :callback
          @component.instance_exec(&@definition.callbacks.fetch(id)) ? 1 : 0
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
            @parent ? @parent.driver(@instance, [expr[:name], *path]) : @inputs.fetch(key, 0)
          elsif @device
            @device.get_output(@device_outputs.fetch(key))
          else
            driver(id, path)
          end
        when :wire then driver(id, path)
        when :read
          return @state[id] if item(expr[:memory])[:sync]
          return unless read(expr[:enable]) == 1
          address = read(expr[:addr])
          @banks.fetch(expr[:memory])[address] if address
        when :reg
          if async?(expr[:reset]) && read(expr[:reset]) == 1
            read(expr[:init], path)
          else
            @state[key]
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
        driver = @definition.drivers.fetch(instance, EMPTY).reverse_each.find { |path, _, _| path == [name] }
        driver && async?(driver.fetch(2))
      end

      def driver(id, path, hold = nil)
        @definition.drivers.fetch(id, EMPTY).reverse_each do |keys, guards, src|
          next unless keys.size == path.size
          next unless keys.empty? || keys.each_with_index.all? do |key, k|
            (key.is_a?(Value) ? read(key.id) : key) == path[k]
          end
          taken = guards.empty? || guards.all? do |cond, positive|
            test = read(cond)
            return if test.nil?
            (test == 1) == positive
          end
          return src && read(src) if taken
        end
        hold
      end

      # An imported case statement can have thousands of priority arms.
      # Follow only the selected branches. Cast and memoize each result on
      # the way back so shared subexpressions retain their own widths.
      def read_mux_chain(id)
        pending = []
        until @memo.key?(id) || @busy.key?(id)
          branch = item(id)
          break unless branch[:op] == :prim && branch[:name] == :mux

          pending << id
          @busy[id] = true
          condition, high, low = branch[:args]
          select = read(condition)
          id = select.nil? ? nil : (select == 1 ? high : low)
          break unless id
        end
        value = id && read(id)
        pending.reverse_each do |node|
          value = type(node).cast(value)
          @memo[node] = value
        end
        value
      ensure
        pending.each { |node| @busy.delete(node) }
      end

      def primitive(expr)
        op = expr[:name]
        left, right, other = expr[:args]
        a = read(left)
        if op == :mux
          return if a.nil?
          selected = a == 1 ? right : other
          return item(selected)[:name] == :mux ? read_mux_chain(selected) : read(selected)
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
        when :dshlw then b >= type(left).width ? 0 : a << b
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
          data = type(mem).cast(read(port[:data]))
          # Initialized banks lower to vector registers with ordered writes.
          # Independent physical RAM ports must agree on a shared word.
          writes[key] = (item(mem)[:initial] || writes.fetch(key, data) == data) ? data : nil
        end
        @reads.each do |id|
          port = item(id)
          next unless edge.call(port)
          mem = port[:memory]
          key = [mem, read(port[:addr])]
          next_state[id] = if read(port[:enable]) != 1
                             nil
                           elsif !writes.key?(key) || item(mem)[:read_under_write] == :old
                             @banks.fetch(mem)[key.last] if key.last
                           elsif item(mem)[:read_under_write] == :new
                             writes[key]
                           end
        end
        writes
      end

      def sample_device(commit, changes)
        # During settling only a falling clock must reach an edge detector.
        # Capture every input before running any stateful callback, so
        # siblings cannot observe each other's updates in the same sample.
        unless commit
          falling = @device_clocks.any? { |pin, (id, path)| @device.in_val(pin) == 1 && read(id, path) == 0 }
          return unless falling
        end

        inputs = @device_inputs.transform_values do |id, path|
          read(id, path) || raise(UnknownValue, "Unknown input to #{@path}#{item(id)[:name]}")
        end
        changes << lambda do
          inputs.each { |pin, value| @device.set_input(pin, value) }
          commit ? @device.commit : @device.propagate
        end
      end

      def sample(commit, changes, events)
        return sample_device(commit, changes) if @device

        @latches.each_key { |id| read(id) }
        @children.each_value { |child| child.sample(commit, changes, events) }
        return if @registers.empty? && @writes.empty? && @reads.empty? && definition.checks.empty?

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
            key = leaf_key(id, path)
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
          writes&.each { |(bank, address), value| @banks.fetch(bank)[address] = value }
          @state.merge!(next_state)
          clocks.each { |clk, value| @levels[clk] = value if commit || value == 0 }
        end
      end
    end
  end
end
