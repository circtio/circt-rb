# frozen_string_literal: true

module CIRCT
  module Typed
    class Definition
      # Compute the leaves assigned on all paths. A later conditional write
      # preserves a prior default. A dynamic subscript alone never guarantees
      # a write to a particular lane. Registers may retain their current value.
      def driven_leaves(statements)
        driven = {}
        statements.each do |stmt|
          case stmt[:op]
          when :connect, :invalidate, :define
            dst = @values.fetch(stmt[:dst])
            next if dst.path.any? { |key| key.is_a?(Value) }
            driven[[dst.root, *dst.path]] = true
          when :when
            yes = driven_leaves(stmt.fetch(:then))
            no = driven_leaves(stmt.fetch(:otherwise))
            yes.each_key { |key| driven[key] = true if no.key?(key) }
          when :layer
            driven.merge!(driven_leaves(stmt.fetch(:body)))
          end
        end
        driven
      end

      def validate_connections
        assigned = driven_leaves(@body)
        pins = {}
        @items.each_with_index do |item, id|
          kind = item[:op]
          next unless %i[input output instance wire].include?(kind)
          value = @values.fetch(id)
          value.type.each_leaf do |path, leaf, _|
            loc = item[:loc]&.join(':')
            if %i[input output].include?(kind)
              pin = [item[:name], *path].join('_')
              if pins.key?(pin)
                raise Error, "#{name}: duplicate flattened port #{pin} at #{loc}, first defined at #{pins[pin]}"
              end
              pins[pin] = loc
            end
            next if @klass <= TypedExternal || leaf.kind == :analog
            next if kind != :wire && Typed.input_leaf?(value, path)
            next if assigned.key?([id, *path])
            address = [item[:name], *path].map.with_index { |k, i| i.zero? ? k : "[#{k}]" }.join
            raise Error, "Unconnected #{name}.#{address} at #{loc}. Drive every branch or explicitly invalidate this leaf."
          end
        end
      end

      # This is a conservative elaboration report, independent of any
      # simulator's power-on fill pattern. It is stable across clock steps.
      def remember_startup
        @startup_before_randomization ||= unknown_startup
      end

      def unknown_startup(prefix = '')
        return @startup_before_randomization if prefix.empty? && @startup_before_randomization
        entries = []
        @items.each_with_index do |item, id|
          path = "#{prefix}#{item[:name]}"
          cause = case item[:op]
                  when :reg then :uninitialized_register unless item[:init] || item[:preset]
                  when :memory then :unwritten_memory unless item[:initial]
                  when :read
                    bank = @items.fetch(item[:memory])
                    path = "#{prefix}#{bank[:name]}.read#{id}"
                    :synchronous_read if bank[:sync]
                  when :instance
                    entries.concat(@children.fetch(id).unknown_startup("#{path}."))
                    nil
                  end
          entries << {path: path, cause: cause, loc: item[:loc]&.dup}.freeze if cause
        end
        entries.freeze
      end
    end

    module PortAccess
      def unknown_startup = definition.unknown_startup
    end
  end
end
