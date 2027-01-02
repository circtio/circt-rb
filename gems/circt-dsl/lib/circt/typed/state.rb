# frozen_string_literal: true

module CIRCT
  module Typed
    class Definition
      # Class-level clocked blocks declare the state driven by their writes.
      # The named output or wire is the read side, including inside other
      # clocked blocks. Each occurrence of an instance has its own frame.
      def declare_state
        @state_owners, @edge_writes = {}, []
        @klass._sequential_blocks.each_with_index do |edge, index|
          @sequential = edge
          @edge_writes << []
          evaluate_block(&edge.block)
          (edge.reset_values.keys | edge.initial_values.keys).each do |key|
            reserve_state(self[key], index, edge.block.source_location)
          end
        end
      ensure
        @sequential = nil
      end

      # FIRRTL register declarations must be ordered before consumers of
      # the clocks or resets they generate. Resolve only write destinations
      # here. The blocks and their operand values were built exactly once,
      # in source order, with aliases and combinational logic now available.
      def finish_state
        @clock_pins = {}
        ordered_edges.each do |index|
          edge = @sequential = @klass._sequential_blocks[index]
          at_source(edge.block.source_location) { select_edge(edge) }
          @edge_writes[index].each do |statement, guards|
            dst = @values[statement[:dst]]
            src = @values[statement[:src]]
            state = state_for(@values[dst.root], statement[:loc])
            state = dst.path.reduce(state, :[])
            if @active_reset && !@items[state.root][:init]
              src = at_source(statement[:loc]) { typed_mux(@active_reset, state, src) }
            end
            constrain(state.root, state.path, src.type)
            statement[:dst], statement[:src] = state.id, src.id
            (@drivers[state.root] ||= []) << [state.path, guards, src.id, statement[:loc]]
          end
          at_source(edge.block.source_location) do
            (edge.reset_values.keys | edge.initial_values.keys).each do |key|
              next if @state_registers.key?(key)
              state = state_for(self[key], origin)
              assign(state, state)
            end
          end
        end
      ensure
        @sequential = @edge_clock = @edge_reset = @active_reset = nil
        @clock_pins = @state_owners = @edge_writes = nil
      end

      def finish_latches
        @latches.each_key { |signal| @annotations << {kind: :latch, signal: signal} }
      end

      private

      def select_edge(edge)
        @edge_clock = @clock_pins[edge.clock] ||= begin
          pin = self[edge.clock]
          pin.type.kind == :clock ? pin : pin.as_clock
        end
        @edge_reset = @active_reset = nil
        return unless edge.reset

        reset = self[edge.reset]
        active = reset.type.kind == :bool ? reset : reset.as_bool
        @active_reset = edge.reset_active_low ? !active : active
        @edge_reset = edge.reset_kind == :async ? @active_reset.as_async_reset : @active_reset
      end

      def reserve_state(dst, index, loc)
        previous = @state_owners[dst.root]
        if previous && previous != index
          key = @items[dst.root][:name]
          raise Error, "Multiple clocked blocks drive #{key} at #{loc.join(':')}"
        end
        @state_owners[dst.root] = index
      end

      def clocked_write(dst, src, loc)
        reserve_state(dst, @edge_writes.size - 1, loc)
        statement = {op: :connect, dst: dst.id, src: src.id, loc: loc}
        @edge_writes.last << [statement, @branches]
        @current << statement
      end

      def ordered_edges
        edges = @klass._sequential_blocks
        return [0] if edges.one?
        sources, order, marks = {}, [], {}
        edges.each_index do |first|
          pending = [[first, false]]
          until pending.empty?
            index, ready = pending.pop
            next if marks[index] == :done
            if ready
              marks[index] = :done
              order << index
              next
            end
            edge = edges[index]
            raise Error, "Cyclic clock dependency at #{edge.block.source_location.join(':')}" if marks.key?(index)
            marks[index] = :started
            pending << [index, true]
            [edge.clock, edge.reset].compact.each do |key|
              dependencies = sources[key] ||= producer_edges(self[key].id)
              dependencies.each { |i| pending << [i, false] unless i == index }
            end
          end
        end
        order
      end

      def producer_edges(signal)
        seen, pending, edges = {}, [signal], []
        until pending.empty?
          id = pending.pop
          next if seen[id]
          seen[id] = true
          if @state_owners.key?(id)
            edges << @state_owners[id]
            next
          end
          item = @items[id]
          case item[:op]
          when :prim then pending.concat(item[:args])
          when :node, :at, :field, :index then pending << item[:arg]
          when :output, :wire
            @drivers.fetch(id, []).each do |_, guards, src|
              pending << src if src
              guards.each { |guard, _| pending << guard }
            end
          end
        end
        edges.uniq
      end

      def state_for(signal, loc)
        key = @items[signal.root][:name]
        return @state_registers.fetch(key) if @state_registers.key?(key)
        raise Error, "Cannot drive read-only #{key}" if signal.direction == :source
        options = {clock: @edge_clock, loc: loc}
        if @sequential.reset_values.key?(key)
          # Classic two-state simulation starts from these defaults even
          # without a reset pin. Only an explicit preset changes power-on RTL.
          value = initial_bits(signal.type, @sequential.reset_values.fetch(key))
          @state_defaults[key] = value
          options.merge!(reset: @edge_reset, init: value) if @edge_reset
        end
        if @sequential.initial_values.key?(key)
          options[:preset] = initial_bits(signal.type, @sequential.initial_values.fetch(key))
        end
        name = :"#{key}_reg"
        name = unique(name) if @names.key?(name)
        state = at_source(loc) { dont_touch(reg(name, signal.type, **options)) }
        @state_registers[key] = state
        # This alias is unconditional, even when the first write is guarded.
        signal.type.each_leaf do |path, _, _|
          dst, src = path.reduce(signal, :[]), path.reduce(state, :[])
          (@drivers[dst.root] ||= []) << [dst.path, [], src.id, loc]
          @body << {op: :connect, dst: dst.id, src: src.id, loc: loc}
        end
        state
      end

      def initial_bits(type, raw)
        value = raw.is_a?(Symbol) && !type.codes ? param(raw) : raw
        return type.cast(type.code(value)) unless type.aggregate?

        if type.kind == :vec
          raise Error, "Expected #{type.inspect} initial value" unless value.is_a?(Array) && value.size == type.length
          return value.map { |member| initial_bits(type.element, member) }
        end
        unless value.is_a?(Hash) && value.size == type.fields.size && value.keys.all? { |k| type.fields.key?(k) }
          raise Error, "Expected #{type.inspect} initial value"
        end
        value.to_h { |name, member| [name, initial_bits(type[name], member)] }
      end

      # Only a direct holding mux or a one-bit gate with a path back to
      # itself denotes a level-sensitive latch. Other cycles stay invalid.
      def holding?(dst, src)
        return false unless dst.path.empty?
        node = @items[src.id]
        while node[:op] == :prim && %i[pad bits asUInt asSInt].include?(node[:name])
          node = @items[node[:args].first]
        end
        return false unless node[:op] == :prim &&
                            (node[:name] == :mux || (dst.type.width == 1 && %i[and or].include?(node[:name])))
        pending, visited = node[:args].dup, {}
        until pending.empty?
          id = pending.pop
          return true if id == dst.id
          next if visited.key?(id)
          visited[id] = true
          item = @items[id]
          case item[:op]
          when :prim then pending.concat(item[:args])
          when :node, :field, :at then pending << item[:arg]
          end
        end
        false
      end
    end
  end
end
