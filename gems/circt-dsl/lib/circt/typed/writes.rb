# frozen_string_literal: true

module CIRCT
  module Typed
    class Definition
      # Reads in a combinational block see prior writes at the destination
      # width. Clocked blocks read the old state. There is no expression
      # replay: snapshots are handles to the operations already constructed.
      def capture_writes(&block)
        prior = @capture
        @capture = Hash.new { |_, key| prior && prior[key] }
        instance_exec(&block)
        @capture
      ensure
        @capture = prior
      end

      def source_value(value)
        value = owned(value)
        return value unless @ordered && value.direction != :source && value.root < @ordered_limit
        if @bounded_vectors.key?(value.root) && value.path.last.is_a?(Value)
          return selected_lane(value)
        end
        key = destination(value)
        visible_write(key, value) || begin
          @unwritten_reads[key] = true
          value
        end
      end

      def store_assignment(dst, src, loc)
        key = destination(dst)
        statement = {op: :connect, dst: dst.id, src: src.id, loc: loc}
        if @capture
          @capture[key] = [dst, fit_write(dst, src), loc]
          return
        end
        if @sequential && dst.root < @ordered_limit && %i[wire output].include?(@items[dst.root][:op])
          return clocked_write(dst, src, loc)
        end
        # A clocked output is already driven by its state. The common
        # self-alias in a behavior block must not replace that driver.
        if @ordered && dst.equal?(src) && @state_registers.key?(@items[dst.root][:name])
          return
        end
        if @ordered && dst.root < @ordered_limit
          if @current.equal?(@body) && @branches.empty? && %i[wire output].include?(@items[dst.root][:op])
            if @unwritten_reads.key?(key) && holding?(dst, src)
              @latches[@items[dst.root][:name]] = dst
              @ordered.delete(key)
            else
              @ordered[key] = src
            end
            if (prior = @positions[key])
              statement_index, driver_index = prior
              @current[statement_index] = statement
              @drivers[dst.root][driver_index] = [dst.path, [], src.id, loc]
              return
            end
            @positions[key] = [@current.length, @drivers[dst.root]&.length || 0]
          else
            @ordered.delete(key)
            @positions.delete(key)
          end
        end
        record_driver(dst, src.id, loc)
        @current << statement
      end

      private

      def destination(value)
        value.path.empty? ? value.root : [value.root, *value.path]
      end

      def visible_write(key, value)
        return unless @ordered
        captured = @capture && @capture[key]
        return captured[1] if captured
        prior = @ordered[key]
        prior && (@ordered[key] = fit_write(value, prior))
      end

      def fit_write(dst, src)
        return src unless dst.type.integer? && dst.type.width && src.type.width && dst.width != src.width
        src.resize(dst.width)
      end

      # The array declarations clamp indices at the end lanes, including
      # non-power-of-two sizes. A dynamic write preserves all other lanes.
      def selected_lane(value)
        base = @values[value.root]
        index = value.path.last
        values = base.type.length.times.map do |i|
          lane = base[i]
          visible_write([base.id, i], lane) || lane
        end
        result = values.last
        (values.size - 2).downto(0) do |i|
          result = typed_mux(index == i, values[i], result)
        end
        result
      end

      def assign_lane(dst, src)
        base = @values.fetch(dst.root)
        index = dst.path.last
        base.type.length.times do |i|
          lane = base[i]
          prior = @sequential ? lane : visible_write(destination(lane), lane)
          raise Error, "Missing combinational default for #{@items[base.id][:name]}_#{i}" unless prior
          selected = i == base.type.length - 1 ? index >= i : index == i
          assign(lane, typed_mux(selected, src, prior))
        end
      end
    end

    class Value
      def length = type.kind == :vec ? type.length : type.keys.size
      def element_width = type.element.width
      def field?(key) = type.fields&.key?(key.to_sym) || false
      def field_direction(key) = self[key].direction == :source ? :input : :output
      def to_h = type.keys.to_h { |key| [key, self[key]] }
      def each_with_index(&block) = each.with_index(&block)
    end
  end
end
