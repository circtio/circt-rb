# frozen_string_literal: true

# Structure DSL for HDL Components
#
# This module provides class-level DSL methods for defining component structure:
# - instance: Instantiate sub-components
# - port: Connect signals to sub-component ports
#
# @example Hierarchical component
#   class MyDatapath < Component
#     include RHDL::DSL::Structure
#
#     input :a, width: 8
#     output :result, width: 8
#
#     instance :alu, ALU, width: 8
#     instance :reg, Register, width: 8
#
#     port :a => [:alu, :a]
#     port [:alu, :result] => [:reg, :d]
#     port [:reg, :q] => :result
#   end

require 'rhdl/support/concern'
require 'rhdl/support/inflections'

module RHDL
  module DSL
    module Structure
      extend RHDL::Support::Concern

      class_methods do
        def inherited(subclass)
          super
          # Copy definitions to subclass
          instances = _instance_defs.map { |inst| inst.merge(connections: inst[:connections].dup) }
          subclass.instance_variable_set(:@_instance_defs, instances.concat(subclass._instance_defs))
          subclass.instance_variable_set(:@_connection_defs, _connection_defs + subclass._connection_defs)
        end

        def _instance_defs
          @_instance_defs ||= []
        end

        def _connection_defs
          @_connection_defs ||= []
        end

        # Check if structure is defined (has instances)
        def structure_defined?
          !_instance_defs.empty?
        end

        # Define a sub-component instance (class-level)
        #
        # @param name [Symbol] Instance name
        # @param component_class [Class] Component class to instantiate
        # @param params [Hash] Parameters to pass to the component
        #
        # @example
        #   class MyDatapath < Component
        #     input :a, width: 8
        #     output :result, width: 8
        #
        #     instance :alu, ALU, width: 8
        #     instance :reg, Register, width: 8
        #
        #     port :a => [:alu, :a]
        #     port [:alu, :result] => [:reg, :d]
        #     port [:reg, :q] => :result
        #   end
        #
        def instance(name, component_class, **params)
          module_name = if component_class.respond_to?(:verilog_module_name)
                          component_class.verilog_module_name
                        else
                          component_class.name.split('::').last.underscore
                        end
          _instance_defs << {
            name: name,
            component_class: component_class,
            module_name: module_name,
            parameters: params,
            connections: {}
          }
        end

        # Define connections between signals and instance ports (class-level)
        #
        # @param mappings [Hash] Signal to port mappings
        #   Formats:
        #   - port :clk => [:pc, :clk]              # Signal to instance port
        #   - port :clk => [[:pc, :clk], [:acc, :clk]]  # Signal to multiple ports
        #   - port [:alu, :result] => :result      # Instance output to signal
        #   - port [:alu, :result] => [:reg, :d]   # Instance to instance
        #
        def port(mappings)
          mappings.each do |source, dest|
            _connection_defs << { source: source, dest: dest }

            if dest.is_a?(Array) && dest.first.is_a?(Array)
              # Multiple destinations: port :clk => [[:pc, :clk], [:acc, :clk]]
              dest.each { |d| add_port_connection(source, d) }
            elsif dest.is_a?(Array) && dest.length == 2
              # Single destination: port :clk => [:pc, :clk]
              add_port_connection(source, dest)
            end

            # A sibling input also needs the source instance's output wire,
            # even when it has no connection to a named parent signal.
            add_output_connection(source, dest) if source.is_a?(Array) && source.length == 2
          end
        end

        private

        def add_port_connection(signal, dest)
          inst_name, port_name = dest
          inst_def = _instance_defs.find { |i| i[:name] == inst_name }
          return unless inst_def

          inst_def[:connections][port_name] = signal
        end

        def add_output_connection(source, signal)
          inst_name, port_name = source
          inst_def = _instance_defs.find { |i| i[:name] == inst_name }
          return unless inst_def

          inst_def[:connections][port_name] = signal
        end
      end
    end
  end
end
