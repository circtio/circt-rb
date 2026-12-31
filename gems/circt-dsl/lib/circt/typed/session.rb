# frozen_string_literal: true

module CIRCT
  module Typed
    # Hardware models expose physical bits. The typed front end retains
    # signed and aggregate views independently of the selected simulator.
    class Session
      include PortAccess
      attr_reader :definition, :raw

      def initialize(definition, raw, monitors)
        @definition, @raw = definition, raw
        @monitors, @levels = monitors, {}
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
        @monitors.each do |event|
          clock = event[:pins].first.first
          @levels[clock] = 0 if raw.peek(clock).zero?
        end
        @waves&.capture(self)
        self
      end

      def commit
        check_deadline
        raw.commit
        @dirty = false
        @waves&.capture(self)
        events = []
        @monitors.each do |event|
          (clock, _), (enable, _), *pins = event[:pins]
          prev = @levels.fetch(clock, 0)
          level = @levels[clock] = raw.peek(clock)
          next unless prev.zero? && level == 1 && raw.peek(enable) == 1
          events << [event, pins.map { |pin, _| raw.peek(pin) }]
        end
        process_events(events)
        self
      end
    end

    class Definition
      def simulate(backend:, **options)
        raise Error, 'A simulation requires a block' unless block_given?
        if backend == :ruby
          raise Error, "Unused Ruby simulation options: #{options.keys}" unless options.empty?
          return yield @klass.from_definition(self)
        end
        raise Unsupported, 'Load circt/sim for compiled simulation' unless defined?(CIRCT::Session)
        require_simulation!(backend)
        monitors = []
        design = compile(monitors: monitors)
        CIRCT::Session.open(design, backend: backend, **options) { |raw| yield Session.new(self, raw, monitors) }
      end
    end
  end
end
