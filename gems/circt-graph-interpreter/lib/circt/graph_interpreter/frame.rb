# frozen_string_literal: true

require_relative 'memory'

module CIRCT
  module GraphInterpreter
    # One Rust session for the entire hierarchy. Each child component is a
    # view of that session, including its live wires, registers and RAM.
    class Frame
      include Typed::StorageSnapshot
      attr_reader :definition, :children, :banks, :observers

      def initialize(definition, root = self, prefix = '')
        @definition, @root, @prefix = definition, root, prefix
        if root.equal?(self)
          @monitors, @levels, @observers = [], {}, []
          @session = GraphInterpreter.open(definition, monitors: @monitors)
          @pending, @cache = {}, {}
          @outputs = output_names
        else
          @session, @observers = root.session, root.observers
        end
        @banks = definition.storage_ids.values.to_h do |id|
          bank = Memory.new(self, path(id), definition.items.fetch(id).fetch(:depth))
          [id, bank]
        end
        @children = definition.children.to_h do |id, child|
          [id, Frame.new(child, root, "#{path(id)}.")]
        end
      end

      def backend = :graph
      def close = @session.close
      def clear = @root.cache.clear

      def component=(_component)
        # All generator behavior runs in Rust, without host callbacks.
      end

      def initialize_clocks
        @monitors.each do |event|
          clock = event[:pins].first.first.to_s
          @levels[clock] ||= @session.peek(clock) || 0
        end
      end

      def drive(id, suffix, value)
        @pending[path(id, suffix)] = value
        clear
      end

      def read(id, suffix = [])
        @root.signal(path(id, suffix))
      end

      # Direct storage access must see the current reset level, including
      # in a child. Leave any rising edge available to commit.
      def storage
        @root.settle
        @session
      end

      def register(name)
        storage.read_register(path(definition.state_registers.fetch(name).id))
      end

      def set_register(name, value)
        reg = definition.state_registers.fetch(name)
        storage.write_register(path(reg.id), reg.type.cast(value))
        clear
      end

      def advance(commit)
        @root.sample(commit)
      end

      protected

      attr_reader :session, :cache

      def settle
        sample(false) unless @pending.empty?
      end

      def signal(key)
        raise Error, 'Graph interpreter session is closed' if @session.closed?
        settle
        @cache.fetch(key) { @cache[key] = @session.peek(key) }
      end

      def sample(commit)
        if commit && !@monitors.empty?
          # A generated clock can change as a result of this very edge.
          # Inspect it before the edge and the captured predicate and
          # arguments after the edge, together in one native request.
          clocks, @cache = @session.vectors([
            {inputs: @pending, outputs: @levels.keys},
            {commit: true, outputs: @outputs}
          ])
        else
          clocks = @cache = @session.run(inputs: @pending, commit: commit, outputs: @outputs)
        end
        @pending.clear
        return [] if @monitors.empty?

        events = @monitors.filter_map do |event|
          clock, enable, *data = event[:pins].map { |pin, _| pin.to_s }
          next unless commit && clocks.fetch(clock) == 1 && @levels.fetch(clock) == 0 && @cache.fetch(enable) == 1
          [event, data.map { |key| @cache.fetch(key) }]
        end
        @levels.each_key do |clock|
          value = clocks.fetch(clock)
          @levels[clock] = value if commit || value == 0
        end
        events
      end

      private

      def path(id, suffix = [])
        @prefix + [definition.items.fetch(id).fetch(:name), *suffix].join('.')
      end

      def output_names
        names = []
        definition.ports.each_value do |port|
          port.type.each_leaf do |suffix, _, _|
            names << path(port.id, suffix) unless Typed.input_leaf?(port, suffix)
          end
        end
        @monitors.each { |event| event[:pins].each { |pin, _| names << pin.to_s } }
        names
      end
    end
  end
end
