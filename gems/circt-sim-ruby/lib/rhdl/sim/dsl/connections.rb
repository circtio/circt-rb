# frozen_string_literal: true

module RHDL
  module DSL
    module Ports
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

    module Structure
      # Automatically instantiate and wire sub-components from structure DSL
      def setup_structure_instances
        return if self.class._instance_defs.empty?

        parent_params = parameter_values
        # Instantiate all sub-components
        self.class._instance_defs.each do |inst_def|
          component_class = inst_def[:component_class]
          inst_name = inst_def[:name]
          params = self.class.resolve_child_parameters(inst_def, parent_params)

          # Create the sub-component instance
          component = component_class.new("#{@name}.#{inst_name}", **params)
          apply_input_defaults(component, inst_def[:connections])
          @subcomponents[inst_name] = component

          # Make it accessible as an instance variable for convenience
          instance_variable_set(:"@#{inst_name}", component)
        end

        # Wire connections based on _connection_defs
        self.class._connection_defs.each do |conn_def|
          source = conn_def[:source]
          dest = conn_def[:dest]
          wire_connection(source, dest)
        end

        # Build local dependency graph for optimized propagation
        setup_local_dependency_graph
      end

      # A missing child connection uses that child's specialized default.
      # An explicitly wired zero still takes precedence. External inputs
      # remain under the control of the caller.
      def apply_input_defaults(component, bindings)
        klass = component.class
        return unless klass._port_defs.any? { |pin| !pin[:default].nil? }

        parameters = component.parameter_values
        klass.component_port_defs(parameters).each do |port|
          next if port[:default].nil? || port[:direction] != :in || bindings.key?(port[:name])

          pin = component.inputs.fetch(port[:name])
          value = klass.evaluate_port_default(port[:default], resolved_params: parameters, resolved_width: pin.width)
          pin.set(value)
        end
      end
      private :apply_input_defaults

      # Wire a connection between source and destination
      # Handles fan-out where dest can be an array of destinations
      def wire_connection(source, dest)
        source_wire = resolve_wire(source)
        return unless source_wire

        # Check if dest is a fan-out (array of arrays)
        # e.g., [[:registers, :clk], [:pc, :clk], ...]
        if dest.is_a?(Array) && dest.first.is_a?(Array)
          # Fan-out: connect source to each destination
          dest.each do |single_dest|
            dest_wire = resolve_wire(single_dest)
            self.class.connect(source_wire, dest_wire) if dest_wire
          end
        else
          # Single destination
          dest_wire = resolve_wire(dest)
          self.class.connect(source_wire, dest_wire) if dest_wire
        end
      end

      # Resolve a wire reference to an actual Wire object
      def resolve_wire(ref)
        if ref.is_a?(Symbol)
          # Reference to this component's port or signal
          @inputs[ref] || @outputs[ref] || @internal_signals[ref]
        elsif ref.is_a?(Array) && ref.length == 2
          # Reference to sub-component port: [:inst_name, :port_name]
          inst_name, port_name = ref
          component = @subcomponents[inst_name]
          return nil unless component

          component.inputs[port_name] || component.outputs[port_name]
        end
      end
    end

    module Bundle
      # Setup Bundle instances from class-level definitions
      def setup_bundles_from_class_defs
        @bundles = {}

        self.class._bundle_defs.each do |bd|
          bundle_inst = RHDL::Sim::BundleInstance.new(
            bd[:name],
            bd[:bundle_class],
            self,
            flipped: bd[:flipped]
          )

          @bundles[bd[:name]] = bundle_inst
          # Behavior looks up the aggregate in @bundles. Keep parameter bindings intact.
          instance_variable_set(:"@#{bd[:name]}", bundle_inst) unless self.class._parameter_defs.key?(bd[:name])
        end
      end
    end

    module Vec
      # Setup Vec instances from class-level definitions
      def setup_vecs_from_class_defs
        @vecs = {}

        self.class._vec_defs.each do |vd|
          count = resolve_width(vd[:count])
          width = resolve_width(vd[:width])
          direction = vd[:direction]

          vec_inst = RHDL::Sim::VecInstance.new(
            vd[:name],
            count: count,
            width: width,
            component: self,
            direction: direction
          )

          @vecs[vd[:name]] = vec_inst
          # Behavior looks up the aggregate in @vecs. Keep parameter bindings intact.
          instance_variable_set(:"@#{vd[:name]}", vec_inst) unless self.class._parameter_defs.key?(vd[:name])
        end
      end
    end
  end
end
