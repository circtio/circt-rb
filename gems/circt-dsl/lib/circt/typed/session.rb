# frozen_string_literal: true

module CIRCT
  module Typed
    # Hardware models expose physical bits. The typed front end retains
    # signed and aggregate views independently of the selected simulator.
    class Session
      include PortAccess
      attr_reader :definition, :raw

      def initialize(definition, raw)
        @definition, @raw = definition, raw
        @dirty = true
      end

      def backend = raw.backend
      def cycle = raw.cycle
      def capabilities = raw.capabilities
      def checkpoint = raw.checkpoint
      def restore(bytes) = raw.restore(bytes)
      def trace = raw.trace
      def finish_trace = raw.finish_trace

      def write_leaf(port, path, value)
        width = port.type[*path].width
        @dirty = true
        raw.poke(physical(port, path), value & ((1 << width) - 1)) unless width.zero?
      end

      def read_leaf(port, path)
        evaluate if @dirty
        return 0 if port.type[*path].width.zero?
        raw.peek(physical(port, path))
      end

      def physical(port, path)
        [@definition.items[port.id][:name], *path].join('_')
      end

      def evaluate
        raw.evaluate
        @dirty = false
        self
      end

      def commit
        raw.commit
        @dirty = false
        self
      end
    end

    class Definition
      def simulate(backend:, **options)
        raise Error, 'A simulation requires a block' unless block_given?
        if backend == :ruby
          raise Error, "Unused Ruby simulation options: #{options.keys}" unless options.empty?
          return yield @klass.new(**@params)
        end
        raise Unsupported, 'Load circt/sim for compiled simulation' unless defined?(CIRCT::Session)
        CIRCT::Session.open(compile, backend: backend, **options) { |raw| yield Session.new(self, raw) }
      end
    end
  end
end
