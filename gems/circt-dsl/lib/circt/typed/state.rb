# frozen_string_literal: true

module CIRCT
  module Typed
    class Definition
      # Class-level clocked blocks declare the state driven by their writes.
      # The named output or wire is the read side, including inside other
      # clocked blocks. Each occurrence of an instance has its own frame.
      def declare_state
        @state_owners, @clock_pins = {}, {}
        @klass._sequential_blocks.each do |edge|
          @sequential = edge
          at_source(edge.block.source_location) { select_edge(edge) }
          evaluate_block(&edge.block)
          at_source(edge.block.source_location) do
            (edge.reset_values.keys | edge.initial_values.keys).each do |key|
              next if @state_registers.key?(key)
              storage = state_for(self[key], origin)
              assign(storage, storage)
            end
          end
        end
      ensure
        @sequential = @edge_clock = @edge_reset = @active_reset = @state_owners = @clock_pins = nil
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

      def clocked_write(dst, src, loc)
        state = state_for(@values[dst.root], loc)
        state = dst.path.reduce(state, :[])
        if @active_reset && !@items[state.root][:init]
          src = typed_mux(@active_reset, state, src)
        end
        constrain(state.root, state.path, src.type)
        record_driver(state, src.id, loc)
        @current << {op: :connect, dst: state.id, src: src.id, loc: loc}
      end

      def state_for(signal, loc)
        key = @items[signal.root][:name]
        if @state_registers.key?(key)
          unless @state_owners[key].equal?(@sequential)
            raise Error, "Multiple clocked blocks drive #{key} at #{loc.join(':')}"
          end
          return @state_registers[key]
        end

        raise Error, "Cannot drive read-only #{key}" if signal.direction == :source
        @state_owners[key] = @sequential
        options = {clock: @edge_clock, loc: loc}
        if @edge_reset && @sequential.reset_values.key?(key)
          options[:reset] = @edge_reset
          options[:init] = initial_bits(signal, @sequential.reset_values.fetch(key))
        end
        if @sequential.initial_values.key?(key)
          options[:preset] = initial_bits(signal, @sequential.initial_values.fetch(key))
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

      def initial_bits(signal, raw)
        value = raw.is_a?(Symbol) && !signal.type.codes ? param(raw) : raw
        value.is_a?(Integer) && signal.type.integer? ? signal.type.cast(value) : value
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
