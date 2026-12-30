# frozen_string_literal: true

require 'digest/sha2'
require 'open3'
require 'rhdl/codegen/circt/host'
require_relative 'report'
require_relative 'firrtl/component'

module RHDL
  module Codegen
    module CIRCT
      module Source
        # Read elaborated FIRRTL, not the HW or Verilog obtained by compiling
        # it. Leave names, aggregate types, registers and when regions intact.
        module FIRRTL
          PASSES = 'builtin.module(firrtl.circuit(firrtl.module(firrtl-lower-chirrtl),' \
                   'firrtl-infer-widths,firrtl-infer-resets))'

          module_function

          def read(text, top: nil, path: nil, parameters: {}, **options)
            raise ArgumentError, 'Elaborated FIRRTL has a fixed configuration' unless parameters.empty?
            raise ArgumentError, "Unsupported FIRRTL options: #{options.keys.join(', ')}" unless options.empty?

            parsed = translate('firtool', text, '--format=fir', '--parse-only')
            typed = translate('circt-opt', parsed, "--pass-pipeline=#{PASSES}")
            root = Host.inspect_source(typed)
            circuit = body(root).fetch(0)
            raise ArgumentError, 'Expected a FIRRTL circuit' unless circuit[:name] == 'firrtl.circuit'

            top = circuit[:attributes].fetch('name') if top.to_s.empty?
            metadata = {
              'frontend' => 'firrtl', 'top' => top.to_s, 'modules' => {},
              'input_sha256' => Digest::SHA256.hexdigest(text), 'compiler' => Verifier::RELEASE
            }
            modules = body(circuit).to_h do |op|
              unless op[:name] == 'firrtl.module'
                raise ArgumentError, "Unsupported circuit declaration #{op[:name]}"
              end

              [op[:attributes].fetch('sym_name'), op]
            end
            raise ArgumentError, "Missing FIRRTL top #{top}" unless modules.key?(top.to_s)

            names = modules.keys.to_h { |name| [name, class_name(name)] }
            raise ArgumentError, 'FIRRTL modules collide as Ruby class names' if names.values.uniq.size != names.size

            sources = modules.to_h do |name, op|
              component = Component.new(name, op, names, path)
              source = component.generate
              metadata['modules'][name] = component.metadata
              [name, source]
            end
            Report.new(top: top, sources: sources, metadata: metadata)
          rescue ArgumentError, RuntimeError, KeyError, IndexError => e
            Report.failure(top, :firrtl, e)
          end

          def body(op)
            op.fetch(:regions).fetch(0).fetch(:blocks).fetch(0).fetch(:operations)
          end

          def translate(tool, input, *args)
            bin = Verifier.require_tool!(tool)
            output, error, status = Open3.capture3(bin, *args, '--mlir-print-debuginfo', '-', stdin_data: input)
            raise ArgumentError, "#{tool} FIRRTL import failed\n#{error}" unless status.success?

            output
          end
          private_class_method :translate

          # ComponentTree and Raise both resolve module constants this way.
          def class_name(name)
            tokens = name.gsub(/([A-Z]+)([A-Z][a-z])/, '\1_\2')
                         .gsub(/([a-z\d])([A-Z])/, '\1_\2').split(/[^a-zA-Z0-9]+/)
            value = tokens.map(&:capitalize).join
            raise ArgumentError, "Unsupported FIRRTL module name #{name.inspect}" if value.empty?

            value.match?(/\A\d/) ? "M#{value}" : value
          end
        end
      end
    end
  end
end
