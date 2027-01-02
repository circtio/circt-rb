# frozen_string_literal: true

module RHDL
  module Codegen
    module CIRCT
      # Immutable lookup facade over the core's source-map v1 artifact.
      class SourceMap
        VERSION = 1
        EMPTY = [].freeze
        attr_reader :to_h

        def initialize(bytes)
          @to_h = JSON.parse(bytes, freeze: true)
          raise ArgumentError, 'Incompatible source map' unless @to_h.fetch('version') == VERSION

          freeze
        end

        def resolve(signal)
          @to_h.fetch('signals').fetch(signal.to_s, EMPTY).flat_map do |id|
            @to_h.fetch('operations').fetch(id).fetch('origins')
          end.uniq.map do |span|
            Host::Span.new(*Host::Span.members.map { |name| span.fetch(name.to_s) }).freeze
          end
        end
      end
    end
  end
end
