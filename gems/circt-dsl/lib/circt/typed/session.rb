# frozen_string_literal: true

require_relative 'clock_harness'

module CIRCT
  module Typed
    # Hardware models expose physical bits. The typed front end retains
    # signed and aggregate views independently of the selected simulator.
    class Session
      include PortAccess
      attr_reader :definition, :raw

      def initialize(definition, raw, monitors, clocks = [])
        @definition, @raw = definition, raw
        @monitors, @levels, @clocks = monitors, {}, clocks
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
        falling = false
        @clocks.each do |drive, sense|
          next unless raw.peek(sense).zero? && raw.peek(drive) == 1
          raw.poke(drive, 0)
          falling = true
        end
        raw.evaluate if falling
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
        raw.evaluate if @dirty && !@clocks.empty?
        active = @monitors.select do |event|
          clock = event[:pins].first.first
          prev = @levels.fetch(clock, 0)
          level = @levels[clock] = raw.peek(clock)
          prev.zero? && level == 1
        end
        @clocks.each { |drive, sense| raw.poke(drive, raw.peek(sense)) }
        raw.commit
        @dirty = false
        @waves&.capture(self)
        events = []
        active.each do |event|
          _, (enable, _), *pins = event[:pins]
          next unless raw.peek(enable) == 1
          events << [event, pins.map { |pin, _| raw.peek(pin) }]
        end
        process_events(events)
        self
      end
    end

    class Definition
      def simulate(backend: nil, **options)
        raise Error, 'A simulation requires a block' unless block_given?
        if backend.nil? || %i[ruby graph].include?(backend)
          raise Error, "Unused interactive simulation options: #{options.keys}" unless options.empty?
          dut = @klass.from_definition(self, backend: backend)
          begin
            return yield dut
          ensure
            dut.close
          end
        end
        raise Unsupported, 'Load circt/sim for compiled simulation' unless defined?(CIRCT::Session)
        require_simulation!(backend)
        monitors, clocks = [], []
        design = compile(monitors: monitors, clocks: clocks)
        CIRCT::Session.open(design, backend: backend, **options) { |raw| yield Session.new(self, raw, monitors, clocks) }
      end
    end
  end
end
