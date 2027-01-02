# frozen_string_literal: true

module RHDL
  module Codegen
    module CIRCT
      # Attach physical names to the operation objects used by the schematic.
      # The compiler allocated these names while projecting the verified graph.
      class FlatNames
        attr_reader :labels, :children

        def self.build(design)
          new(design.execution_hierarchy, design.top_name, design.physical_names, 0)
        end

        def initialize(hierarchy, name, scopes, index)
          scope = scopes.fetch(index)
          @labels = scope.fetch('labels')
          @children = {}.compare_by_identity
          hierarchy.fetch(name).instances.each_with_index do |op, i|
            child = scope.fetch('children').fetch(i)
            @children[op] = self.class.new(hierarchy, op.attributes.fetch('moduleName'), scopes, child)
          end
        end
      end
    end
  end
end
