# frozen_string_literal: true

require 'fiddle'
require 'json'
require 'rbconfig'

module CIRCT
  module GraphInterpreter
    # Sessions and immutable reply buffers have independent lifetimes.
    # The ABI never exposes a pointer into a Rust-owned allocation.
    class Library
      HANDLE = -Fiddle::TYPE_LONG_LONG
      BYTES = Fiddle::TYPE_VOIDP
      SIZE = Fiddle::TYPE_SIZE_T
      ABI = 1

      def self.path
        return File.expand_path(ENV.fetch('CIRCT_GRAPH_LIBRARY')) if ENV.key?('CIRCT_GRAPH_LIBRARY')

        filename = case RbConfig::CONFIG['host_os']
                   when /darwin/ then 'libcirct_graph_interpreter.dylib'
                   when /mingw|mswin/ then 'circt_graph_interpreter.dll'
                   else 'libcirct_graph_interpreter.so'
                   end
        gem = Gem.loaded_specs['circt-graph-interpreter'] if defined?(Gem)
        lib = File.expand_path('../..', __dir__)
        dirs = [gem&.extension_dir, lib].compact
        # Only source checkouts link their crate to the sibling runtime.
        # An installed gem must never load a library from a parent project.
        if File.symlink?(File.expand_path('../ext/graph/src', lib))
          dirs << File.expand_path('../../../pkg/graph/release', lib)
        end
        dirs.map { |dir| File.join(dir, filename) }.find { |file| File.file?(file) } ||
          raise(Error, 'Missing graph interpreter. Install circt-graph-interpreter or set CIRCT_GRAPH_LIBRARY.')
      end

      def self.load
        file = path
        return @library if @library&.file == file

        @library = new(file)
      end

      attr_reader :file

      def initialize(file)
        @file = file
        @handle = Fiddle.dlopen(file)
        version = bind('abi_version', [], -Fiddle::TYPE_INT32_T).call
        raise Error, "Expected graph ABI #{ABI}, got #{version} from #{file}" if version != ABI

        @request = bind('request', [HANDLE, BYTES, SIZE], HANDLE)
        @size = bind('result_size', [HANDLE], SIZE)
        @copy = bind('result_copy', [HANDLE, BYTES, SIZE], SIZE)
        @release = bind('release', [HANDLE], Fiddle::TYPE_INT32_T)
      rescue Fiddle::DLError => e
        raise Error, "Cannot load CIRCT graph interpreter #{file}: #{e.message}"
      end

      def bind(name, args, result)
        Fiddle::Function.new(@handle["circt_graph_#{name}"], args, result)
      end
      private :bind

      def request(session, payload)
        body = JSON.generate(payload, max_nesting: false)
        result = @request.call(session, body, body.bytesize)
        raise Error, 'Graph interpreter returned an invalid result handle' if result.zero?

        begin
          size = @size.call(result)
          raise Error, 'Empty graph interpreter response' if size.zero?
          bytes = "\0".b * size
          raise Error, 'Incomplete graph interpreter response' unless @copy.call(result, bytes, size) == size
        ensure
          release(result)
        end
        reply = JSON.parse(bytes, max_nesting: false)
        raise Error, reply.fetch('error') unless reply.fetch('ok')
        reply.fetch('value')
      end

      def release(handle)
        raise Error, 'Graph interpreter handle release failed' unless @release.call(handle).zero?
      end
    end
  end
end
