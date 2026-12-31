# frozen_string_literal: true

require_relative 'verifier'
require_relative 'native_core'

module RHDL
  module Codegen
    module CIRCT
      # Use a subprocess for the host API so a distinct LLVM used by a native
      # simulator can never resolve symbols from the compiler, or vice versa.
      module Host
        RUBY_DIR = __dir__.freeze
        # Requiring the DSL in a plain Ruby source checkout is valid even
        # before its sibling compiler is cloned. Packaging and actual builds
        # always enumerate and verify every required source.
        SOURCES = if File.directory?(NativeCore::PREBUILT) || File.directory?(NativeCore::ROOT)
                    NativeCore.sources.freeze
                  else
                    [].freeze
                  end
        DIALECTS = %w[HW Comb Arc Seq SV LLHD Moore FIRRTL CHIRRTL Synth Debug Verif].freeze
        MLIR_DIALECTS = %w[Arith ControlFlow Func SCF].freeze
        PASS_LIBRARIES = %w[CIRCTCAPIConversion MLIRCAPIConversion MLIRCAPITransforms CIRCTCAPIFirtool].freeze
        LIBRARIES = (DIALECTS.map { |d| "CIRCTCAPI#{d}" } +
                     ['MLIRCAPIIR'] + PASS_LIBRARIES +
                     MLIR_DIALECTS.map { |d| "MLIRCAPI#{d}" }).freeze
        HEADERS = (DIALECTS.map { |d| "circt-c/Dialect/#{d}.h" } +
                   %w[mlir-c/IR.h mlir-c/Pass.h mlir-c/BuiltinAttributes.h mlir-c/BuiltinTypes.h mlir-c/Dialect/ControlFlow.h]).freeze

        module_function

        def missing_files(root)
          headers = HEADERS.reject { |h| File.file?(File.join(root, 'include', h)) }
          libs = LIBRARIES.reject { |l| Dir.glob(File.join(root, 'lib', "lib#{l}.{so,dylib}")).any? }
          headers + libs
        end

        def prefix
          File.expand_path('../..', File.realpath(Verifier.require_tool!('circt-opt')))
        end

        def executable(operation = nil)
          root = prefix
          missing = missing_files(root)
          unless missing.empty?
            raise "Incomplete #{Verifier::RELEASE} host at #{root} (#{missing.join(', ')}). Run rake deps:circt."
          end

          program = %w[materialize-initializers lower-scf].include?(operation) ? 'circt-host-import' : 'circt-host'
          File.join(NativeCore.bin_dir, program)
        end

        def run(command, bytecode, *args)
          options = JSON.generate(args.map(&:to_s)).b
          NativeCore.call("host.#{command}", [options.bytesize].pack('V') << options << bytecode.b)
        end

        def materialize_initializers(moore)
          llhd = run('materialize-initializers', moore)
          llhd unless llhd.empty?
        end

        def lower_scf(llhd)
          run('lower-scf', llhd)
        end

        def attach_presets(llhd)
          run('attach-presets', llhd)
        end

        def firrtl_attributes(mlir)
          run('firrtl-attributes', mlir).force_encoding(Encoding::UTF_8)
        end

        def lower_processes(text)
          run('lower-processes', Verifier.compile(text).bytecode).force_encoding(Encoding::UTF_8)
        end

        def normalize_signals(text, wired_or: [])
          input = Verifier.compile(text)
          run('resolve-signals', input.bytecode, *wired_or).force_encoding(Encoding::UTF_8).freeze
        end

        def link_wrapper(bytecode, wrapper)
          run('link-wrapper', bytecode + wrapper.b, bytecode.bytesize.to_s).force_encoding(Encoding::UTF_8).freeze
        end

        # Observe a port or its low bits on the copy used by Arcilator.
        def tap_ports(source, top:, ports:)
          paths = ports.flat_map { |path, width| [path.to_s, Integer(width).to_s] }
          run('tap-ports', source, top.to_s, *paths).force_encoding(Encoding::UTF_8).freeze
        end

        def export_modules(bytecode)
          run('export-modules', bytecode).force_encoding(Encoding::UTF_8).freeze
        end

        def project(bytecode, names = [])
          run('project', bytecode, *names).force_encoding(Encoding::UTF_8).freeze
        end

        def read(bytecode)
          definitions(NativeCore.call('definitions', bytecode))
        end

        Port = Struct.new(:name, :direction, :type, :width)
        Result = Struct.new(:id, :type, :width, :depth, :element_width, :mask_width)
        Span = Struct.new(:file, :name, :line, :column, :end_line, :end_column)
        Operation = Struct.new(:name, :location, :origins, :attributes, :operands, :results, :regions)
        Definition = Struct.new(:kind, :location, :attributes, :ports, :operations) do
          def name
            attributes.fetch('sym_name')
          end

          def external?
            kind != 'hw.module'
          end

          def instances
            operations.select { |op| op.name == 'hw.instance' }
          end

          def children
            instances.map { |op| op.attributes.fetch('moduleName') }
          end
        end

        # Decode only the requested inspection view. Rust owns the binary
        # reader and the interpretation of typed parameters and wide integers.
        def definitions(bytes)
          JSON.parse(bytes, freeze: true).transform_values do |mod|
            ports = mod.fetch('ports').map do |port|
              Port.new(port.fetch('name'), port.fetch('direction').to_sym, port.fetch('type'), port.fetch('width')).freeze
            end
            ops = mod.fetch('operations').map do |op|
              origins = op.fetch('origins').map do |span|
                Span.new(*span.fetch_values('file', 'name', 'line', 'column', 'end_line', 'end_column')).freeze
              end
              results = op.fetch('results').map do |result|
                Result.new(*result.fetch_values('id', 'type', 'width', 'depth', 'element_width', 'mask_width')).freeze
              end
              Operation.new(op.fetch('name'), op.fetch('location'), origins.freeze, attributes(op),
                            op.fetch('operands'), results.freeze, op.fetch('regions')).freeze
            end
            Definition.new(mod.fetch('kind'), mod.fetch('location'), attributes(mod), ports.freeze, ops.freeze).freeze
          end.freeze
        end

        def attributes(node)
          attrs = node.fetch('attributes')
          return attrs unless attrs.values.any?(Hash)

          attrs.transform_values { |v| v.is_a?(Hash) ? v.transform_keys(&:to_sym).freeze : v }.freeze
        end
        private_class_method :attributes
      end
    end
  end
end

require_relative 'source_view'
