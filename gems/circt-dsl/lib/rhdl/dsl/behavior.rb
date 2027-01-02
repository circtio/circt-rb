# frozen_string_literal: true

module RHDL
  module DSL
    module Behavior
      extend RHDL::Support::Concern

      class_methods do
        def blocks = @blocks || (superclass.respond_to?(:blocks) ? superclass.blocks : [])
        def behavior_defined? = !blocks.empty?

        def external_state? = @external_state || (superclass.respond_to?(:external_state?) && superclass.external_state?)

        def behavior(external_state: false, &block)
          raise CIRCT::Typed::Error, 'Expected a hardware generation block' unless block
          @external_state = true if external_state
          (@blocks ||= []) << block
        end

        # A component can override the arithmetic policy for its whole family.
        def add(lhs, rhs) = lhs.add_full(rhs)
      end
    end
  end
end
