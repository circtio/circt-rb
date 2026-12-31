# frozen_string_literal: true

require_relative 'native_builder'

module RHDL
  module Codegen
    module CIRCT
      # Frontend entry points. NativeBuilder constructs the circuit and
      # returns the exact annotated FIRRTL input for inspection and replay.
      module FIRRTL
        VERSION = '5.1.0'
        module_function

        def generate(mod)
          generate_hierarchy([mod], top_name: mod.name)
        end

        def generate_hierarchy(modules, top_name:, sources: nil, roots: {}, latches: [])
          NativeBuilder.generate_hierarchy(modules, top_name: top_name, sources: sources,
                                           roots: roots, latches: latches)
        end
      end
    end
  end
end
