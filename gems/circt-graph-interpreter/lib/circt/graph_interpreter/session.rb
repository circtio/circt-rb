# frozen_string_literal: true

module CIRCT
  module GraphInterpreter
    # A raw session uses dotted paths and arbitrary precision integers.
    # Unknown values read as nil. Use Component.new for typed port access.
    class Session
      def self.decimal(value)
        case value
        when Integer then value.to_s
        when nil then nil
        when true then '1'
        when false then '0'
        when /\A-?[0-9]+\z/ then value
        else raise ArgumentError, "Expected an integer, got #{value.inspect}"
        end
      end

      def self.inputs(values)
        values.to_h { |key, value| [key.to_s, decimal(value)] }
      end

      def initialize(library, request)
        @library = library
        @pending = {}
        @handle = Integer(library.request(0, request), 10)
        raise Error, 'Invalid graph session handle' unless @handle.positive?
        ObjectSpace.define_finalizer(self, Session.finalizer(library, @handle))
      end

      # The finalizer must not retain the session or its owning component.
      def self.finalizer(library, handle)
        proc { library.release(handle) }
      end

      def initialize_copy(_session)
        # CRuby duplicates finalizers before invoking initialize_copy.
        ObjectSpace.undefine_finalizer(self)
        raise TypeError, 'Use snapshot and restore to copy graph state'
      end

      def backend = :graph
      def closed? = @handle.nil?

      def close
        return if closed?
        ObjectSpace.undefine_finalizer(self)
        handle, @handle = @handle, nil
        @library.release(handle)
      end

      def describe
        check_open!
        @description ||= request(op: 'describe').each_value do |entries|
          entries.each { |entry| entry.each_value(&:freeze).freeze }.freeze
        end.freeze
      end

      # Group consecutive pokes into a single native call. Reading a staged
      # value settles combinational logic without sampling a rising edge.
      def poke(path, value)
        check_open!
        @inputs ||= ports('input').to_h { |name| [name, true] }
        key = path.to_s
        raise ArgumentError, "Unknown graph input #{key}" unless @inputs.key?(key)
        @pending[key] = Session.decimal(value)
        self
      end

      def peek(path)
        settle
        key = path.to_s
        decode(request(op: 'peek', outputs: [key])).fetch(key)
      end

      def evaluate
        advance(op: 'run', inputs: @pending, commit: false)
        self
      end

      def commit
        advance(op: 'run', inputs: @pending, commit: true)
        self
      end

      # Drain verification records without settling or committing staged inputs.
      def events
        request(op: 'events').map do |record|
          event = record.transform_keys(&:to_sym)
          event[:args] = event.fetch(:args).map { |value| value && Integer(value, 10) }
          event
        end
      end

      def snapshot
        settle
        request(op: 'snapshot')
      end

      def restore(snapshot)
        advance(op: 'restore', snapshot: snapshot)
        self
      end

      def reset
        advance(op: 'reset')
        self
      end

      def run(inputs: {}, commit: false, outputs: nil)
        entry = vector(inputs: inputs, commit: commit, outputs: outputs)
        entry[:inputs] = @pending.merge(entry[:inputs]) unless @pending.empty?
        decode(advance(op: 'run', **entry))
      end

      def vectors(entries)
        check_open!
        batch = entries.map { |entry| vector(**entry.transform_keys(&:to_sym)) }
        return [] if batch.empty?
        batch.first[:inputs] = @pending.merge(batch.first[:inputs])
        advance(op: 'vectors', vectors: batch).map { |values| decode(values) }
      end

      def step(inputs: {}, clocks: [:clock], cycles: 1, outputs: nil)
        result = advance(op: 'step', inputs: @pending.merge(Session.inputs(inputs)),
                         clocks: Array(clocks).map(&:to_s), cycles: cycles, outputs: outputs ? names(outputs) : [])
        outputs ? decode(result) : self
      end

      def batch(inputs:, rows:, outputs: nil, commit: false)
        data = rows.map { |row| row.map { |v| Session.decimal(v) } }
        settle
        request(op: 'batch', inputs: inputs.map(&:to_s), outputs: names(outputs), rows: data, commit: commit)
          .map { |row| row.map { |value| value && Integer(value, 10) } }
      end

      def write_memory(path, values, offset: 0)
        settle
        request(op: 'write_memory', path: path.to_s, offset: offset, values: values.map { |v| Session.decimal(v) })
        self
      end

      def read_memory(path, count: 1, offset: 0)
        settle
        request(op: 'read_memory', path: path.to_s, offset: offset, count: count).map { |v| v && Integer(v, 10) }
      end

      def write_register(path, value)
        settle
        request(op: 'write_register', path: path.to_s, value: Session.decimal(value))
        self
      end

      def read_register(path)
        settle
        value = request(op: 'read_register', path: path.to_s)
        value && Integer(value, 10)
      end

      private

      def settle
        evaluate unless @pending.empty?
      end

      def check_open!
        raise Error, 'Graph interpreter session is closed' if closed?
      end

      def request(payload)
        check_open!
        @library.request(@handle, payload)
      end

      def advance(payload)
        result = request(payload)
        @pending.clear
        result
      end

      def ports(direction)
        describe.fetch('signals').filter_map do |signal|
          signal.fetch('name') if signal.fetch('direction') == direction
        end
      end

      def names(outputs)
        return Array(outputs).map(&:to_s) if outputs
        @outputs ||= ports('output')
      end

      def vector(inputs: {}, commit: false, outputs: nil)
        {inputs: Session.inputs(inputs), commit: commit, outputs: names(outputs)}
      end

      def decode(values)
        values.transform_values { |v| v && Integer(v, 10) }
      end
    end
  end
end
