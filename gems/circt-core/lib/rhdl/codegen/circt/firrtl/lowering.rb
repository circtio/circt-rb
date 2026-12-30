# frozen_string_literal: true

require 'open3'
require_relative '../verifier'
require_relative 'attributes'

module RHDL
  module Codegen
    module CIRCT
      module FIRRTL
        # The original FIRRTL stays on the design. Only its execution copy is
        # stripped of auxiliary emission files and object-model metadata.
        module Lowering
          FLAGS = %w[--format=fir --ir-hw --mlir-print-debuginfo --mlir-disable-threading
                     --no-dedup --preserve-values=named --preserve-aggregate=1d-vec].freeze
          PROJECTION = %w[--strip-om --strip-emit --symbol-dce --mlir-print-debuginfo --mlir-disable-threading].freeze
          # The default compiler checks for combinational cycles. A deliberate
          # level-sensitive hold has a feedback edge, so lower it with the
          # pinned FIRRTL passes and validate each hold in TypedView instead.
          # Keep this selection explicit, never retry a rejected circuit.
          LATCH_PIPELINE = [
            'builtin.module(firrtl.circuit(',
            'firrtl.module(cse,firrtl-passive-wires,firrtl-drop-names{preserve-values=named},firrtl-lower-chirrtl),',
            'firrtl-infer-widths,firrtl-infer-resets,firrtl-drop-const,firrtl-lower-types{preserve-aggregate=1d-vec},',
            'firrtl.module(firrtl-expand-whens,firrtl-sfc-compat,canonicalize,firrtl-eliminate-wires,canonicalize,',
            'firrtl-merge-connections{aggressive-merging=true},firrtl-vectorization,canonicalize)),',
            'lower-firrtl-to-hw,canonicalize,cse,strip-om,strip-emit,symbol-dce)'
          ].join.freeze
          module_function

          def lower(text, allow_latches: false)
            raise ArgumentError, 'Expected FIRRTL source text' unless text.is_a?(String)

            Verifier.require_tool!('circt-opt')
            if allow_latches
              fir = run('firtool', %w[--format=fir --parse-only --mlir-print-debuginfo --mlir-disable-threading], text)
              hw = run('circt-opt', ["--pass-pipeline=#{LATCH_PIPELINE}", '--mlir-print-debuginfo',
                                     '--mlir-disable-threading'], fir)
            else
              hw = run('firtool', FLAGS, text)
              hw = run('circt-opt', PROJECTION, hw)
            end
            Attributes.apply(hw)
          end

          # Check local holds first. Only inline a separate copy for the
          # exact SSA checker if there may be feedback across instances.
          def validate_latches!(design)
            design.typed_modules
            return if design.hierarchy.one?

            require_relative 'feedback'
            return if Feedback.independent?(design.execution_hierarchy)

            flags = ['--hw-flatten-modules=hw-inline-all hw-inline-public hw-inline-with-state',
                     '--mlir-print-debuginfo', '--mlir-disable-threading']
            flat = Design.from_mlir(run('circt-opt', flags, design.bytecode), top: design.top_name)
            raise FrontendError, 'Cannot validate feedback across unbound modules' unless flat.hierarchy.one?

            flat.typed_modules
          end

          def run(tool, flags, text)
            path = Verifier.require_tool!(tool)
            out, err, status = Open3.capture3(path, *flags, '-o', '-', '-', stdin_data: text, binmode: true)
            unless status.success? && !out.empty?
              raise FrontendError, "#{tool} FIRRTL lowering failed (#{Verifier::RELEASE}, #{status})\n#{err}"
            end

            out.force_encoding(Encoding::UTF_8)
          end
          private_class_method :run
        end
      end
    end
  end
end
