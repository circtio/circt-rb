# frozen_string_literal: true

module RHDL
  module Codegen
    module CIRCT
      # Compatibility entry point for callers holding a Ruby node package.
      # The verified HW definitions own hierarchy and port ordering.
      module Flatten
        module_function

        def to_flat_module(nodes_or_package, top:, prefix: '')
          Design.from_nodes(nodes_or_package, top: top).flat(prefix: prefix)
        end
      end
    end
  end
end
