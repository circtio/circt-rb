# frozen_string_literal: true

require_relative 'design'
require_relative 'tooling'

module RHDL
  module Codegen
    module CIRCT
      # An external emitter need only return a String containing HW MLIR or
      # bytecode. For richer provenance return an Emission with the same data.
      class Compiler
        Emission = Struct.new(:mlir, :top, :files, :provenance, :hints, keyword_init: true)

        def initialize
          @emitters = {}
          register(:ruby) do |component, top:, fresh: false, **options|
            if component.is_a?(Class)
              unless defined?(::CIRCT::Component) && component < ::CIRCT::Component
                raise FrontendError, 'Expected a Ruby component derived from CIRCT::Component'
              end
              component.to_circt_design(top_name: top, fresh: fresh, **options)
            else
              raise FrontendError, 'An elaborated instance has fixed parameters' unless options.empty?

              if defined?(::CIRCT::Typed::Definition) && component.is_a?(::CIRCT::Typed::Definition)
                Design.from_definition(component, top_name: top, fresh: fresh)
              else
                Design.compile_instance(component, top_name: top, fresh: fresh)
              end
            end
          end
          register(:firrtl) do |text, top:, allow_latches: false|
            Design.from_firrtl(text, top: top, allow_latches: allow_latches)
          end
          register(:mlir) do |mlir, top:, files: [], provenance: nil, hints: nil|
            Emission.new(mlir: mlir, top: top, files: files, provenance: provenance, hints: hints)
          end
          %i[verilog systemverilog].each { |name| register(name, &method(:verilog)) }
          %i[vhdl mixed].each { |name| register(name, &method(:mixed)) }
        end

        def register(name, &emitter)
          raise ArgumentError, 'A frontend requires an emitter block' unless emitter
          raise ArgumentError, "Frontend already registered #{name}" if @emitters.key?(name.to_sym)

          @emitters[name.to_sym] = emitter
          self
        end

        def compile(input, frontend:, top: nil, **options)
          emitter = @emitters.fetch(frontend.to_sym) { raise FrontendError, "Unknown frontend #{frontend}" }
          result = emitter.call(input, top: top, **options)
          if result.is_a?(Design)
            unless top.to_s.empty? || result.top_name == top.to_s
              raise FrontendError, "#{frontend} returned top #{result.top_name}, requested #{top}"
            end
            return result
          end

          result = Emission.new(mlir: result) if result.is_a?(String)
          unless result.is_a?(Emission) && result.mlir.is_a?(String)
            raise FrontendError, "Expected MLIR text or bytecode from #{frontend}"
          end
          Design.from_mlir(result.mlir, top: top || result.top, emission: result)
        end

        # CLI import and direct execution must observe the same CIRCT
        # operations, including GHDL's conditional and multi-driver overlays.
        # Resolve remaining zero-delay signals by SSA identity on the host.
        def self.normalize(path, wired_or: [], stub_modules: [])
          NativeCore.request('rtl.normalize', path: path.to_s, wired_or: Array(wired_or).map(&:to_s),
                            stub_modules: Array(stub_modules))
        end

        private

        def verilog(path, top:, **options)
          compile_rtl('import.compile_verilog', path, top, **options)
        end

        def mixed(path, top:, **options)
          unless defined?(MixedSources)
            raise FrontendError, "VHDL and mixed-source compilation require the circt-import gem and require 'circt/import'"
          end

          compile_rtl('import.compile_mixed', path, top, **options)
        end

        def compile_rtl(operation, path, top, out_dir: nil, tool_args: [], wired_or: [])
          result = NativeCore.request(operation, path: path.to_s, top: top&.to_s, out_dir: out_dir&.to_s,
                                      tool_args: tool_args.map(&:to_s), wired_or: wired_or.map(&:to_s))
          Emission.new(mlir: result.fetch('mlir'), top: result['top'], files: result.fetch('files'),
                       provenance: result.fetch('provenance'))
        rescue ArgumentError => e
          raise FrontendError, e.message
        end
      end
    end
  end
end
