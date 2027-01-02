# frozen_string_literal: true

module RHDL
  module Codegen
    module CIRCT
      Diagnostic = Struct.new(:severity, :message, :line, :column, :op, keyword_init: true)

      class ImportResult
        attr_reader :modules, :external_modules, :diagnostics, :module_spans, :op_census, :module_diagnostics

        # Read only verified libraries. A damaged source file produces a
        # diagnostic report, never partial hardware recovered from the text.
        def self.read(text, strict:, top:)
          read_with_design(text, strict: strict, top: top).first
        end

        def self.read_with_design(text, strict:, top:)
          Design.import_mlir(text, strict: strict, top: top)
        rescue ArgumentError => error
          diagnostic = Diagnostic.new(severity: :error, message: error.message, op: 'import.verify')
          [new(modules: [], diagnostics: [diagnostic]), nil]
        end

        # All executable data comes from the verified operation graph. The
        # human-readable report also records offsets in the original input.
        def self.from_design(design)
          from_library(design.mlir, design.definitions) { design.typed_modules }
        end

        def self.from_library(mlir, definitions)
          require_relative 'typed_view'
          counts = Hash.new(0)
          definitions.each_value do |definition|
            counts[definition.kind] += 1
            definition.operations.each { |op| counts[op.name] += 1 }
          end
          spans = report_spans(mlir)
          # A mixed HDL inventory can contain submodules that are not
          # reachable from the simulation top. Raise each definition once.
          selected = (block_given? ? yield : []).to_h { |mod| [mod.name.to_s, mod] }
          externals, internal = definitions.values.partition(&:external?)
          names = internal.map(&:name)
          unless names.all? { |name| selected.key?(name) }
            bytes = NativeCore.call('library-modules', mlir, error: TypedView::Unsupported)
            TypedView.decode(JSON.parse(bytes)).each { |mod| selected[mod.name] ||= mod }
          end
          modules = names.map { |name| selected.fetch(name) }
          # Import reports have always used string parameter keys. Keep the
          # immutable design's native symbol table separate from the report.
          modules = modules.map do |mod|
            mod.parameters.empty? ? mod : mod.with(parameters: mod.parameters.transform_keys(&:to_s))
          end
          new(modules: modules, external_modules: externals.map(&:name), module_spans: spans, op_census: counts)
        rescue TypedView::Unsupported => error
          diagnostic = Diagnostic.new(severity: :error, message: error.message, op: error.operation || 'raise.typed_view')
          new(modules: [], diagnostics: [diagnostic], module_spans: spans, op_census: counts)
        end

        # This optional decoration is used only by CLI reports. A different
        # assembly layout, or absent positions, cannot change a hardware view.
        def self.report_spans(source)
          result = {}
          active = nil
          source.each_line.with_index(1) do |line, index|
            if (match = line.match(/\A(\s*)hw\.module\s+(?:private\s+)?@([\w.$-]+)/))
              active = match
              result[match[2]] = { start_line: index, end_line: nil }
            end
            next unless active
            next unless line.start_with?(active[1] + '}') || (active == match && line.include?('hw.output') && line.include?('}'))

            result[active[2]][:end_line] = index
            active = nil
          end
          result
        end
        private_class_method :report_spans

        def initialize(modules:, external_modules: [], diagnostics: [], module_spans: {}, op_census: {}, module_diagnostics: {})
          @modules = modules
          @external_modules = external_modules
          @diagnostics = diagnostics
          @module_spans = module_spans
          @op_census = op_census
          @module_diagnostics = module_diagnostics
        end

        def success?
          @diagnostics.none? { |d| d.severity.to_s == 'error' }
        end
      end
    end
  end
end
