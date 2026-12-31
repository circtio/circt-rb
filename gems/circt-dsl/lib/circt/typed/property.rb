# frozen_string_literal: true

module CIRCT
  module Typed
    # Properties describe the design, independently of its wires and clocks.
    # Keep the expression for the object model and evaluate on the Ruby side
    # as well so static checks work with just the minimal interpreter.
    class Property
      attr_reader :owner, :type, :value, :node

      def initialize(owner, type, value, node)
        @owner, @type, @value, @node = owner, type.freeze, value.freeze, node.freeze
        freeze
      end

      def +(other) = binary(:integer_add, :Integer, other, &:+)
      def *(other) = binary(:integer_mul, :Integer, other, &:*)
      def <<(other) = shift(:integer_shl, other, &:<<)
      def >>(other) = shift(:integer_shr, other, &:>>)
      def ^(other) = binary(:bool_xor, :Bool, other, &:^)
      def ! = expect_type(:Bool).eq(false)

      def &(other)
        type == :Bool ? binary(:bool_and, :Bool, other, &:&) : binary(:integer_and, :Integer, other, &:&)
      end

      def |(other)
        type == :Bool ? binary(:bool_or, :Bool, other, &:|) : binary(:integer_or, :Integer, other, &:|)
      end

      def ~
        expect_type(:Integer)
        expression(:integer_not, type, ~value)
      end

      def concat(other)
        return binary(:string_concat, :String, other, &:+) if type == :String
        raise Error, 'Expected a list or String property' unless list?
        binary(:list_concat, type, other, &:+)
      end

      def eq(other)
        raise Error, "Cannot compare #{type} properties" unless comparable?(type)
        binary(:prop_eq, type, other, :Bool, &:==)
      end

      def contains(other)
        rhs = owner.prop(other)
        unless list? && type.last == rhs.type && comparable?(rhs.type)
          raise Error, "Cannot test for #{rhs.type} in property list #{type}"
        end
        expression(:list_contains, :Bool, value.include?(rhs.value), rhs)
      end

      def assert(message)
        expect_type(:Bool)
        owner.property_assert(self, owner.prop(message).expect_type(:String))
      end

      def expect_type(expected)
        raise Error, "Expected #{expected} property, got #{type}" unless type == expected
        self
      end

      private

      def list? = type.is_a?(Array) && type.first == :list
      def comparable?(t) = %i[Integer Bool String].include?(t) || (t.is_a?(Array) && t.first == :reference)

      def expression(op, result_type, result, *operands)
        args = [node, *operands.map(&:node)].freeze
        Property.new(owner, result_type, result, kind: :expression, op: op, args: args)
      end

      def binary(op, expected, other, result_type = expected)
        expect_type(expected)
        rhs = owner.prop(other).expect_type(expected)
        expression(op, result_type, yield(value, rhs.value), rhs)
      end

      def shift(op, other)
        binary(op, :Integer, other) do |n, by|
          raise Error, 'Invalid property shift' unless by.between?(0, 1_048_576)
          yield(n, by)
        end
      end
    end

    class Definition
      def prop(value)
        case value
        when Property
          raise Error, 'Property belongs to another module' unless value.owner.equal?(self)
          value
        when Integer
          Property.new(self, :Integer, value, kind: :integer, value: value.to_s.freeze)
        when Float
          raise Error, 'Non-finite Double property' unless value.finite?
          Property.new(self, :Double, value, kind: :double, value: value)
        when String
          text = value.dup.freeze
          Property.new(self, :String, text, kind: :string, value: text)
        when true, false
          Property.new(self, :Bool, value, kind: :bool, value: value)
        when Array
          items = value.map { |v| prop(v) }
          raise Error, 'Expected a nonempty homogeneous property list' unless items.map(&:type).uniq.size == 1
          Property.new(self, [:list, items.first.type], items.map(&:value),
                       kind: :list, items: items.map(&:node).freeze)
        else
          raise Error, "Unsupported property #{value.class}"
        end
      end

      def property(value) = prop(value).node

      def property_object(name, class_name, **fields)
        raise Error, 'An object must have fields' if fields.empty?
        raise Error, "Duplicate property object #{name}" if @objects.any? { |o| o[:name].to_s == name.to_s }
        @objects << {name: name, class: class_name, fields: fields.transform_values { |v| property(v) }}
        Property.new(self, [:reference, class_name.to_sym], name.to_sym, kind: :reference, name: name, class: class_name)
      end

      def property_path(signal)
        # The native core binds this to the final circuit and specialized
        # module names after all children have been elaborated.
        path = signal_name(signal).to_s.freeze
        Property.new(self, :Path, path, kind: :local_path, signal: path)
      end

      def property_assert(condition, message)
        raise Error, "#{message.value} (#{origin.join(':')})" unless condition.value
        @property_assertions << {condition: condition.node, message: message.node, loc: origin}
        nil
      end
    end
  end
end
