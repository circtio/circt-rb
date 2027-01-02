# frozen_string_literal: true

require 'rhdl/codegen/circt/tooling'

module RHDL
  module Codegen
    module CIRCT
      # Staging is shared by the CLI, programmatic frontend and native clients.
      # Ruby keeps the existing symbol-keyed report API and string HDL names.
      module MixedStaging
        SUPPORTED_MIXED_MANIFEST_EXTENSIONS = %w[.yml .yaml .json].freeze
        VERILOG_EXTENSIONS = %w[.v .sv .vh].freeze
        VHDL_EXTENSIONS = %w[.vhd .vhdl].freeze
        SOURCE_EXTENSIONS = (VERILOG_EXTENSIONS + VHDL_EXTENSIONS).freeze

        private

        def mixed_keys(value)
          case value
          when Array then value.map { |v| mixed_keys(v) }
          when Hash
            value.each_with_object({}) do |(key, entry), result|
              result[key.to_sym] = if %w[input_defaults rewrite_plan specialization_rewrite_plan].include?(key)
                                     entry
                                   else
                                     mixed_keys(entry)
                                   end
            end
          else value
          end
        end

        def mixed_request(operation, **input)
          mixed_keys(NativeCore.request(operation, input))
        rescue ArgumentError => e
          raise RuntimeError, e.message if e.message.start_with?('VHDL analysis failed', 'VHDL synth->Verilog failed')

          raise
        end

        def mixed_options(out_dir)
          { out_dir: out_dir, manifest: options[:manifest], input: options[:input], top: options[:top] }
        end

        def build_mixed_import_staging(out_dir:)
          mixed_request('import.mixed', **mixed_options(out_dir))
        end

        def resolve_mixed_import_config(out_dir:)
          mixed_request('import.mixed_config', **mixed_options(out_dir))
        end

        def parse_verilog_module_names_for_report(path)
          mixed_request('import.mixed.modules', source: File.read(path))
        end

        def postprocess_generated_vhdl_verilog!(entity:, out_path:, module_name: nil)
          mixed_request('import.mixed.postprocess', entity: entity, out_path: out_path, module_name: module_name)
        end

        def expand_vhdl_synth_targets_for_specializations(synth_targets:, verilog_files:, vhdl_files:)
          mixed_request('import.mixed.specialize', synth_targets: synth_targets, verilog_files: verilog_files,
                                                   vhdl_files: vhdl_files)
        end

        def rewrite_vhdl_specialized_instantiations(source, rewrite_plan:)
          mixed_request('import.mixed.rewrite', source: source, rewrite_plan: rewrite_plan)
        end

        def normalize_vhdl_generic_override_value(value)
          mixed_request('import.mixed.generic', value: value.to_s)
        end

        def discover_vhdl_entities(vhdl_files)
          NativeCore.request('import.mixed.inspect', vhdl_files: vhdl_files).transform_values { |entry| mixed_keys(entry) }
        end

        def materialize_vhdl_input_defaults(source, input_defaults)
          mixed_request('import.mixed.defaults', source: source, input_defaults: input_defaults)
        end

        def stage_mixed_verilog_files!(verilog_files:, pure_verilog_root:, source_root:, specialization_rewrites: {}, input_defaults: {})
          mixed_request('import.mixed.stage_files', verilog_files: verilog_files, pure_verilog_root: pure_verilog_root,
                                                    source_root: source_root, specialization_rewrites: specialization_rewrites,
                                                    input_defaults: input_defaults)
        end
      end

      class MixedSources
        include MixedStaging

        def initialize(**options)
          @options = options
        end

        def stage(out_dir:)
          build_mixed_import_staging(out_dir: out_dir)
        end

        private

        attr_reader :options
      end
    end
  end
end
