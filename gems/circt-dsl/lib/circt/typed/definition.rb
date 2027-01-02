# frozen_string_literal: true

module CIRCT
  module Typed
    # Ruby runs the generator. Items are ordered by construction, including
    # intermediate values. The compiler and reference evaluator consume the
    # resulting graph independently.
    class Definition
      include Types
      attr_reader :checks, :name, :params, :items, :values, :types, :ports, :body, :drivers, :children, :klass, :loc

      attr_reader :pin_aliases, :port_defaults, :state_registers, :state_defaults, :latches, :memory_data

      def initialize(klass, given, top_name: nil, ancestors: [], choices: {}, layers: nil, prefix: '',
                     memory_data: {}, bindings: {}, specializations: {})
        @bound_instances = bindings.transform_keys(&:to_sym)
        @specializations = specializations
        @memory_data = memory_data
        @state_registers, @state_defaults, @latches = {}, {}, {}
        @pin_aliases, @port_defaults = {}, {}
        @klass = klass
        @module_prefix = prefix
        @name = (top_name || (klass.external? ? klass.module_name : prefix + klass.module_name)).to_s
        @items, @types, @values, @body, @branches = [], [], [], [], []
        @names, @ports, @children, @drivers = {}, {}, {}, {}
        @checks = []
        @callbacks = {}
        @bounded_vectors = {}
        setup_services(choices, layers)
        @current = @body
        @unsized = {}
        @ancestors = ancestors
        context = klass.bind(given) { |key| self[key] }
        @params = context.params
        signature = [klass, @params]
        raise Error, "Recursive instantiation of #{name}" if ancestors.include?(signature)
        @ancestors = ancestors + [signature]
        @loc = klass.blocks.first&.source_location || klass._sequential_blocks.first&.block&.source_location ||
               klass.declarations.first&.loc
        klass.each_declaration(context, root: ancestors.empty?, origin: @loc) do |decl, type|
          # Generated modules can repeat the same scalar declaration.
          # Retain its first default without hiding incompatible types.
          if %i[input output wire].include?(decl.kind) && (pin = @names[decl.name])
            if !type.aggregate? && !pin.type.aggregate? && @items[pin.id][:op] == decl.kind
              next if pin.type.kind == type.kind && pin.type.compatible?(type) && pin.type.width == type.width
            end
            raise Error, "Duplicate name #{decl.name} at #{decl.loc.join(':')}"
          end
          declare(decl.kind, decl.name, type, **decl.options, loc: decl.loc, resolved: true)
          default = decl.options[:default]
          if !default.nil? && decl.kind == :input
            @port_defaults[decl.name] = context.default(default, type.width)
          end
        end
        declaration_count = @items.size
        declare_storage
        declare_instances
        @ordered_limit = @items.length
        declare_state if klass.sequential_defined?
        @ordered, @positions, @unwritten_reads = {}, {}, {}
        klass.blocks.each { |block| evaluate_block(&block) }
        @ordered = @positions = @unwritten_reads = nil
        finish_state if @edge_writes
        finish_latches
        if (fsm = klass._state_machine)
          at_source(fsm.origin) { declare_machine(fsm) }
        end
        connect_storage
        # Existing class-level unsigned pins and wires are tied low when
        # omitted entirely. A partial assignment must still cover all paths.
        unless klass.external? || klass.simulation_only?
          declaration_count.times do |id|
            next unless %i[wire output].include?(@items[id][:op]) && !@drivers.key?(id)
            next unless @types[id].kind == :uint && @types[id].width
            at_source(@items[id][:loc]) { connect(@values[id], 0) }
          end
        end
        raise Error, "Unknown instance bindings #{@bound_instances.keys}" unless @bound_instances.empty?
        infer_widths
        resolve_packed_feedback
        klass.interface&.validate!(self)
        validate_connections unless klass.simulation_only?
        infer_domains if @domains
        validate_selections if ancestors.empty?
      rescue Error => e
        # Preserve the user frame even for failures deep in a type helper.
        frame = e.backtrace_locations&.find { |f| !f.path.start_with?(SOURCE_PATH, '<internal:') }
        raise if !frame || e.message.include?("#{frame.path}:")
        raise e.class, "#{e.message} at #{frame.path}:#{frame.lineno}", e.backtrace
      end

      def evaluate_block(&block)
        @in_hardware_block = true
        instance_exec(&block)
      ensure
        @in_hardware_block = false
        @local_names = nil
      end

      def param(key) = @params.fetch(key.to_sym)
      def port_width(key) = self[key].width
      def reduce_or(value) = coerce_value(value).reduce_or
      def reduce_and(value) = coerce_value(value).reduce_and
      def reduce_xor(value) = coerce_value(value).reduce_xor
      def input_val(key) = self[key]
      def output_set(key, value) = connect(self[key], value)
      def each_bit(value)
        value.width.times { |i| yield value[i], i }
      end
      def [](name)
        key = name.to_sym
        return @local_names[key] if @local_names&.key?(key)
        return @names[key] if @names.key?(key)
        root, *path = @pin_aliases.fetch(key) { raise Error, "Unknown signal #{name}" }
        @names[key] = path.reduce(@names.fetch(root), :[])
      end
      def clock = @current_clock || self[:clock]
      def reset = @current_reset || self[:reset]

      def method_missing(method, *args, &block)
        return self[method] if args.empty? && !block && (@names.key?(method) || @pin_aliases.key?(method))
        return @params[method] if args.empty? && !block && @params.key?(method)
        super
      end

      def respond_to_missing?(method, priv = false) = @names.key?(method) || @pin_aliases.key?(method) || @params.key?(method) || super

      SOURCE_PATH = __dir__.freeze
      private_constant :SOURCE_PATH

      def origin
        return @current_origin if @current_origin
        # Most expressions need only a few frames. Walk deeper for helpers
        # without allocating a full backtrace for every hardware operation.
        offset = 2
        while offset < 22 && (frames = caller_locations(offset, 5))
          frames.each do |frame|
            next if frame.path.start_with?(SOURCE_PATH, '<internal:')
            return [frame.path, frame.lineno]
          end
          offset += 5
        end
        @loc
      end

      def dispatch_add(lhs, rhs)
        raise Error, "Recursive addition hook at #{origin.join(':')}" if @adding
        @adding = true
        begin
          at_source(origin) { owned(@klass.add(lhs, rhs)) }
        ensure
          @adding = false
        end
      end

      def add(type, direction: :source, root: nil, path: [], loc: origin, **item)
        id = @items.size
        value = Value.new(self, id, direction: direction, root: root, path: path)
        if item[:name] && !%i[field prim intrinsic].include?(item[:op])
          key = item[:name].to_sym
          unless key.to_s.match?(/\A[a-zA-Z_][\w$]*\z/) ||
                 (%i[input output].include?(item[:op]) && key.to_s.match?(/\A[a-zA-Z_][\w$-]*[?!]?\z/))
            raise Error, "Invalid name #{key} at #{loc.join(':')}"
          end
          if item[:op] == :instance && @ports.key?(key)
            raise Error, "Instance conflicts with port #{key} at #{loc.join(':')}"
          end
          raise Error, "Duplicate name #{key} at #{loc.join(':')}" if @names.key?(key)
          raise Error, "Conflicting flattened port #{key} at #{loc.join(':')}" if @pin_aliases.key?(key)
          @names[key] = value
          # Pins such as load, freeze and add can shadow Ruby or DSL methods.
          # Only the bare name inside generator code denotes the signal.
          if !%i[clock reset].include?(key) && (Definition.method_defined?(key) || Definition.private_method_defined?(key))
            define_singleton_method(key) do |*args, **options, &block|
              return self[key] if @in_hardware_block && args.empty? && options.empty? && !block
              super(*args, **options, &block)
            end
          end
        end
        item[:loc] = loc
        @items << item
        @unsized[id] = type if %i[input output reg wire].include?(item[:op]) && !type.width
        @types << type
        @values << value
        value
      end

      def declare(op, name, type, loc: origin, resolved: false, default: nil, clamp: false, **opts)
        raise Error, "Expected hardware type for #{name}" unless type.is_a?(Type)
        type = type.resolve(self) unless resolved
        if @without_io && %i[io flat_io input output].include?(op)
          raise Error, 'Cannot declare a port inside without_io'
        end
        return flat_io(type, **opts, loc: loc) if op == :flat_io
        if op == :io
          op = type.flipped? ? :input : :output
        elsif %i[input output].include?(op)
          # An explicit direction coerces every nested leaf. Use io to
          # preserve relative directions on ready/valid interfaces.
          type = type.passive
        end
        type = type.with(flip: false)
        return reg(name, type, **opts, loc: loc) if op == :reg
        raise Error, "Unexpected #{op} options #{opts.keys}" unless opts.empty?
        direction = { input: :source, output: :sink, wire: :duplex }.fetch(op)
        value = add(type, op: op, name: name.to_sym, type: type.wire_type, direction: direction, loc: loc)
        @ports[name.to_sym] = value if %i[input output].include?(op)
        if clamp
          raise Error, "Invalid vector length for #{name} at #{loc.join(':')}" unless type.length.positive?
          @bounded_vectors[value.id] = true
        end
        if type.aggregate?
          type.each_leaf do |path, _, _|
            key = [name, *path].join('_').to_sym
            raise Error, "Conflicting flattened port #{key} at #{loc.join(':')}" if @names.key?(key) || @pin_aliases.key?(key)
            @pin_aliases[key] = [name.to_sym, *path]
          end
        end
        connect(value, default) if op == :wire && !default.nil?
        value
      end

      def input(name, type) = declare(:input, name, type)
      def output(name, type) = declare(:output, name, type)
      def io(name, type) = declare(:io, name, type)

      # Expose a record's members as ports, keeping the directions of
      # nested fields relative to the enclosing record.
      def flat_io(type, prefix: '', loc: origin)
        raise Error, 'flat_io needs a bundle' unless type.is_a?(Type) && type.fields
        type.fields.to_h do |key, field|
          ty = type.flipped? ? field.flipped : field
          [key, declare(:io, :"#{prefix}#{key}", ty, loc: loc)]
        end.freeze
      end

      def without_io
        previous, @without_io = @without_io, true
        yield
      ensure
        @without_io = previous
      end

      def wire(name, type, default: nil)
        value = declare(:wire, name, type)
        connect(value, default) unless default.nil?
        value
      end

      def reg(name, type, init: nil, preset: nil, clock: self.clock, reset: nil, loc: origin)
        type = type.resolve(self)
        raise Error, 'Register clock must be Clock' unless owned(clock).type.kind == :clock
        opts = { clock: clock.id }
        if !init.nil?
          reset ||= self.reset
          raise Error, 'Invalid register reset' unless owned(reset).type.reset?
          initial = coerce_value(init, type, exact: true)
          check_types(type, initial.type)
          opts.merge!(init: initial.id, reset: reset.id)
        elsif reset
          raise Error, 'A register with reset requires an initial value'
        end
        unless preset.nil?
          raise Error, 'A preset needs a sized register' unless type.width
          opts[:preset] = type.each_leaf.map do |path, ty, _|
            value = path.reduce(preset) do |data, key|
              raise Error, "Missing preset field #{key}" unless data.respond_to?(:fetch)
              data.fetch(key) { raise Error, "Missing preset field #{key}" }
            end
            ty.check(value).to_s
          end
        end
        value = add(type, op: :reg, name: name.to_sym, type: type.wire_type, direction: :duplex, loc: loc, **opts)
        register_initial(value.id, opts[:init])
        value
      end

      def with_clock_and_reset(clk, rst, &block)
        previous = [@current_clock, @current_reset]
        @current_clock, @current_reset = clk, rst
        instance_exec(&block)
      ensure
        @current_clock, @current_reset = previous
      end

      def with_clock(clk, &block) = with_clock_and_reset(clk, @current_reset, &block)
      def with_reset(rst, &block) = with_clock_and_reset(@current_clock, rst, &block)

      def owned(value)
        raise Error, 'Expected an expression in this module' unless value.is_a?(Value) && value.owner.equal?(self)
        value
      end

      def check_types(a, b)
        raise Error, "Cannot connect #{b.inspect} to #{a.inspect}" unless a.compatible?(b)
      end

      def lit(value, type: nil, width: nil, signed: nil)
        unless type || value.is_a?(Integer) || value.equal?(true) || value.equal?(false)
          raise Error, "Expected a two-state integer or boolean, got #{value.inspect} at #{origin.join(':')}"
        end
        if !type && signed.nil? && width && value.is_a?(Integer)
          type = uint(width)
          value = type.cast(value)
        end
        type ||= if value.equal?(true) || value.equal?(false)
                   bool
                 elsif signed || (signed.nil? && value.negative?)
                   sint(width || value.bit_length + 1)
                 else
                   uint(width || [value.bit_length, 1].max)
                 end
        type = type.resolve(self)
        if type.aggregate?
          items = type.keys.to_a
          unless (value.is_a?(Array) && value.size == items.size) ||
                 (value.is_a?(Hash) && (value.keys - items).empty? && (items - value.keys).empty?)
            raise Error, "Literal does not match #{type.inspect}"
          end
          result = wire(unique('literal'), type.passive)
          items.each_with_index { |key, i| connect(result[key], value.fetch(value.is_a?(Array) ? i : key)) }
          return result
        end
        integer = type.code(value)
        type = type.with(width: [integer.bit_length + (type.signed? ? 1 : 0), 1].max) unless type.width
        type.check(integer)
        add(type, op: :literal, type: type.wire_type, value: integer.to_s)
      end

      def unique(base) = :"_#{base}_#{@items.size}"

      def coerce_value(value, hint = nil, exact: false)
        value = value.otherwise(0) if value.is_a?(Value::Guard)
        value = value.else_val(0) if value.is_a?(ExpressionChoices)
        return owned(value) if value.is_a?(Value)
        if hint && (hint.aggregate? || exact || hint.kind == :enum || (hint.kind == :bool && [0, 1, true, false].include?(value)))
          return lit(value, type: hint)
        end
        if hint && !hint.signed? && value.is_a?(Integer) && value.negative?
          return lit(value, width: [value.bit_length, 1].max)
        end
        lit(value, signed: hint&.signed?)
      end

      def prim(op, type, *args, params: [], signed: false)
        expr = {op: :prim, name: op, args: args.map { |v| source_value(v).id }, params: params, signed: signed}
        type = type.with(width: inferred_primitive_width(expr)) unless type.width
        add(type, **expr)
      end

      def local(name, value, width: nil)
        value = value.is_a?(Value) ? source_value(value) : lit(value, width: width || (@sequential ? 8 : nil))
        value = value.resize(width) if width
        key = name.to_sym
        if @names.key?(key)
          # A local can temporarily shadow a wire in one block. The
          # underlying declaration remains the destination in other blocks.
          @local_names ||= {}
          @local_names[key] = add(value.type, op: :node, arg: value.id, name: unique(key))
        else
          add(value.type, op: :node, arg: value.id, name: key)
        end
      end

      def select_member(value, key)
        type = value.type
        if key.is_a?(Value)
          owned(key)
          raise Error, 'Dynamic indices require an unsigned index and a vector' unless type.kind == :vec && %i[uint bool].include?(key.type.kind)
          raise Error, 'Cannot index an empty vector' if type.length.zero?
          # A single lane has no address bits. Keep it a static selection
          # so a dynamic write also counts as driving the entire vector.
          return select_member(value, 0) if type.length == 1
          if @bounded_vectors.key?(value.root)
            key = source_value(key)
            key = typed_mux(key >= type.length, type.length - 1, key) if (1 << key.width) > type.length
          end
          key = key.resize((type.length - 1).bit_length)
          expr = { op: :index, by: key.id }
          selected = type.element
        elsif type.kind == :vec
          raise Error, 'Expected a vector index' unless key.is_a?(Integer)
          key = key.clamp(0, type.length - 1) if @bounded_vectors.key?(value.root)
          expr = { op: :at, index: key }
          selected = type[key]
        else
          key = type.kind == :mixed_vec && key.is_a?(Integer) ? :"_#{key}" : key.to_sym
          expr = { op: :field, name: key }
          selected = type[key]
        end
        direction = value.direction
        direction = { sink: :source, source: :sink, duplex: :duplex }.fetch(direction) if selected.flipped?
        add(selected.with(flip: false), root: value.root, path: value.path + [key], direction: direction, arg: value.id, **expr)
      end
    end
  end
end
