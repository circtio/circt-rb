# frozen_string_literal: true

module RHDL
  module DSL
    module Vec
      extend RHDL::Support::Concern

      class_methods do
        # vec(4, uint(8)) constructs a type. vec :stages, count: 4,
        # width: 8 declares an internal signal of that same type.
        def vec(name, element = nil, count: nil, width: 1, direction: nil)
          return super(name, element) if count.nil?
          unless element.nil? && [nil, :input, :output].include?(direction)
            raise CIRCT::Typed::Error, "Invalid vector declaration #{name}"
          end
          declare(direction || :wire, name.to_sym, super(count, uint(width)), clamp: true)
        end

        def input_vec(name, count:, width: 1) = vec(name, count: count, width: width, direction: :input)
        def output_vec(name, count:, width: 1) = vec(name, count: count, width: width, direction: :output)
      end
    end
  end
end
