# frozen_string_literal: true

require 'open3'

module RHDL
  module Codegen
    module Verilog
      # Generated C++ and the runtime headers form a single versioned interface.
      # Check them only for builds. Opening a saved model needs no compiler.
      module Toolchain
        VERSION = '5.048'
        Installation = Struct.new(:banner, :root)

        module_function

        def compatible?(banner)
          banner.split.take(2) == ['Verilator', VERSION]
        end

        def check!
          banner = query('--version')
          unless compatible?(banner)
            raise "Expected Verilator #{VERSION}, found #{banner}. Install the pinned release and check PATH."
          end

          root = query('--getenv', 'VERILATOR_ROOT')
          config = File.join(root, 'include', 'verilated_config.h')
          version = File.read(config)[/^#define\s+VERILATOR_VERSION\s+"([^"\s]+)/, 1] if File.file?(config)
          unless version == VERSION
            raise "Expected Verilator #{VERSION} headers, #{config} reports #{version || 'no version'}. Check VERILATOR_ROOT."
          end

          Installation.new(banner, root)
        end

        def query(*args)
          output, status = Open3.capture2e('verilator', *args)
          raise "Cannot query Verilator #{VERSION}: #{output.strip}" unless status.success?

          output.strip
        rescue Errno::ENOENT
          raise LoadError, "Verilator #{VERSION} not found in PATH. Install the pinned release before compiling RTL."
        end
        private_class_method :query
      end
    end
  end
end
