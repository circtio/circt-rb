# frozen_string_literal: true

require 'rhdl/codegen/circt/typed_view'
require 'rhdl/codegen/circt/design'

module RHDL
  module Codegen
    module Netlist
      # Convert the compiler's Synth view to Ruby netlist cell objects.
      class Synthesis < CIRCT::TypedView
        AndInverter = Struct.new(:inputs, :inverted, :width)

        def self.lower(design)
          decode([design.executable!.synthesized]).first
        end

        private

        def expression(kind, fields)
          return super unless kind == 'and_inverter'

          width, inputs, inverted = fields
          AndInverter.new(inputs.map { |id| @exprs.fetch(id) }, inverted, width)
        end
      end
    end
  end
end
