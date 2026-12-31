# frozen_string_literal: true

# Port and Signal DSL for HDL Components
#
# This module provides class-level DSL methods for defining component interfaces:
# - input/output: Define I/O ports
# - wire: Define internal signals
# - parameter: Define parameterized values
#
# @example Simple component
#   class MyAnd < Component
#     include RHDL::DSL::Ports
#
#     input :a
#     input :b
#     output :y
#   end
#
# @example Parameterized component
#   class Register < Component
#     include RHDL::DSL::Ports
#
#     parameter :width, default: 8
#     input :d, width: :width
#     output :q, width: :width
#   end

require 'rhdl/support/concern'

module RHDL
  module DSL
    module Ports
      extend RHDL::Support::Concern

      # Simple structs for port/signal definitions
      PortDef = Struct.new(:name, :direction, :width, :default)
      SignalDef = Struct.new(:name, :width)

      class_methods do
        def inherited(subclass)
          super
          # mruby runs the Class.new block before inherited. Keep definitions
          # already declared on the child, after the parent's definitions.
          subclass.instance_variable_set(:@_port_defs, _port_defs + subclass._port_defs)
          subclass.instance_variable_set(:@_signal_defs, _signal_defs + subclass._signal_defs)
          subclass.instance_variable_set(:@_parameter_defs, _parameter_defs.merge(subclass._parameter_defs))
        end

        def _port_defs
          @_port_defs ||= []
        end

        # Class declarations retain the default interface for introspection.
        # Bind parameterized vectors for each instance without changing it.
        def resolved_port_defs(parameters)
          return _port_defs unless _port_defs.any? { |port| port[:aggregate] }

          ports = _port_defs.flat_map do |port|
            # mruby flattens a bare Hash into [key, value] pairs.
            next [port] unless port[:count].is_a?(Symbol)
            next [] unless port[:member].zero?

            count = resolve_class_width(port[:count], parameters)
            unless count.is_a?(Integer) && count.positive?
              raise ArgumentError, "Invalid vector length for #{port[:aggregate]}"
            end

            Array.new(count) { |i| port.merge(name: :"#{port[:aggregate]}_#{i}", member: i) }
          end

          # Repeated scalar declarations are legal. A flattened member must
          # own its pin uniquely, even if a larger vector only now reaches it.
          seen = {}
          ports.each do |port|
            name = port[:name].to_s
            if seen.key?(name) && (seen[name] || port[:aggregate])
              raise ArgumentError, "Conflicting aggregate port #{name} in #{self}"
            end

            seen[name] = port[:aggregate]
          end
          ports
        end

        # An imported scalar pin may be declared more than once. Keep its
        # first binding in both simulation and compiled interfaces.
        def component_port_defs(parameters)
          seen = {}
          resolved_port_defs(parameters).select do |pin|
            key = [pin[:name].to_s, pin[:direction].to_s]
            next false if seen[key]

            seen[key] = true
          end
        end

        def _signal_defs
          @_signal_defs ||= []
        end

        def _parameter_defs
          @_parameter_defs ||= {}
        end

        # Define a component parameter with default value
        # Parameters can be referenced by symbol in width declarations
        # Supports computed defaults via Proc/lambda
        #
        # @param name [Symbol] Parameter name (becomes @name instance variable)
        # @param default [Integer, Proc] Default value or lambda for computed value
        #
        # @example Simple parameter
        #   parameter :width, default: 8
        #
        # @example Computed parameter (evaluated after other params are set)
        #   parameter :width, default: 8
        #   parameter :product_width, default: -> { @width * 2 }
        #
        def parameter(name, default:)
          _parameter_defs[name] = default
        end

        # Resolve a width value at class level using default parameter values
        # For computed (Proc) defaults, evaluates them using other defaults
        def resolve_class_width(width, parameters = {})
          return parameters.fetch(width) if width.is_a?(Symbol) && parameters.key?(width)

          case width
          when Integer
            width
          when Symbol
            val = _parameter_defs[width]
            case val
            when Proc
              resolve_codegen_parameters(parameters).fetch(width)
            when Integer
              val
            else
              1
            end
          else
            1
          end
        end

        # DSL-compatible _ports accessor for behavior module
        def _ports(parameters = {})
          resolved_port_defs(parameters).map do |pd|
            PortDef.new(pd[:name], pd[:direction], resolve_class_width(pd[:width], parameters), pd[:default])
          end
        end

        # DSL-compatible _signals accessor for behavior module
        def _signals(parameters = {})
          _signal_defs.map do |sd|
            SignalDef.new(sd[:name], resolve_class_width(sd[:width], parameters))
          end
        end

        # Evaluate computed pin defaults with the same local binding for
        # standalone Ruby components and elaboration for the native builder.
        def evaluate_port_default(default_value, resolved_params:, resolved_width:)
          return default_value.to_i unless default_value.is_a?(Proc)

          eval_context = Object.new
          resolved_params.each do |key, value|
            eval_context.instance_variable_set(:"@#{key}", value)
          end

          result =
            case default_value.arity
            when 0
              eval_context.instance_exec(&default_value)
            when 1
              eval_context.instance_exec(resolved_width, &default_value)
            else
              eval_context.instance_exec(resolved_width, resolved_params, &default_value)
            end

          result.to_i
        end

        # Class-level input port definition
        # @param name [Symbol] Port name
        # @param width [Integer, Symbol] Bit width (default: 1)
        # @param default [Integer, Proc, nil] Default value for unconnected child inputs
        def input(name, width: 1, default: nil)
          _port_defs << { name: name, direction: :in, width: width, default: default }
        end

        # Class-level output port definition
        # @param name [Symbol] Port name
        # @param width [Integer, Symbol] Bit width (default: 1)
        def output(name, width: 1)
          _port_defs << { name: name, direction: :out, width: width }
        end

        # Define an internal wire (signal)
        # Also handles backwards-compatible connection syntax when called with a Hash
        #
        # @param name [Symbol] Wire name (for signal definition)
        # @param width [Integer, Symbol] Bit width (default: 1, only for signal definition)
        # @param mappings [Hash] Connection mappings (backwards compatible)
        #
        # @example Define internal wire
        #   wire :alu_out, width: 8
        #
        # @example Connection (backwards compatible, prefer 'port' instead)
        #   wire :a => [:alu, :a]
        #
        def wire(name = nil, width: 1, **mappings)
          if name.nil? && !mappings.empty?
            # Backwards compatibility: wire :a => [:alu, :a]
            # Ruby parses :a => [...] as keyword argument, so it ends up in mappings
            port(mappings) if respond_to?(:port)
          elsif name.is_a?(Hash)
            # Explicit hash argument: wire({:a => [:alu, :a]})
            port(name) if respond_to?(:port)
          else
            # New syntax: wire :signal_name, width: 8
            _signal_defs << { name: name, width: width }
          end
        end
      end

      # Instance methods

      # A snapshot of the instance bindings, including computed defaults.
      def parameter_values
        # mruby ignores blocks passed to Hash#to_h and returns the defaults.
        values = {}
        self.class._parameter_defs.each_key do |name|
          values[name] = instance_variable_get(:"@#{name}")
        end
        values
      end

      # Set parameter values from kwargs or use defaults from class definition
      # Handles computed defaults (Procs) by evaluating them after simple params are set
      def setup_parameters(kwargs)
        # First pass: set non-computed parameters
        self.class._parameter_defs.each do |name, default|
          next if default.is_a?(Proc)
          ivar = :"@#{name}"
          value = kwargs.fetch(name, default)
          instance_variable_set(ivar, value)
        end

        # Second pass: evaluate computed parameters
        self.class._parameter_defs.each do |name, default|
          next unless default.is_a?(Proc)
          ivar = :"@#{name}"
          # Use kwarg value if provided, otherwise compute from proc
          value = kwargs.key?(name) ? kwargs[name] : instance_exec(&default)
          instance_variable_set(ivar, value)
        end
      end

      # Resolve a width value - either an Integer or a Symbol referencing a parameter
      def resolve_width(width)
        case width
        when Integer
          width
        when Symbol
          instance_variable_get(:"@#{width}") || 1
        else
          1
        end
      end

      # Create ports from class-level definitions
      def setup_ports_from_class_defs
        self.class.component_port_defs(parameter_values).each do |pd|
          w = resolve_width(pd[:width])
          case pd[:direction]
          when :in
            input(pd[:name], width: w)
          when :out
            output(pd[:name], width: w)
          end
        end
        self.class._signal_defs.each do |sd|
          w = resolve_width(sd[:width])
          signal(sd[:name], width: w)
        end
      end
    end
  end
end
