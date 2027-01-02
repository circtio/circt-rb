# frozen_string_literal: true

module CIRCT
  # Wires expose the hardware to host code, debuggers and event-driven
  # testbenches. Each instance gets a view of its simulator's state.
  class Component
    attr_reader :name, :definition, :cycle, :inputs, :outputs, :internal_signals, :subcomponents

    def self.connect(source, dest)
      source.on_change { |value| dest.set(value) }
      dest.set(source.value)
      dest.driver = source
      source.add_sink(dest)
    end

    def initialize(name = nil, choices: {}, layers: nil, **parameters)
      definition = @definition || self.class.elaborate(choices: choices, layers: layers, **parameters)
      backend = @simulation_backend
      # Some peripherals expose a software model through .new and a
      # separate hardware implementation when elaborated into a design.
      if method(:propagate).owner != Component
        if backend == :graph
          raise Typed::Unsupported, 'Ruby propagate callback requires :ruby. Use elaborate.simulate for its hardware.'
        end
        backend ||= :ruby
        @published = {}
      end
      initialize_definition(@simulation_name || name || definition.name, definition, backend: backend)
    end

    def initialize_simulation(definition, backend, instance_name = nil)
      unless self.class.simulation_only?
        return initialize_definition(definition.name, definition, backend: backend)
      end

      # A host-only device owns state outside the graph. Run its constructor
      # exactly once, reusing the already elaborated port declarations.
      @definition = definition
      @simulation_backend = backend
      @simulation_name = instance_name
      initialize
    end
    private :initialize_simulation

    def initialize_definition(name, definition, frame = nil, backend: nil)
      @name, @definition, @cycle = name, definition, 0
      @frame = frame || Sim.interactive_frame(definition, backend)
      @frame.component = self
      @inputs, @outputs, @internal_signals, @subcomponents = {}, {}, {}, {}
      @output_pins = {}
      # Parameters belong to the definition. A generator may legitimately
      # call its parameters inputs, outputs or cycle.
      definition.ports.each do |key, port|
        port.type.each_leaf do |path, leaf, _|
          pin = path.empty? ? key : [key, *path].join('_').to_sym
          source = Typed.input_leaf?(port, path)
          if frame
            pins = source ? @inputs : @outputs
            pins[pin] = Sim::FrameWire.new("#{@name}.#{pin}", width: leaf.width, frame: frame, id: port.id, path: path)
          elsif source
            input(pin, width: leaf.width).on_change do |value|
              @frame.drive(port.id, path, leaf.cast(value.to_i))
            end
          else
            wire = output(pin, width: leaf.width)
            @output_pins[pin] = [wire, port.id, path] if definition.drivers.key?(port.id)
          end
        end
      end
      definition.items.each_with_index do |item, id|
        next unless item[:op] == :wire
        value = definition.values.fetch(id)
        next if value.type.aggregate?
        key = item.fetch(:name)
        @internal_signals[key] = Sim::FrameWire.new("#{@name}.#{key}", width: value.width, frame: @frame, id: id)
      end
      initialize_memories
      @frame.children.each do |id, child|
        key = definition.items.fetch(id).fetch(:name)
        child_name = "#{name}.#{key}"
        component = child.definition.klass.allocate
        if child.definition.klass.simulation_only?
          # A host device must run its own constructor and own writable
          # wires. A hardware child is a view into its parent's simulation.
          component.send(:initialize_simulation, child.definition, :ruby, child_name)
          child.attach_device(component)
        else
          component.send(:initialize_definition, child_name, child.definition, child)
        end
        @subcomponents[key] = component
        instance_variable_set(:"@#{key}", component) unless instance_variable_defined?(:"@#{key}")
      end
      setup_ports
      @frame.initialize_clocks unless frame
    end
    private :initialize_definition

    def setup_ports
    end

    def input(key, width: 1)
      @inputs[key] = Sim::Wire.new("#{@name}.#{key}", width: width)
    end

    def output(key, width: 1)
      @outputs[key] = Sim::Wire.new("#{@name}.#{key}", width: width)
    end

    def signal(key, width: 1)
      @internal_signals[key] = Sim::Wire.new("#{@name}.#{key}", width: width)
    end

    # Hosts can attach behavioral peripherals after constructing a testbench.
    # These are separate live devices and have no synthesizable definition.
    def add_subcomponent(key, component)
      raise ArgumentError, "Duplicate instance #{key}" if @subcomponents.key?(key)
      (@peripherals ||= []) << component
      @subcomponents[key] = component
    end

    def resolve_wire(ref)
      if ref.is_a?(Array)
        instance, key = ref
        return @subcomponents.fetch(instance).resolve_wire(key)
      end
      @inputs[ref] || @outputs[ref] || @internal_signals[ref]
    end

    def backend = @frame.backend
    def close = @frame.close
    def set_input(pin, value) = @inputs.fetch(pin).set(value)

    # A direct read can see a preset or a new combinational result before
    # the first sample. Keep wire snapshots for the event-driven scheduler.
    def get_output(pin)
      entry = @output_pins[pin]
      return @outputs.fetch(pin).get if !entry || @published&.key?(pin)

      wire, id, path = entry
      (@frame.read(id, path) || 0) & ((1 << wire.width) - 1)
    end

    def in_val(pin) = @inputs.fetch(pin).get
    def out_set(pin, value)
      @published[pin] = true if @published && @outputs.key?(pin)
      (@outputs[pin] || @internal_signals.fetch(pin)).set(value)
    end
    def read_reg(key) = @frame.register(key)
    def write_reg(key, value) = @frame.set_register(key, value)
    def storage_snapshot
      raise Typed::Unsupported, 'Cannot compile dynamically attached peripherals' if @peripherals
      @frame.storage_snapshot
    end

    def initialize_memories
      @_memory_arrays = definition.storage_ids.transform_values { |id| @frame.banks.fetch(id) }
      @_memory_arrays.each do |key, bank|
        instance_variable_set(:"@#{key}", bank) unless instance_variable_defined?(:"@#{key}")
      end
    end

    def mem_read(key, address)
      words = @_memory_arrays.fetch(key)
      address.between?(0, words.size - 1) ? words[address] || 0 : 0
    end

    def mem_write(key, address, data, width)
      words = @_memory_arrays.fetch(key)
      return unless address.between?(0, words.size - 1)
      words[address] = data & ((1 << width) - 1)
      @frame.clear
    end

    def write_leaf(port, path, value)
      key = definition.items.fetch(port.id)[:name]
      key = [key, *path].join('_').to_sym unless path.empty?
      @inputs.fetch(key).set(value)
    end

    def read_leaf(port, path)
      if @published
        key = definition.items.fetch(port.id).fetch(:name)
        key = [key, *path].join('_').to_sym unless path.empty?
        return @outputs.fetch(key).get if @published.key?(key)
      end
      @frame.read(port.id, path)
    end
    # A host callback owns its output wires and can have side effects. An
    # observational evaluation must neither call it nor overwrite its pins.
    def evaluate = @published ? self : sample(false)

    # Clocked callbacks detect their own edges and must see both levels.
    def drive_clock_low = @published ? propagate : evaluate
    private :drive_clock_low

    def commit
      return sample(true) unless @published

      # A directly constructed host model owns its transition. A callback
      # that delegates to super already advances the shell's cycle counter.
      check_deadline
      previous = @cycle
      propagate
      if @cycle == previous
        @cycle += 1
        @waves&.capture(self)
      end
      self
    end

    def propagate
      sample(true)
    end

    # Publish combinational data without advancing a clock or peripheral.
    def settle_outputs
      @output_pins.each_value do |wire, id, path|
        wire.set(@frame.read(id, path) || 0)
      end
    end

    def sample(commit)
      check_deadline if commit
      events = @frame.advance(commit)
      @cycle += 1 if commit
      settle_outputs
      @frame.observers.each(&:refresh)
      @peripherals&.each(&:propagate)
      @waves&.capture(self)
      process_events(events) unless events.empty?
      self
    end

    def inspect
      "#<#{self.class.name} #{@name} cycle=#{@cycle}>"
    end
  end
end
