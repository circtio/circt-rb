# frozen_string_literal: true

module CIRCT
  module Typed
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
      def port_type(name)
        port, path = pin(name)
        port.type[*path]
      end
      def port_width(name) = port_type(name).width

      def pin(name)
        root, *path = Array(name)
        root, *path = definition.pin_aliases[root.to_sym] if path.empty? && definition.pin_aliases.key?(root.to_sym)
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
          drive_clock_low
          clocks.each { |c| poke(c, 1) }
          commit
        end
        self
      end

      def drive_clock_low = evaluate
      private :drive_clock_low

      def reset(pin = :reset, clock: :clock, active_low: false, cycles: 1)
        poke(pin, active_low ? 0 : 1)
        step(*Array(clock), cycles: cycles)
        poke(pin, active_low ? 1 : 0)
        evaluate
      end
    end
  end
end
