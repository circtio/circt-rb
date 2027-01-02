# frozen_string_literal: true

module RHDL
  module Sim
    class Bundle
      # Access a field wire
      def [](field_name)
        wires[field_name]
      end

      # Set a field wire
      def []=(field_name, wire)
        wires[field_name] = wire
      end

      # Get all field wires
      def wires
        @field_wires ||= {}
      end

      # Iterate over fields with their wires
      def each_field
        @bundle_class.fields.each do |field|
          yield field.name, wires[field.name], field_direction(field.name)
        end
      end
    end

    # Bundle instance for simulation - wraps field wires and provides access
    class BundleInstance
      attr_reader :name, :bundle_class, :flipped, :fields

      def initialize(name, bundle_class, component, flipped: false)
        @name = name
        @bundle_class = bundle_class
        @component = component
        @flipped = flipped
        @fields = {}

        # Bind each field to its component port
        setup_field_wires
      end

      # Access a field by name
      def method_missing(method_name, *args, &block)
        if @fields.key?(method_name)
          @fields[method_name]
        else
          super
        end
      end

      def respond_to_missing?(method_name, include_private = false)
        @fields.key?(method_name) || super
      end

      # Get all field wires as a hash
      def to_h
        @fields.dup
      end

      # Get field direction (accounting for flip)
      def field_direction(field_name)
        field = @bundle_class.field_def(field_name)
        return nil unless field
        @flipped ? field.flipped_direction : field.direction
      end

      # Get the wire name prefix
      def prefix
        @name.to_s
      end

      # Bulk connect to another bundle instance
      # Connects fields with matching names
      def connect_to(other_bundle)
        @fields.each do |field_name, wire|
          other_wire = other_bundle.fields[field_name]
          next unless other_wire

          my_dir = field_direction(field_name)
          other_dir = other_bundle.field_direction(field_name)

          # Connect based on direction
          if my_dir == :output && other_dir == :input
            Component.connect(wire, other_wire)
          elsif my_dir == :input && other_dir == :output
            Component.connect(other_wire, wire)
          end
        end
      end

      private

      def setup_field_wires
        # Use the flattened ports and their normal propagation rules. An
        # aggregate input must not sample a pending edge ahead of other pins.
        @bundle_class.fields.each do |field|
          port_name = :"#{@name}_#{field.name}"
          wires = field_direction(field.name) == :input ? @component.inputs : @component.outputs
          @fields[field.name] = wires.fetch(port_name)
        end
      end
    end
  end
end
