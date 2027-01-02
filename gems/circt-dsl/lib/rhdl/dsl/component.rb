# frozen_string_literal: true

require 'rhdl/support/concern'

module RHDL
  module Sim
    # Base class for all HDL components with simulation support
    #
    # Components are defined using class-level declarations:
    # - input/output: Define I/O ports
    # - wire: Define internal wires (signals)
    # - instance: Instantiate sub-components
    # - port: Connect signals to sub-component ports
    # - behavior: Define combinational logic
    #
    # @example Simple combinational component
    #   class MyAnd < Component
    #     input :a
    #     input :b
    #     output :y
    #
    #     behavior do
    #       y <= a & b
    #     end
    #   end
    #
    # @example Hierarchical component with sub-components
    #   class MyDatapath < Component
    #     input :a, width: 8
    #     input :b, width: 8
    #     output :result, width: 8
    #
    #     wire :alu_out, width: 8
    #
    #     instance :alu, ALU, width: 8
    #     instance :reg, Register, width: 8
    #
    #     port :a => [:alu, :a]
    #     port :b => [:alu, :b]
    #     port [:alu, :result] => :alu_out
    #     port :alu_out => [:reg, :d]
    #     port [:reg, :q] => :result
    #   end
    #
    class Component
      # Include DSL modules for defining component structure
      include RHDL::DSL::Ports
      include RHDL::DSL::Structure
      include RHDL::DSL::Vec
      include RHDL::DSL::Bundle
      include RHDL::DSL::Codegen unless RUBY_ENGINE == 'mruby'
      extend RHDL::DSL::InstanceFactory unless RUBY_ENGINE == 'mruby'

      class << self
        def inherited(subclass)
          super
        end

        # Check if behavior block is defined
        def behavior_defined?
          instance_variable_defined?(:@_behavior_block) && @_behavior_block
        end

        def _behavior_block
          @_behavior_block
        end

        # Define a behavior block for unified simulation and synthesis
        #
        # @example Basic combinational logic
        #   class MyAnd < Component
        #     input :a
        #     input :b
        #     output :y
        #
        #     behavior do
        #       y <= a & b
        #     end
        #   end
        #
        def behavior(**options, &block)
          @_behavior_block = BehaviorBlockDef.new(block, **options)
        end

        # Simple value object to hold behavior block definition
        class BehaviorBlockDef
          attr_reader :block, :options

          def initialize(block, **options)
            @block = block
            @options = options
          end
        end
      end
    end

    class SequentialComponent < Component
      class << self
        # Check if sequential block is defined
        def sequential_defined?
          respond_to?(:_sequential_blocks) ? _sequential_blocks.any? : (respond_to?(:_sequential_block) && _sequential_block)
        end
      end
    end
  end
end
