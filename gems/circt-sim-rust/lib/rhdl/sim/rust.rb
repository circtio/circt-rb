# frozen_string_literal: true

require_relative 'native/ir/simulator'

module RHDL
  module Sim
    class Backends
      class Rust
        CAPABILITIES = %i[signals trace internal_probes].freeze

        def initialize(backend)
          @backend = backend
        end

        def self.optimize(mlir)
          Codegen::CIRCT::NativeCore.call('optimize', mlir).force_encoding(Encoding::UTF_8)
        end

        def build(design, target:, cache: nil, optimize: false, debug: false)
          dir = design.native_model(backend: @backend, target: target, cache: cache,
                                    optimize: optimize, debug: debug)
          Model.load(dir, backend: @backend, target: target)
        end

        def lowering_digest
          -Codegen::CIRCT::NativeCore.call('lowering-digest', '')
        end

        def open(model)
          raise Unsupported, 'A WebAssembly model needs a WASM runtime' unless model.manifest['target'] == RUBY_PLATFORM

          require 'rhdl/sim/native/ir/simulator'
          plan = Native::IR::Plan.load(File.binread(model.path), model_id: model.model_id)
          Native::IR::Simulator.new(plan, backend: @backend)
        end
      end
    end
  end
end
