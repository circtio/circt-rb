# frozen_string_literal: true

require 'digest/sha2'
require 'fileutils'
require 'json'
require 'open3'
require 'rbconfig'
require 'tmpdir'
require_relative 'native_sources'

module RHDL
  module Codegen
    module CIRCT
      # Only this small library is loaded in the calling process. LLVM lives
      # exclusively in subprocesses. Keep Fiddle lazy for the reference shell.
      module NativeCore
        ABI = 1
        PROTOCOL = 1
        LIBRARY = RUBY_PLATFORM.include?('darwin') ? 'libcirctio.dylib' : 'libcirctio.so'
        FILES = [LIBRARY, 'circt-host', 'circt-host-import', 'circt-worker'].freeze
        ROOT = File.expand_path('native', __dir__).freeze
        PREBUILT = File.expand_path('../../../circt/native', __dir__).freeze
        LOCK = Mutex.new
        module_function

        def sources
          if File.directory?(PREBUILT)
            return [*FILES, 'manifest.json', 'circtio.h'].map { |name| File.join(PREBUILT, name) }
          end

          CirctNativeSources.files(ROOT).map { |path| File.join(ROOT, path) }
        end

        def complete?(bin)
          FILES.all? { |name| File.file?(File.join(bin, name)) && (name == LIBRARY || File.executable?(File.join(bin, name))) }
        end

        def bin_dir
          if ENV.key?('CIRCT_HOST_BIN')
            bin = File.expand_path(ENV.fetch('CIRCT_HOST_BIN'))
            raise "Incomplete native compiler at #{bin}" unless complete?(bin)
            return bin
          end
          if File.directory?(PREBUILT)
            raise "Incomplete packaged CIRCT compiler at #{PREBUILT}" unless complete?(PREBUILT)
            return @prebuilt ||= verify_package
          end

          @bin ||= build
        end

        def verify_package
          manifest = JSON.parse(File.read(File.join(PREBUILT, 'manifest.json')))
          unless manifest.fetch('abi') == ABI && manifest['protocol'] == PROTOCOL &&
                 manifest.fetch('release') == Verifier::RELEASE
            raise "Incompatible packaged compiler at #{PREBUILT}"
          end
          [*FILES, 'circtio.h'].each do |name|
            file = File.join(PREBUILT, name)
            unless !File.symlink?(file) && Digest::SHA256.file(file).hexdigest == manifest.fetch('files').fetch(name)
              raise "Native compiler digest mismatch for #{name}"
            end
          end
          PREBUILT
        end

        # The pinned shared macOS distribution contains Intel libraries.
        # Only the out-of-process workers need Rosetta on Apple Silicon.
        def build_jobs(platform = RUBY_PLATFORM)
          if platform.match?(/\A(?:arm64|aarch64)-darwin/)
            [[%w[-p circt-capi], [LIBRARY]],
             [%w[-p circt-worker --target x86_64-apple-darwin], FILES.drop(1)]]
          else
            [[%w[-p circt-capi -p circt-worker], FILES]]
          end
        end

        def build
          root = Host.prefix
          hash = Digest::SHA256.new
          sources.each { |path| hash << path.delete_prefix(ROOT) << "\0" << File.binread(path) << "\0" }
          hash << Verifier::RELEASE << root << RUBY_PLATFORM
          cache = File.join(ENV.fetch('XDG_CACHE_HOME') { File.expand_path('~/.cache') }, 'rhdl', 'host')
          bin = File.join(cache, hash.hexdigest)
          return bin if complete?(bin)

          FileUtils.mkdir_p(cache, mode: 0o700)
          File.open("#{bin}.lock", 'w', 0o600) do |lock|
            lock.flock(File::LOCK_EX)
            return bin if complete?(bin)

            Dir.mktmpdir('host-', cache) do |stage|
              target = File.join(stage, 'target')
              cargo = ENV.fetch('CARGO', 'cargo')
              env = { 'CIRCT_ROOT' => root, 'CARGO_TARGET_DIR' => target, 'CARGO_BUILD_TARGET' => nil }
              env['MACOSX_DEPLOYMENT_TARGET'] = '15.0' if RUBY_PLATFORM.include?('darwin')
              install = File.join(stage, 'bin')
              FileUtils.mkdir(install)
              build_jobs.each do |args, files|
                log, result = Open3.capture2e(env, cargo, 'build', '--release', '--locked', *args,
                                              chdir: File.realpath(ROOT))
                triple = args.last if args.include?('--target')
                unless result.success?
                  hint = triple ? "On Apple Silicon, install Rosetta and run rustup target add #{triple}.\n" : ''
                  raise "Cannot build native CIRCT compiler\n#{hint}#{log}"
                end
                output = File.join(target, triple.to_s, 'release')
                files.each { |file| FileUtils.install(File.join(output, file), install, mode: 0o755) }
              end
              raise "Incomplete cached compiler at #{bin}" if File.exist?(bin)
              File.rename(install, bin)
            end
          end
          bin
        rescue Errno::ENOENT => e
          raise "The source compiler needs Cargo, circt-host and pinned CIRCT tools. #{e.message}"
        end

        def library
          LOCK.synchronize do
            @library ||= begin
              require 'fiddle/import'
              bin = bin_dir
              wrapper = Module.new do
                extend Fiddle::Importer
                dlload File.join(bin, LIBRARY)
                extern 'unsigned int circtio_abi_version()'
                extern 'unsigned long long circtio_context_create(void*, size_t)'
                extern 'unsigned long long circtio_compile(unsigned long long, unsigned int, void*, size_t, void*, size_t, unsigned int)'
                extern 'unsigned long long circtio_request(unsigned long long, void*, size_t, void*, size_t)'
                extern 'int circtio_result_status(unsigned long long)'
                extern 'size_t circtio_result_size(unsigned long long)'
                extern 'size_t circtio_result_copy(unsigned long long, void*, size_t)'
                extern 'int circtio_release(unsigned long long)'
              end
              raise "Incompatible CIRCT host ABI in #{bin}" unless wrapper.circtio_abi_version == ABI
              check_protocol(wrapper, bin)
              wrapper
            end
          end
        end

        # Fiddle can release the VM lock. Keep borrowed bytes stable even if
        # the caller mutates the original string from another Ruby thread.
        def buffer(value)
          value.frozen? ? value : value.dup.freeze
        end

        def check_protocol(api, bin)
          with_context(api) do |lib, ctx|
            name = 'capabilities'
            id = lib.circtio_request(ctx, name, name.bytesize, '{}', 2)
            caps = JSON.parse(read(lib, id, RuntimeError))
            unless caps['protocol'] == PROTOCOL && caps['release'] == Verifier::RELEASE &&
                   caps['builder'] && caps['import'] && caps['verification']
              raise "Incompatible CIRCT compiler protocol in #{bin}"
            end
          end
        end
        private_class_method :check_protocol

        def with_context(api = library, check: nil)
          # Fiddle can deliver a pending asynchronous exception immediately
          # after creating a handle. Defer it until each reply has been
          # released or passed to a Ruby owner and the context is closed.
          Thread.handle_interrupt(Object => :never) do
            bin = buffer(bin_dir)
            context = api.circtio_context_create(bin, bin.bytesize)
            raise 'Failed to allocate native compiler context' if context.zero?

            # Separate installation errors from bad input using the same
            # executable identity and version cache as the native compiler.
            if check
              format = buffer(check.to_s)
              op = 'check-tools'
              read(api, api.circtio_request(context, op, op.bytesize, format, format.bytesize), RuntimeError)
            end
            yield api, context
          ensure
            api.circtio_release(context) if context && !context.zero?
          end
        end
        private_class_method :with_context

        def read(api, result, error)
          raise ArgumentError, 'Invalid or closed native compiler handle' if result.zero?

          length = api.circtio_result_size(result)
          bytes = "\0".b * length
          raise 'Truncated native compiler response' unless api.circtio_result_copy(result, bytes, length) == length
          raise error, JSON.parse(bytes).fetch('message') unless api.circtio_result_status(result).zero?

          bytes
        ensure
          api.circtio_release(result) unless result.zero?
        end

        def call(operation, data, error: ArgumentError, check: nil)
          operation = buffer(operation)
          data = buffer(data)
          with_context(check: check) do |api, context|
            read(api, api.circtio_request(context, operation, operation.bytesize, data, data.bytesize), error)
          end
        end

        def request(operation, payload)
          JSON.parse(call(operation, JSON.generate(payload, max_nesting: false)), max_nesting: false)
        end

        FORMATS = { mlir: 1, firrtl: 2, builder: 3 }.freeze

        def compile(format, data, top: nil, allow_latches: false)
          data = buffer(data)
          name = buffer(top.to_s)
          with_context(check: format) do |api, ctx|
            handle = api.circtio_compile(ctx, FORMATS.fetch(format), data, data.bytesize,
                                         name, name.bytesize, allow_latches ? 1 : 0)
            unless api.circtio_result_status(handle).zero?
              read(api, handle, format == :mlir ? InvalidModule : FrontendError)
            end
            Unit.new(api, handle)
          end
        end

        # Own the handle independently of the context. Release hooks capture
        # only the library and integer, never the object they finalize.
        class Unit
          def self.release(api, id)
            proc { api.circtio_release(id) }
          end

          def initialize(api, handle)
            @api = api
            @handle = handle
            # Copies share one lifetime. MRI copies an object's finalizers
            # on dup/clone, so attaching one to the view closes a live peer.
            @lifetime = Object.new
            ObjectSpace.define_finalizer(@lifetime, Unit.release(api, handle))
          end

          def close
            Thread.handle_interrupt(Object => :never) do
              ObjectSpace.undefine_finalizer(@lifetime)
              @api.circtio_release(@handle) == 1
            end
          end

          def call(operation, data = '', error: ArgumentError)
            operation = NativeCore.buffer(operation)
            data = NativeCore.buffer(data)
            Thread.handle_interrupt(Object => :never) do
              id = @api.circtio_request(@handle, operation, operation.bytesize, data, data.bytesize)
              NativeCore.read(@api, id, error)
            end
          end

          def query(operation, **options)
            JSON.parse(call(operation, JSON.generate(options, max_nesting: false)), max_nesting: false)
          end
        end
      end
    end
  end
end
