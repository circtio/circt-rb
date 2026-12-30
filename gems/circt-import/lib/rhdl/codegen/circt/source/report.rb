# frozen_string_literal: true

require 'rhdl/codegen/circt/import_result'

module RHDL
  module Codegen
    module CIRCT
      # A source import is deliberately separate from an executable Design.
      # It contains no lowered module that a code generator could replay.
      module Source
        class Error < StandardError; end

        class Report
          attr_reader :top, :metadata, :diagnostics

          def initialize(top:, metadata:, diagnostics: [], sources: nil, &emit)
            @top = top.to_s
            @metadata = metadata
            @diagnostics = diagnostics
            @sources = sources
            @emit = emit
          end

          def success?
            diagnostics.none? { |entry| entry.severity.to_s == 'error' }
          end

          def sources
            return {} unless success?

            @sources ||= @emit.call
          rescue Error => e
            @diagnostics.concat(self.class.failure(top, metadata.fetch('frontend'), e).diagnostics)
            @sources = {}
          end

          def self.failure(top, frontend, error)
            location = error.message.match(/:(\d+):(\d+):/)
            diagnostic = Diagnostic.new(severity: :error, message: error.message, op: "source.#{frontend}",
                                        line: location && location[1].to_i, column: location && location[2].to_i)
            new(top: top, metadata: { 'frontend' => frontend.to_s, 'top' => top.to_s, 'modules' => {} },
                diagnostics: [diagnostic], sources: {})
          end
        end
      end
    end
  end
end
