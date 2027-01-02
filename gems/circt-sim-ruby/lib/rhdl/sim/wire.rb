# frozen_string_literal: true

module RHDL
  module Sim
    # A wire/signal in the circuit that can be connected and propagated
    class Wire
      attr_reader :name, :width, :sinks
      attr_accessor :value, :driver, :dependency_graph

      def initialize(name, width: 1)
        @name = name
        @width = width
        @value = SignalValue.new(0, width: width)
        @driver = nil
        @sinks = []
        @listeners = []
        @dependency_graph = nil
      end

      def set(val)
        new_val = val.is_a?(SignalValue) ? val : SignalValue.new(val, width: @width)
        if new_val.value != @value.value
          @value = new_val
          notify_listeners
          # Notify dependency graph if attached
          @dependency_graph&.mark_wire_dirty(self)
        end
      end

      def get
        value.to_i
      end

      def bit(index)
        value[index]
      end

      def on_change(&block)
        @listeners << block
      end

      def add_sink(wire)
        @sinks << wire
      end

      def notify_listeners
        @listeners.each { |l| l.call(@value) }
      end

      def to_s
        "#{@name}[#{@width}]=#{value}"
      end
    end

    # Read internal signals and child pins on demand. Only wires with a
    # listener need to be sampled after a hierarchy commits its state.
    class FrameWire < Wire
      def initialize(name, width:, frame:, id:, path: [])
        super(name, width: width)
        @frame, @id, @path = frame, id, path
      end

      def value
        SignalValue.new(@frame.read(@id, @path) || 0, width: @width)
      end

      def on_change(&block)
        if @listeners.empty?
          @value = value
          @frame.observers << self
        end
        super
      end

      def refresh = set(value)
    end
  end
end
