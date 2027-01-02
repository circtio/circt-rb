# frozen_string_literal: true

require_relative 'native_core'

module RHDL
  module Codegen
    module CIRCT
      module Host
        module_function

        # The host verifies the pre-lowering tree. SSA identities are scoped
        # to this inspection. No Ruby decoding of compiler records is needed.
        def inspect_source(mlir)
          source_keys(NativeCore.request('import.inspect_source', mlir: [mlir].pack('m0')))
        end

        # The worker filters out expressions before crossing the process boundary.
        def inspect_source_modules(mlir)
          index = NativeCore.request('import.inspect_source_modules', mlir: [mlir].pack('m0'))
          index.transform_values { |mod| source_keys(mod) }
        end

        def source_modules(root)
          NativeCore.request('raise.source_modules', root: root).transform_values { |mod| source_keys(mod) }
        end

        def source_operations(root, &block)
          return enum_for(__method__, root) unless block

          yield root
          root.fetch(:regions).each do |region|
            region.fetch(:blocks).each do |body|
              body.fetch(:operations).each { |child| source_operations(child, &block) }
            end
          end
          root
        end

        # Preserve string-keyed attribute dictionaries and symbolize only
        # schema fields, including type kinds but excluding procedure names.
        def source_keys(value)
          case value
          when Array then value.map! { |entry| source_keys(entry) }.freeze
          when Hash
            value.transform_keys!(&:to_sym)
            value.each_key { |key| value[key] = source_keys(value[key]) unless key == :attributes }
            value[:attributes]&.freeze
            value[:kind] = value[:kind].to_sym if value.key?(:type) && value.key?(:kind)
            value
          else value
          end
        end
        private_class_method :source_keys
      end
    end
  end
end
