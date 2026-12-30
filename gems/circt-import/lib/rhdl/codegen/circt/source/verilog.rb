# frozen_string_literal: true

require 'json'
require 'open3'
require_relative 'report'

module RHDL
  module Codegen
    module CIRCT
      module Source
        # CIRCT names the actual specializations and supplies widths, events and
        # source locations. Slang retains the expressions that produced them.
        # Use identical compile options for both readers and require agreement.
        module Verilog
          IDENTIFIER = /\A[a-zA-Z_][a-zA-Z0-9_$]*\z/
          READER = File.expand_path('slang_reader.py', __dir__)
          module_function

          def read(path, top:, include_dirs: [], defines: {}, parameters: {}, source_root: nil, bindings: {})
            raise Error, 'Source import requires a Verilog top module' unless IDENTIFIER.match?(top.to_s)

            options = include_dirs.map { |directory| "-I#{File.expand_path(directory)}" }
            options.concat(assignments('-D', defines))
            options.concat(assignments('-G', parameters))
            tool = Verifier.require_tool!('circt-verilog')
            mlir, errors, result = Open3.capture3(tool, '--ir-moore', '--mlir-print-debuginfo',
                                                 "--top=#{top}", *options, path)
            raise Error, "Moore import failed\n#{errors.strip}" unless result.success?

            bindings.each do |key, value|
              names = key.to_s.split('.', -1)
              unless names.size == 2 && names.all? { |name| IDENTIFIER.match?(name) } && value.is_a?(Integer)
                raise Error, "Expected a Module.port binding to an integer, got #{key.inspect} => #{value.inspect}"
              end
            end
            request = { path: path, bindings: bindings, top: top, options: options, root: File.realpath(source_root || File.dirname(path)),
                        modules: Host.inspect_source_modules(mlir) }
            unit = extract(request)
            Report.new(top: top, metadata: unit.fetch('metadata')) do
              require 'rhdl/codegen/circt/raise/verilog'
              Raise::Verilog.emit(unit.fetch('modules'))
            end
          end

          def assignments(flag, values)
            values.map do |key, value|
              raise Error, "Invalid Verilog identifier #{key.inspect}" unless IDENTIFIER.match?(key.to_s)
              if flag == '-G' && !/\A-?\d+\z/.match?(value.to_s)
                raise Error, "Expected an integer override for #{key}"
              end

              "#{flag}#{key}=#{value}"
            end
          end

          def extract(request)
            python = ENV.fetch('CIRCT_SLANG_PYTHON', 'python3')
            out, err, result = Open3.capture3(python, '-B', READER, stdin_data: JSON.generate(request))
            raise Error, "Slang source import failed\n#{err.strip}" unless result.success?

            JSON.parse(out)
          rescue Errno::ENOENT
            raise Error, "Could not run #{python}. Set CIRCT_SLANG_PYTHON to Python with pyslang==10.0.0"
          end
        end
      end
    end
  end
end
