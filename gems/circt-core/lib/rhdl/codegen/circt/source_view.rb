# frozen_string_literal: true

module RHDL
  module Codegen
    module CIRCT
      module Host
        module_function

        # This is the verified, pre-lowering operation tree. Value and block
        # identities are meaningful only within a single inspection.
        def inspect_source(mlir)
          SourceReader.new(run('inspect-source', mlir)).source
        end

        def source_operations(root)
          return enum_for(__method__, root) unless block_given?

          walk_source(root, 0) { |op, _| yield op }
        end

        def source_modules(root)
          summary = SourceModules.new
          walk_source(root, 0) do |op, depth|
            summary.visit(op[:name], depth, op[:origins], op[:attributes], op[:ports])
          end
          summary.modules
        end

        # The host filters out expressions before crossing the process boundary.
        def inspect_source_modules(mlir)
          SourceReader.new(run('inspect-source-modules', mlir)).summary
        end

        def walk_source(op, depth, &block)
          yield op, depth
          op.fetch(:regions).each do |region|
            region.fetch(:blocks).each do |body|
              body.fetch(:operations).each { |child| walk_source(child, depth + 1, &block) }
            end
          end
          op
        end
        private_class_method :walk_source

        class SourceReader < Reader
          def source
            read_record('CIRCT-SOURCE-1') { operation }
          end

          def summary
            read_record('CIRCT-SOURCE-MODULES-1') do
              summary = SourceModules.new
              until (name = string).empty?
                summary.visit(name, uint, origins, source_attributes, ports)
              end
              summary.modules
            end
          end

          private

          def read_record(header)
            raise ArgumentError, 'Incompatible CIRCT source host' unless string == header

            result = yield
            raise ArgumentError, 'Trailing CIRCT source data' unless @offset == @data.bytesize

            result
          end

          def origins
            list do
              { file: string, name: string, line: uint, column: uint, end_line: uint, end_column: uint }.freeze
            end
          end

          def source_attributes
            list { [string, source_attribute] }.to_h.freeze
          end

          def source_attribute
            case uint
            when 0 then string
            when 1 then list { source_attribute }
            when 2 then source_attributes
            when 3
              signed, width = uint == 1, uint
              words = list { uint | (uint << 32) }
              bits = words.reverse_each.reduce(0) { |n, word| (n << 64) | word }
              signed && bits[width - 1] == 1 ? bits - (1 << width) : bits
            when 4
              list do
                value = uint
                value >= 0x80000000 ? value - 0x100000000 : value
              end
            else raise ArgumentError, 'Unknown CIRCT source attribute encoding'
            end
          end

          def source_type
            spelling, kind, width = string, string.to_sym, uint - 1
            info = { type: spelling, kind: kind, width: width.negative? ? nil : width }
            case kind
            when :bundle
              info[:fields] = list { { name: string, flip: uint == 1, type_info: source_type }.freeze }
            when :vector
              info[:count] = uint
              info[:element] = source_type
            when :moore
              info.merge!(moore_shape(spelling.delete_prefix('!moore.')))
            end
            info.freeze
          end

          # The pinned Moore C API provides constructors but no bit-width or
          # element getters. Interpret only these canonical, fixed-width type
          # spellings, leaving other types at unknown width.
          def moore_shape(type)
            case type
            when /\Aref<(.+)>\z/
              moore_shape(Regexp.last_match(1))
            when /\A([il])(\d+)\z/
              { width: Integer(Regexp.last_match(2)), four_state: Regexp.last_match(1) == 'l' }
            when /\A(u?array)<(\d+) x (.+)>\z/
              shape, length, element = Regexp.last_match.captures
              child = moore_shape(element)
              return {} unless child[:width]

              { width: Integer(length) * child[:width], count: Integer(length), packed: shape == 'array',
                four_state: child[:four_state], element: child.merge(type: "!moore.#{element}", kind: :moore).freeze }
            else {}
            end
          end

          def typed
            info = source_type
            { type: info.fetch(:type), width: info.fetch(:width), type_info: info }
          end

          def ports
            list do
              name, direction = string, string
              data = typed
              direction = 'inout' if direction == 'in' && data[:type].start_with?('!moore.ref<')
              data.merge(name: name, direction: direction).freeze
            end
          end

          def operation
            name, label, spans = string, string, origins
            attributes, pins = source_attributes, ports
            operands = list { uint }
            results = list do
              id = uint
              typed.merge(id: id, location: label, origins: spans).freeze
            end
            successors = list { uint }
            regions = list { { blocks: list { block } }.freeze }
            { name: name, location: label, origins: spans, attributes: attributes, ports: pins, operands: operands,
              results: results, successors: successors, regions: regions }.freeze
          end

          def block
            id = uint
            args = list do
              index = uint
              typed.merge(id: index, location: string, origins: origins).freeze
            end
            { id: id, arguments: args, operations: list { operation } }.freeze
          end
        end

        class SourceModules
          # CIRCT Moore ProcedureKind and Edge in the pinned dialect.
          PROCEDURES = %w[initial final always always_comb always_latch always_ff].freeze
          EDGES = %w[any_change posedge negedge both_edges].freeze
          attr_reader :modules

          def initialize
            @modules = {}
          end

          def visit(name, depth, origins, attrs, ports)
            @mod = nil if @mod && depth <= @module_depth
            @process = nil if @process && depth <= @process_depth
            if %w[moore.module firrtl.module firrtl.extmodule].include?(name)
              key = attrs.fetch('sym_name')
              raise ArgumentError, "Duplicate source module #{key}" if @modules.key?(key)

              @module_depth = depth
              @mod = @modules[key] = { ports: ports, origins: origins, instances: [], processes: [], writes: [] }
              return
            end
            return unless @mod

            case name
            when 'moore.instance', 'firrtl.instance'
              @mod[:instances] << { name: attrs['instanceName'] || attrs.fetch('name'),
                                    module: attrs.fetch('moduleName'), origins: origins }
            when 'moore.procedure'
              @process_depth = depth
              @process = { kind: PROCEDURES.fetch(attrs.fetch('kind')), events: [], writes: [], origins: origins }
              @mod[:processes] << @process
            when 'moore.detect_event'
              @process[:events] << { edge: EDGES.fetch(attrs.fetch('edge')), origins: origins } if @process
            when 'moore.assign', 'moore.blocking_assign', 'moore.nonblocking_assign',
                 'firrtl.connect', 'firrtl.matchingconnect'
              (@process || @mod)[:writes] << { kind: name.split('.').last, origins: origins }
            end
          end
        end
        private_constant :SourceReader, :SourceModules
      end
    end
  end
end
