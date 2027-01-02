# frozen_string_literal: true

module RHDL
  module DSL
    module Sequential
      extend RHDL::Support::Concern

      def self.active_low_reset_name?(name)
        key = name.to_s
        key == 'rstn' || key == 'resetn' || key.end_with?('_n', '_l', '_rstn', '_resetn')
      end

      SequentialBlock = Struct.new(:clock, :reset, :reset_kind, :reset_active_low, :reset_values, :initial_values, :block)

      class_methods do
        def _sequential_blocks
          @_sequential_blocks || (superclass.respond_to?(:_sequential_blocks) ? superclass._sequential_blocks : [])
        end
        def sequential_defined? = !_sequential_blocks.empty?

        def sequential(clock:, reset: nil, reset_kind: :async, reset_values: {}, initial_values: {},
                       reset_active_low: nil, &block)
          raise ArgumentError, 'reset_kind must be :async or :sync' unless %i[async sync].include?(reset_kind)
          raise ArgumentError, 'Expected a clocked hardware generation block' unless block

          reset_active_low = Sequential.active_low_reset_name?(reset) if reset_active_low.nil?
          (@_sequential_blocks ||= []) << SequentialBlock.new(
            clock, reset, reset_kind, reset_active_low,
            reset_values.transform_keys(&:to_sym), initial_values.transform_keys(&:to_sym), block
          ).freeze
        end
      end
    end
  end
end
