# frozen_string_literal: true
require 'json'
require 'fileutils'
require 'rhdl/codegen/atomic_file'

module RHDL
  module CLI
    module Tasks
      # Task for AO486 CIRCT import + bounded parity verification workflows.
      class AO486Task
        DEFAULT_IMPORT_SPEC = 'spec/examples/ao486/import/cpu_importer_spec.rb'
        DEFAULT_PARITY_SPEC = 'spec/examples/ao486/import/parity_spec.rb'
        DEFAULT_IMPORT_PATH_SPEC = 'spec/rhdl/import/import_paths_spec.rb'
        DEFAULT_RUN_MODE = :ir
        DEFAULT_RUN_SIM = :compile

        attr_reader :options

        def initialize(options = {})
          @options = options
        end

        def run
          action = (options[:action] || :import).to_sym

          case action
          when :run
            run_default
          when :import
            run_import
          when :parity
            run_specs([DEFAULT_PARITY_SPEC])
          when :verify
            run_specs([DEFAULT_IMPORT_SPEC, DEFAULT_PARITY_SPEC, DEFAULT_IMPORT_PATH_SPEC])
          else
            raise ArgumentError, "Unknown AO486 action: #{action.inspect}. Expected :import, :parity, or :verify"
          end
        end

        private

        def run_default
          runner = headless_runner_class.new(
            mode: options[:mode] || DEFAULT_RUN_MODE,
            sim: options[:sim] || DEFAULT_RUN_SIM,
            debug: options.fetch(:debug, false),
            speed: options[:speed],
            headless: options.fetch(:headless, false),
            cycles: options[:cycles]
          )

          runner.load_bios if options[:bios]
          if options[:dos_disk1] || options[:dos_disk2]
            runner.load_dos(path: options[:dos_disk1], slot: 0, activate: true) if options[:dos_disk1]
            runner.load_dos(path: options[:dos_disk2], slot: 1, activate: false) if options[:dos_disk2]
          elsif options[:dos]
            runner.load_dos
          end
          hdd_opt = options[:hdd]
          if hdd_opt
            hdd_path = hdd_opt.is_a?(String) ? hdd_opt : runner.hdd_path
            runner.load_hdd(path: hdd_path)
          end
          displayed = false
          unlimited = options[:cycles].nil? && options[:speed].nil?
          last_prompt = nil
          runner.run do |snapshot|
            next if displayed

            # AUTOEXEC can briefly echo a prompt between commands. Wait for
            # the same guest screen over two chunks, without extending a
            # bounded run or including the changing debug counters.
            if unlimited
              prompt = snapshot[:shell_prompt_detected] && runner.shell_prompt_display
              stable = prompt && prompt == last_prompt
              last_prompt = prompt
              next unless stable
            elsif !snapshot[:shell_prompt_detected]
              next
            end

            output = options.fetch(:output, $stdout)
            output.puts runner.render_display.rstrip
            output.flush
            displayed = true
          end
        ensure
          runner.close if runner.respond_to?(:close)
        end

        def run_import
          output_dir = options[:output_dir]
          raise ArgumentError, 'AO486 import requires output_dir (--out DIR)' if output_dir.to_s.strip.empty?

          importer = importer_class
          source_path = options[:source_path] || importer::DEFAULT_SOURCE_PATH
          models = options.fetch(:models, {})
          result = importer.new(
            source_path: source_path,
            output_dir: output_dir, top: options[:top] || importer::DEFAULT_TOP,
            keep_workspace: options.fetch(:keep_workspace, false), workspace_dir: options[:workspace_dir],
            models: models, progress: options[:progress] || ->(step) { puts "AO486 #{step}" }
          ).run
          raise "AO486 import failed:\n#{result.diagnostics.join("\n")}" unless result.success?

          if options[:report]
            path = File.expand_path(options[:report])
            protected_files = [File.expand_path(source_path), *models.values, *result.files_written]
            if File.symlink?(path) || protected_files.any? { |file| File.identical?(path, file) }
              raise ArgumentError, "Invalid AO486 report destination: #{path}"
            end

            FileUtils.mkdir_p(File.dirname(path))
            RHDL::Codegen::AtomicFile.write(path) { |io| io.puts JSON.pretty_generate(result.metadata) }
          end
          puts "AO486 import success=true files=#{result.files_written.length}"
          puts "AO486 import output=#{result.output_dir}"
          puts "AO486 import workspace=#{result.workspace}" if result.workspace
          result.diagnostics.each { |message| puts message }
          puts "AO486 import report=#{path}" if path
          result
        end

        def run_specs(paths)
          cmd = rspec_command(paths)
          ok = spec_runner.call(cmd)
          return if ok

          raise RuntimeError, "AO486 spec run failed: #{cmd.join(' ')}"
        end

        def rspec_command(paths)
          bin_rspec = File.join(Config.project_root, 'bin/rspec')
          if File.executable?(bin_rspec)
            [bin_rspec, *paths, '--format', 'progress']
          else
            ['bundle', 'exec', 'rspec', *paths, '--format', 'progress']
          end
        end

        def spec_runner
          options[:spec_runner] || lambda do |cmd|
            system({ 'INCLUDE_SLOW_TESTS' => '1', 'RHDL_FAIL_ON_PENDING' => '1' }, *cmd)
          end
        end

        def headless_runner_class
          return options[:headless_runner_class] if options[:headless_runner_class]

          require Config.example_file!('ao486/utilities/runners/headless_runner.rb')
          RHDL::Examples::AO486::HeadlessRunner
        end

        def importer_class
          return options[:importer_class] if options[:importer_class]

          Config.load_example('ao486')
          if options[:top] == 'system'
            RHDL::Examples::AO486::Import::SystemImporter
          else
            RHDL::Examples::AO486::Import::CpuImporter
          end
        end
      end
    end
  end
end
