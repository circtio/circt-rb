# frozen_string_literal: true

module RHDL
  module Sim
    # Base class for defining Bundle types (aggregate interface types)
    #
    # Bundles group named fields into reusable interface definitions,
    # similar to Chisel's Bundle or SystemVerilog structs/interfaces.
    #
    # @example Define a simple bundle
    #   class AxiLite < Bundle
    #     field :awaddr, width: 32, direction: :output
    #     field :awvalid, width: 1, direction: :output
    #     field :awready, width: 1, direction: :input
    #     field :wdata, width: 32, direction: :output
    #     field :wvalid, width: 1, direction: :output
    #     field :wready, width: 1, direction: :input
    #   end
    #
    # @example Use bundle as port type
    #   class MyModule < Component
    #     input_bundle :axi, AxiLite
    #     output_bundle :response, ResponseBundle
    #   end
    #
    # @example Flipped bundle (reverse all directions)
    #   class Consumer < Component
    #     input_bundle :port, AxiLite, flipped: true
    #   end
    #
    class Bundle
      class << self
        def inherited(subclass)
          super
          subclass.instance_variable_set(:@_field_defs, _field_defs + subclass._field_defs)
        end

        def _field_defs
          @_field_defs ||= []
        end

        # Define a field in the bundle
        #
        # @param name [Symbol] Field name
        # @param width [Integer] Bit width (default: 1)
        # @param direction [Symbol] :input or :output (default: :output)
        #
        # @example
        #   field :data, width: 8, direction: :output
        #   field :ready, direction: :input  # 1-bit input
        #
        def field(name, width: 1, direction: :output)
          _field_defs << FieldDef.new(name, width, direction)
        end

        # Get all field definitions
        def fields
          _field_defs
        end

        # Calculate total width of all fields
        def total_width
          _field_defs.sum(&:width)
        end

        # Get field names
        def field_names
          _field_defs.map(&:name)
        end

        # Get a specific field definition
        def field_def(name)
          _field_defs.find { |f| f.name == name }
        end

        # Create a flipped version of this bundle (all directions reversed)
        def flipped
          FlippedBundle.new(self)
        end
      end

      # Represents a field definition within a bundle
      FieldDef = Struct.new(:name, :width, :direction) do
        def flipped_direction
          direction == :input ? :output : :input
        end
      end

      attr_reader :name, :bundle_class, :flipped, :prefix

      def initialize(name, bundle_class, flipped: false, prefix: nil)
        @name = name
        @bundle_class = bundle_class
        @flipped = flipped
        @prefix = prefix || name.to_s
      end

      # Get the effective direction for a field (accounting for flipped)
      def field_direction(field_name)
        field = @bundle_class.field_def(field_name)
        return nil unless field
        @flipped ? field.flipped_direction : field.direction
      end

      # Get all fields with their effective directions
      def fields_with_directions
        @bundle_class.fields.map do |field|
          [field.name, field.width, field_direction(field.name)]
        end
      end

      # Generate flattened port names for this bundle instance
      # Returns array of [port_name, width, direction]
      def flattened_ports
        fields_with_directions.map do |name, width, direction|
          ["#{@prefix}_#{name}".to_sym, width, direction]
        end
      end

    end

    # Wrapper for creating flipped bundle types
    class FlippedBundle
      attr_reader :bundle_class

      def initialize(bundle_class)
        @bundle_class = bundle_class
      end

      def fields
        @bundle_class.fields
      end

      def total_width
        @bundle_class.total_width
      end

      def field_names
        @bundle_class.field_names
      end

      def field_def(name)
        @bundle_class.field_def(name)
      end

      # When instantiated, create a flipped Bundle instance
      def new(name, prefix: nil)
        Bundle.new(name, @bundle_class, flipped: true, prefix: prefix)
      end
    end
  end
end
