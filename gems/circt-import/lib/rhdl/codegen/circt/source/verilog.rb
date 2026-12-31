# frozen_string_literal: true

require 'rhdl/codegen/circt/host'
require_relative 'report'

module RHDL
  module Codegen
    module CIRCT
      module Source
        module Verilog
          module_function

          def read(path, top:, include_dirs: [], defines: {}, parameters: {}, source_root: nil, bindings: {})
            unit = NativeCore.request('import.verilog',
                                      path: path, top: top.to_s, include_dirs: include_dirs,
                                      defines: defines, parameters: parameters,
                                      source_root: source_root, bindings: bindings)
            Report.new(top: unit.fetch('top'), metadata: unit.fetch('metadata')) do
              require 'rhdl/codegen/circt/raise/verilog'
              Raise::Verilog.emit(unit.fetch('modules'))
            end
          rescue ArgumentError, RuntimeError => e
            raise Error, e.message
          end
        end
      end
    end
  end
end
