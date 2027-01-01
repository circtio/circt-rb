# frozen_string_literal: true

require 'open3'
require 'shellwords'
require 'fileutils'
require 'tmpdir'
require_relative 'arcilator_presets'
require_relative 'host'
require_relative 'verifier'

module RHDL
  module Codegen
    module CIRCT
      # Only the compatibility reader needs the Ruby LLHD/MLIR formatter.
      autoload :MLIR, File.expand_path('mlir', __dir__)
      autoload :ImportCleanup, File.expand_path('import_cleanup', __dir__)

      module Tooling
        module_function

        DEFAULT_VERILOG_IMPORT_TOOL = 'circt-verilog'
        DEFAULT_VERILOG_EXPORT_TOOL = 'firtool'
        # Icarus cannot elaborate the optimized SystemVerilog assignment
        # patterns. Initialize registers in a block to avoid sampling a wire
        # before its continuous assignment has run at time zero.
        ICARUS_EXPORT_ARGS = [
          '--disable-opt',
          '--hw-pass-plugin=lower-seq-to-sv{emit-preset-as-inline-init=false}'
        ].freeze
        DEFAULT_FIRTOOL_LOWERING_OPTIONS = 'disallowMuxInlining,disallowPortDeclSharing,disallowLocalVariables,locationInfoStyle=none,omitVersionComment'
        DEFAULT_VHDL_IMPORT_TOOL = 'ghdl'
        DEFAULT_ARC_FLATTEN_PIPELINE = 'builtin.module(hw-flatten-modules{hw-inline-public hw-inline-with-state})'
        DEFAULT_ARC_CLEANUP_PASSES = ['--canonicalize', '--cse'].freeze
        DEFAULT_ARC_PREP_INCLUDE_STEPS = %i[strip_dbg normalize_core flatten canonicalize to_arc].freeze
        DEFAULT_ARCILATOR_SPLIT_FUNCS_THRESHOLD = 100
        # The source gem and prebuilt packages supply distinct compiler
        # manifests. Both paths are relative to the installed SDK.
        ARC_SOURCES = (Host::SOURCES + %w[tooling.rb arcilator_presets.rb host.rb native_core.rb
                                          native_sources.rb verifier.rb compiler.rb].map { |name| File.join(__dir__, name) }).uniq.freeze
        DEFAULT_ARC_INPUT_SYNTAX_CLEANUP_PASSES = [
          '--llhd-sig2reg',
          '--canonicalize',
          '--llhd-lower-processes',
          '--llhd-wrap-procedural-ops',
          '--llhd-inline-calls',
          '--llhd-hoist-signals',
          '--llhd-remove-control-flow',
          '--llhd-mem2reg',
          '--llhd-deseq',
          '--llhd-sig2reg',
          '--canonicalize'
        ].freeze
        VALID_ARC_INPUT_CLEANUP_MODES = %i[semantic llhd_only syntax_only].freeze
        VALID_ARC_PREP_INCLUDE_STEPS = (DEFAULT_ARC_PREP_INCLUDE_STEPS + [:cannonicalize]).freeze

        def circt_verilog_import_args(extra_args: [])
          NativeCore.request('import.verilog_args', extra_args: Array(extra_args)).fetch('args')
        end

        def circt_verilog_import_command(verilog_path:, tool: DEFAULT_VERILOG_IMPORT_TOOL, extra_args: [])
          [tool] + circt_verilog_import_args(extra_args: extra_args) + [verilog_path.to_s]
        end

        def circt_verilog_import_command_string(verilog_path:, tool: DEFAULT_VERILOG_IMPORT_TOOL, extra_args: [])
          shell_join(circt_verilog_import_command(verilog_path: verilog_path, tool: tool, extra_args: extra_args))
        end

        def arcilator_command(mlir_path:, state_file:, out_path:, extra_args: [])
          NativeCore.request('rtl.arcilator-command', mlir_path: mlir_path.to_s, state_file: state_file.to_s,
                                                      out_path: out_path.to_s, extra_args: Array(extra_args).map(&:to_s))
        end

        def arcilator_command!(**args)
          Verifier.require_tool!('arcilator')
          arcilator_command(**args)
        end

        def arcilator_command_string(mlir_path:, state_file:, out_path:, extra_args: [])
          shell_join(arcilator_command(mlir_path: mlir_path, state_file: state_file, out_path: out_path, extra_args: extra_args))
        end

        def verilog_to_circt_mlir(verilog_path:, out_path:, tool: DEFAULT_VERILOG_IMPORT_TOOL, extra_args: [])
          NativeCore.request('import.verilog_mlir', verilog_path: verilog_path, out_path: out_path, tool: tool,
                                                   extra_args: Array(extra_args)).transform_keys(&:to_sym)
        end

        def prepare_arc_mlir_from_verilog(verilog_path:, work_dir:, tool: DEFAULT_VERILOG_IMPORT_TOOL, stub_modules: [],
                                          cleanup_mode: :semantic)
          FileUtils.mkdir_p(work_dir)

          core_path = stage_artifact_path(work_dir: work_dir, base_name: 'import', step: 1, suffix: 'core.mlir')
          import = verilog_to_circt_mlir(verilog_path: verilog_path, out_path: core_path, tool: tool)
          return prepare_arc_failure(import: import, work_dir: work_dir) unless import[:success]

          prepare_arc_mlir_from_circt_mlir(
            mlir_path: core_path,
            work_dir: work_dir,
            base_name: 'import',
            stub_modules: stub_modules,
            cleanup_mode: cleanup_mode,
            stage_index_offset: 1
          ).merge(import: import, core_mlir_path: core_path)
        end

        def prepare_arc_mlir_from_circt_mlir(mlir_path:, work_dir:, base_name: 'import', top: nil, strict: false,
                                             extern_modules: [], stub_modules: [], cleanup_mode: :semantic,
                                             stage_index_offset: 0, include: DEFAULT_ARC_PREP_INCLUDE_STEPS)
          native_arc_report('rtl.prepare-arc', mlir_path: mlir_path, work_dir: work_dir, base_name: base_name, top: top,
                                              strict: strict, extern_modules: extern_modules, stub_modules: stub_modules,
                                              cleanup_mode: cleanup_mode, stage_index_offset: stage_index_offset,
                                              include: Array(include))
        end

        def prepare_arcilator_input_from_circt_mlir(mlir_path:, work_dir:, base_name: 'import', top: nil, strict: false,
                                                    extern_modules: [], stub_modules: [], cleanup_mode: :semantic, stage_index_offset: 0)
          native_arc_report('rtl.prepare-arcilator', mlir_path: mlir_path, work_dir: work_dir, base_name: base_name,
                                                     top: top, strict: strict, extern_modules: extern_modules,
                                                     stub_modules: stub_modules, cleanup_mode: cleanup_mode,
                                                     stage_index_offset: stage_index_offset)
        end

        def native_arc_report(operation, **options)
          options[:stub_modules] = Array(options[:stub_modules]).compact
          options[:extern_modules] = Array(options[:extern_modules]).map(&:to_s)
          report = NativeCore.call(operation, JSON.generate(options, max_nesting: false))
          result = JSON.parse(report, symbolize_names: true, max_nesting: false)
          result[:include_steps] = result.fetch(:include_steps).map(&:to_sym).freeze
          # Preserve the legacy in-memory text without encoding a full design in JSON.
          transform = result.fetch(:transform)
          path = transform.delete(:output_path)
          transform[:output_text] = path && File.read(path)
          result
        end
        private_class_method :native_arc_report

        def arcilator_input_path!(prepared)
          unless prepared[:success]
            failure = %i[import normalize transform flatten flatten_cleanup].filter_map { |key| prepared[key] }
              .find { |stage| !stage[:success] }
            raise "Arcilator input preparation failed:\n#{failure&.dig(:stderr)}"
          end

          prepared.fetch(:arcilator_input_mlir_path)
        end

        def preferred_arcilator_input_mlir_path(prepared)
          return nil unless prepared.is_a?(Hash)

          NativeCore.request('rtl.preferred-input', prepared.slice(:flattened_cleaned_hwseq_mlir_path,
                                                                  :flattened_hwseq_mlir_path, :hwseq_mlir_path,
                                                                  :arc_mlir_path))
        end

        def validate_verilog_export_tool!(tool)
          return if tool_basename(tool) == DEFAULT_VERILOG_EXPORT_TOOL

          raise ArgumentError, 'Verilog export requires firtool from the pinned CIRCT release'
        end

        def circt_mlir_to_verilog(mlir_path:, out_path:, tool: DEFAULT_VERILOG_EXPORT_TOOL, extra_args: [], input_format: nil, split: false)
          NativeCore.request('rtl.export', tool: tool.to_s, mlir_path: mlir_path.to_s, out_path: out_path.to_s,
                                           extra_args: Array(extra_args).map(&:to_s), input_format: input_format,
                                           split: split).transform_keys(&:to_sym)
        end

        def ghdl_analyze(vhdl_path:, workdir:, std: '08', work: 'work', tool: DEFAULT_VHDL_IMPORT_TOOL, extra_args: [])
          NativeCore.request('import.ghdl_analyze', vhdl_path: vhdl_path, workdir: workdir, std: std, work: work,
                                                    tool: tool, extra_args: Array(extra_args)).transform_keys(&:to_sym)
        end

        def ghdl_synth_to_verilog(entity:, out_path:, workdir:, std: '08', work: 'work', tool: DEFAULT_VHDL_IMPORT_TOOL, extra_args: [])
          NativeCore.request('import.ghdl_synth', entity: entity, out_path: out_path, workdir: workdir, std: std,
                                                 work: work, tool: tool, extra_args: Array(extra_args)).transform_keys(&:to_sym)
        end

        def mlir_export_command(tool:, mlir_path:, out_path:, extra_args:, input_format:, split: false)
          NativeCore.request('rtl.export-command', tool: tool.to_s, mlir_path: mlir_path.to_s, out_path: out_path.to_s,
                                                   extra_args: Array(extra_args).map(&:to_s), input_format: input_format,
                                                   split: split)
        end

        def tool_basename(tool)
          File.basename(tool.to_s.strip)
        end

        def strip_dbg_ops!(path)
          finalize_arc_mlir_for_arcilator!(arc_mlir_path: path, output_path: path) if File.file?(path)
        end

        def prepare_arc_failure(import: nil, normalize: nil, work_dir:)
          {
            success: false,
            import: import,
            normalize: normalize,
            transform: {
              success: false,
              output_text: nil,
              transformed_modules: [],
              unsupported_modules: []
            },
            flatten: nil,
            arc: nil,
            core_mlir_path: import && import[:output_path],
            source_mlir_path: stage_artifact_path(work_dir: work_dir, base_name: 'import', step: 1, suffix: 'input.core.mlir'),
            dbg_stripped_mlir_path: nil,
            normalized_core_mlir_path: normalize && normalize[:output_path],
            hwseq_mlir_path: stage_artifact_path(work_dir: work_dir, base_name: 'import', step: 4, suffix: 'hwseq.mlir'),
            flattened_hwseq_mlir_path: nil,
            flattened_cleaned_hwseq_mlir_path: nil,
            arc_mlir_path: nil,
            transformed_modules: [],
            unsupported_modules: []
          }
        end

        def cleanup_imported_core_mlir_text(text, top:, strict:, extern_modules:, stub_modules:, llhd_only: false)
          Dir.mktmpdir('circt-arc') do |dir|
            path = File.join(dir, 'source.mlir')
            File.binwrite(path, text)
            result = prepare_arc_mlir_from_circt_mlir(
              mlir_path: path, work_dir: dir, top: top, strict: strict, extern_modules: extern_modules,
              stub_modules: stub_modules, cleanup_mode: llhd_only ? :llhd_only : :semantic, include: [:normalize_core]
            )
            raise result.dig(:normalize, :stderr) unless result[:success]

            result.fetch(:transform).fetch(:output_text)
          end
        end

        def finalize_arc_mlir_for_arcilator!(arc_mlir_path:, check_paths: [], output_path: nil)
          NativeCore.request('rtl.finalize', arc_mlir_path: arc_mlir_path.to_s,
                                             check_paths: Array(check_paths).compact.map(&:to_s), output_path: output_path)
        rescue ArgumentError => e
          raise RuntimeError, e.message
        end

        def normalize_arc_input_cleanup_mode(mode)
          NativeCore.request('rtl.arc-options', cleanup_mode: mode).fetch('cleanup_mode').to_sym
        end

        def normalize_arc_prep_include_steps(include_steps)
          NativeCore.request('rtl.arc-options', include: Array(include_steps)).fetch('include').map(&:to_sym).freeze
        end

        def skipped_stage_result(tool:, out_path:)
          {
            success: true,
            skipped: true,
            command: nil,
            stdout: '',
            stderr: '',
            output_path: out_path.to_s,
            tool: tool
          }
        end

        def skipped_transform_result(text)
          {
            success: true,
            skipped: true,
            output_text: text,
            transformed_modules: module_names_from_core_mlir(text),
            unsupported_modules: []
          }
        end

        def syntax_only_arc_input_cleanup!(input_path:, output_path:, stub_modules:)
          NativeCore.request('rtl.arc-step', kind: 'syntax', input_path: input_path.to_s, output_path: output_path.to_s,
                                             has_stubs: Array(stub_modules).any?).transform_keys(&:to_sym)
        end

        def lower_core_control_flow(input_path, passes: nil)
          NativeCore.request('rtl.control-flow', input_path: input_path.to_s, passes: passes)
        rescue ArgumentError => e
          raise RuntimeError, e.message
        end

        def core_control_flow_command(input_path)
          NativeCore.request('rtl.arc-command', kind: 'syntax', input_path: input_path.to_s)
        end

        def arc_input_syntax_cleanup_command(input_path:, output_path:)
          NativeCore.request('rtl.arc-command', kind: 'syntax', input_path: input_path.to_s, output_path: output_path.to_s)
        end

        def cleanup_flattened_hwseq_for_arc(flattened_hwseq_mlir_path:, output_path:, work_dir:, base_name:)
          NativeCore.request('rtl.arc-step', kind: 'canonicalize', input_path: flattened_hwseq_mlir_path,
                                             output_path: output_path, work_dir: work_dir, base_name: base_name).transform_keys(&:to_sym)
        end

        def flatten_hwseq_for_arc(hwseq_mlir_path:, output_path:, work_dir:, base_name:)
          NativeCore.request('rtl.arc-step', kind: 'flatten', input_path: hwseq_mlir_path, output_path: output_path,
                                             work_dir: work_dir, base_name: base_name).transform_keys(&:to_sym)
        end

        def arc_flatten_command(input_path:, output_path:, work_dir:, base_name:)
          NativeCore.request('rtl.arc-command', kind: 'flatten', input_path: input_path, output_path: output_path,
                                                work_dir: work_dir, base_name: base_name)
        end

        def arc_cleanup_command(input_path:, output_path:, work_dir:, base_name:)
          NativeCore.request('rtl.arc-command', kind: 'canonicalize', input_path: input_path, output_path: output_path,
                                                work_dir: work_dir, base_name: base_name)
        end

        def arc_convert_command(input_path:, output_path:)
          NativeCore.request('rtl.arc-command', kind: 'to_arc', input_path: input_path, output_path: output_path)
        end

        def stage_artifact_path(work_dir:, base_name:, step:, suffix:)
          File.join(work_dir, format('%02d.%s.%s', step, base_name, suffix))
        end

        def finalized_arc_mlir_path(arc_mlir_path)
          NativeCore.request('rtl.final-path', arc_mlir_path: arc_mlir_path.to_s)
        end

        def module_names_from_core_mlir(text)
          NativeCore.request('rtl.module-names', text: text.to_s)
        end

        def run_external_command(tool:, cmd:, out_path:, stdin_data: nil)
          if %w[circt-opt circt-verilog firtool arcilator].include?(tool_basename(tool))
            begin
              Verifier.require_tool!(tool.to_s)
            rescue RuntimeError => e
              return failed_result(tool: tool, out_path: out_path, cmd: cmd, stderr: e.message)
            end
          end
          options = stdin_data ? { stdin_data: stdin_data } : {}
          stdout, stderr, status = Open3.capture3(*cmd, **options)
          {
            success: status.success?,
            command: shell_join(cmd),
            stdout: stdout,
            stderr: stderr,
            output_path: out_path.to_s,
            tool: tool
          }
        rescue Errno::ENOENT
          failed_result(tool: tool, out_path: out_path, cmd: cmd, stderr: "Tool not found: #{tool}")
        end

        def failed_result(tool:, out_path:, cmd:, stderr:)
          {
            success: false,
            command: shell_join(cmd),
            stdout: '',
            stderr: stderr,
            output_path: out_path.to_s,
            tool: tool
          }
        end

        def shell_join(cmd)
          cmd.map { |arg| Shellwords.escape(arg.to_s) }.join(' ')
        end
      end
    end
  end
end
