# frozen_string_literal: true

module RHDL
  module Sim
    module Native
      # Model compilation and cache validation belong to the native core.
      # Opening a stored model requires only the selected simulator runtime.
      class RTLBuilder
        def initialize(backend)
          @backend = backend
        end

        def build(unit, target:, cache: nil, debug: false)
          dir = unit.native_model(backend: @backend, target: target, cache: cache, debug: debug)
          Model.load(dir, backend: @backend, target: target)
        rescue ArgumentError => e
          raise unless e.message.start_with?('Unsupported RTL: ')

          raise Unsupported, e.message.delete_prefix('Unsupported RTL: ')
        end

        def open(model)
          runtime = if @backend == :verilator
                      require 'rhdl/sim/native/verilog/verilator/runtime'
                      Verilog::Verilator::Runtime
                    else
                      require 'rhdl/sim/native/mlir/arcilator/runtime'
                      MLIR::Arcilator::Runtime
                    end
          widths = model.manifest.fetch('ports').to_h { |p| [p.fetch('name'), p.fetch('width')] }
          runtime.open(lib_path: model.path, signal_widths_by_name: widths)
        end
      end
    end
  end
end
