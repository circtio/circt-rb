# frozen_string_literal: true

require 'open3'

module RHDL
  module Codegen
    module CIRCT
      class InvalidModule < ArgumentError; end
      class FrontendError < ArgumentError; end

      # The native core owns verified bytecode, fingerprints and their
      # bounded cache. Standalone tool discovery also works before it is built.
      module Verifier
        RELEASE = 'firtool-1.143.0'
        Verified = Struct.new(:fingerprint, :bytecode)
        @checked = {}
        @lock = Mutex.new

        module_function

        def identity(tool = 'circt-opt')
          executable(tool).last
        end

        def compatible_version?(output)
          output.match?(/CIRCT\s+#{Regexp.escape(RELEASE)}(?:-|\s|\z)/)
        end

        def require_tool!(tool)
          path, identity = executable(tool)
          @lock.synchronize { check_version!(path, identity) }
          path
        end

        def verify!(mlir)
          compile(mlir).fingerprint
        end

        def compile(mlir)
          require_relative 'native_core'
          result = NativeCore.call('verified', mlir, error: InvalidModule, check: :mlir)
          digest = result.byteslice(0, 64)
          code = result.byteslice(64..)
          unless digest.match?(/\A[0-9a-f]{64}\z/) && code&.start_with?("ML\xefR".b)
            raise InvalidModule, 'Malformed native verification result'
          end

          Verified.new(digest.freeze, code.freeze).freeze
        end

        def executable(tool = 'circt-opt')
          dirs = tool.include?(File::SEPARATOR) ? [Dir.pwd] : ENV.fetch('PATH', '').split(File::PATH_SEPARATOR)
          dirs.each do |dir|
            path = File.expand_path(tool, dir)
            next unless File.file?(path) && File.executable?(path)

            stat = File.stat(path)
            return [path, [path, stat.dev, stat.ino, stat.size, stat.mtime, stat.ctime]]
          end
          raise RuntimeError, "#{tool} (CIRCT #{RELEASE}) is required for compilation. Install the pinned CIRCT tools and add bin to PATH."
        end

        def check_version!(path, identity)
          tool = File.basename(path)
          return if @checked[tool] == identity

          out, status = Open3.capture2e(path, '--version')
          version = out[/CIRCT\s+(\S+)/, 1]
          unless status.success? && compatible_version?(out)
            raise RuntimeError, "#{tool} requires CIRCT #{RELEASE}, found #{version || out.strip.inspect} at #{path}"
          end
          @checked[tool] = identity
        end
        private_class_method :executable, :check_version!
      end
    end
  end
end
