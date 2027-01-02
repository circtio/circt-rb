# frozen_string_literal: true

module CIRCT
  module Typed
    class Definition
      private

      # A = {D, B[3:2]} and B = {E, A[3:2]} each look cyclic as words.
      # Trace just the routed lanes, once, before either consumer sees them.
      # Logic, storage, conditionals and arbitrary instances are boundaries.
      def resolve_packed_feedback
        return unless @items.any? { |i| i[:op] == :prim && i[:name] == :cat }

        aliases = {}
        @drivers.each do |id, writes|
          next unless writes.size == 1 && %i[wire output].include?(@items[id][:op])
          path, conditions, source = writes.first
          next unless path.empty? && conditions.empty? && source && @types[id].integer?
          next if @types[id].width != @types[source].width && @types[source].signed?
          aliases[id] = source
        end
        return if aliases.empty?

        packed_buffer_links(aliases) unless @children.empty?
        pending = packed_dependencies(aliases)
        return if pending.empty?

        @body.each do |statement|
          next unless statement[:op] == :connect && pending.key?(statement[:dst])
          source = statement[:src]
          next unless @items[source][:op] == :prim
          id = statement[:dst]
          replacement = at_source(statement[:loc]) { packed_source(id, pending) }
          statement[:src] = @drivers.fetch(id).first[2] = replacement.id
        end
      end

      # A direct port-to-port connection of equal width is transparent. Keep
      # the instance in the hierarchy even when tracing an output through it.
      def packed_buffer_links(aliases)
        @items.each_with_index do |item, id|
          next unless item[:op] == :field && (child = @children[item[:arg]])
          output = child.ports[item[:name]]
          next unless output && output.type.integer? && child.items[output.id][:op] == :output
          writes = child.drivers[output.id]
          next unless writes&.size == 1
          path, conditions, src = writes.first
          next unless path.empty? && conditions.empty? && src
          input = child.items[src]
          next unless input[:op] == :input && child.types[src].width == output.width
          inputs = @drivers[item[:arg]]&.select { |keys, *| keys == [input[:name]] }
          next unless inputs&.size == 1 && inputs.first[1].empty?
          source = inputs.first[2]
          aliases[id] = source if source && @types[source].width == output.width
        end
      end

      # Peel the acyclic portion in linear time. Follow shared primitives by
      # their integer IDs so even long chains have bounded Ruby call depth.
      def packed_dependencies(aliases)
        users, waiting = {}, {}
        links = aliases.dup
        @items.each_with_index do |op, id|
          case op[:op]
          when :node then links[id] = op[:arg]
          when :prim
            next unless %i[cat bits head tail asUInt asSInt pad].include?(op[:name])
            next if op[:name] == :pad && @types[op[:args].first].signed?
            links[id] = op[:args]
          end
        end
        queue = []
        links.each do |id, sources|
          n = 0
          Array(sources).each do |source|
            next unless links.key?(source)
            (users[source] ||= []) << id
            n += 1
          end
          waiting[id] = n
          queue << id if n.zero?
        end
        until queue.empty?
          id = queue.pop
          links.delete(id)
          users[id]&.each { |user| queue << user if (waiting[user] -= 1).zero? }
        end
        links
      end

      def packed_source(root, links)
        stack = [[root, 0, @types[root].width]]
        active = {}
        parts = []
        until stack.empty?
          id, low, count, leave = stack.pop
          if leave
            active.delete(leave)
            next
          end
          width = @types[id].width
          valid = [count, [width - low, 0].max].min
          parts << lit(0, width: count - valid) if valid < count
          next if valid.zero?
          unless (sources = links[id])
            signal = @values.fetch(id)
            parts << (valid == width ? signal : signal.bits(low + valid - 1, low))
            next
          end

          key = [id, low, valid]
          raise Error, "Combinational cycle through #{@name}.#{@items[root][:name]}[#{low}]" if active[key]
          active[key] = true
          stack << [nil, nil, nil, key]
          if sources.is_a?(Integer)
            stack << [sources, low, valid]
            next
          end
          op = @items[id]
          case op[:name]
          when :cat
            offset = 0
            sources.reverse_each do |source|
              finish = offset + @types[source].width
              start = [offset, low].max
              stop = [finish, low + valid].min
              stack << [source, start - offset, stop - start] if start < stop
              offset = finish
              break if offset >= low + valid
            end
          when :bits then stack << [sources.first, low + op[:params].last, valid]
          when :head then stack << [sources.first, low + @types[sources.first].width - width, valid]
          else stack << [sources.first, low, valid]
          end
        end
        joined = cat(*parts)
        @types[root].signed? ? joined.as_sint : joined
      end
    end
  end
end
