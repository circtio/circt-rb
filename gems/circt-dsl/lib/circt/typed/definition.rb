# frozen_string_literal: true

module CIRCT
  module Typed
    # Ruby runs the generator. Items are ordered by construction, including
    # intermediate values. The compiler and reference evaluator consume the
    # resulting graph independently.
    class Definition
      include Types
      attr_reader :checks, :name, :params, :items, :values, :types, :ports, :body, :drivers, :children, :klass, :loc

      attr_reader :pin_aliases, :port_defaults, :state_registers, :latches, :memory_data

      def initialize(klass, given, top_name: nil, ancestors: [], choices: {}, layers: nil, prefix: '',
                     memory_data: {}, specializations: {})
        @specializations = specializations
        @memory_data = memory_data
        @state_registers, @latches, @pin_aliases, @port_defaults = {}, {}, {}, {}
        @klass = klass
        @module_prefix = prefix
        @name = (top_name || (klass.external? ? klass.module_name : prefix + klass.module_name)).to_s
        @items, @types, @values, @body, @branches = [], [], [], [], []
        @names, @ports, @children, @drivers = {}, {}, {}, {}
        @checks = []
        setup_services(choices, layers)
        @current = @body
        @unsized = {}
        @ancestors = ancestors
        bindings = klass.bind(given)
        @params = bindings.params
        signature = [klass, @params]
        raise Error, "Recursive instantiation of #{name}" if ancestors.include?(signature)
        @ancestors = ancestors + [signature]
        @loc = klass.blocks.first&.source_location || klass.declarations.first&.loc
        if klass.clocked?
          declare(:input, :clock, clock_type, loc: @loc)
          declare(:input, :reset, klass.reset_kind || (ancestors.empty? ? bool : reset_type), loc: @loc)
        end
        klass.declarations.each do |decl|
          type = decl.resolve(bindings)
          # Generated modules can redeclare a scalar pin. The first binding
          # determines that pin's type throughout the entire definition.
          if %i[input output].include?(decl.kind) && (pin = @ports[decl.name])
            next if !type.aggregate? && !pin.type.aggregate? && @items[pin.id][:op] == decl.kind
          end
          declare(decl.kind, decl.name, type, **decl.options, loc: decl.loc, resolved: true)
          default = decl.options[:default]
          if !default.nil? && decl.kind == :input
            @port_defaults[decl.name] = bindings.default(default, type.width)
          end
        end
        declare_storage
        klass.blocks.each { |block| instance_exec(&block) }
        connect_storage
        infer_widths
        klass.interface&.validate!(self)
        validate_connections unless klass.simulation_only?
        infer_domains if @domains
        validate_selections if ancestors.empty?
      rescue Error => e
        # Preserve the user frame even for failures deep in a type helper.
        frame = e.backtrace_locations&.find { |f| !f.path.start_with?(__dir__) }
        raise if !frame || e.message.include?("#{frame.path}:")
        raise e.class, "#{e.message} at #{frame.path}:#{frame.lineno}", e.backtrace
      end

      def param(key) = @params.fetch(key.to_sym)
      def [](name)
        key = name.to_sym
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

      def origin
        return @current_origin if @current_origin
        # Skip SDK frames, but keep calls inside helpers in the user's own file.
        caller_locations(2, 20).each do |frame|
          next if frame.path.start_with?(__dir__)
          return [frame.path, frame.lineno]
        end
        @loc
      end

      def dispatch_add(lhs, rhs)
        raise Error, "Recursive addition hook at #{origin.join(':')}" if @adding
        @adding = true
        begin
          owned(@klass.add(lhs, rhs))
        ensure
          @adding = false
        end
      end

      def add(type, direction: :source, root: nil, path: [], loc: origin, **item)
        id = @items.size
        value = Value.new(self, id, direction: direction, root: root, path: path)
        if item[:name] && !%i[field prim intrinsic].include?(item[:op])
          key = item[:name].to_sym
          raise Error, "Invalid name #{key}" unless key.to_s.match?(/\A[a-zA-Z_]\w*\z/)
          raise Error, "Duplicate name #{key}" if @names.key?(key)
          raise Error, "Duplicate flattened port #{key} at #{loc.join(':')}" if @pin_aliases.key?(key)
          @names[key] = value
          # Private Kernel names such as load and select are common pins.
          # Keep the original Ruby method for calls that take arguments.
          if Kernel.private_instance_methods.include?(key)
            define_singleton_method(key) do |*args, &block|
              args.empty? && !block ? @names.fetch(key) : super(*args, &block)
            end
          end
        end
        @items << item.merge(loc: loc)
        @unsized[id] = type if %i[input output reg wire].include?(item[:op]) && !type.width
        @types << type
        @values << value
        value
      end

      def declare(op, name, type, loc: origin, resolved: false, default: nil, **opts)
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
        if type.aggregate?
          type.each_leaf do |path, _, _|
            key = [name, *path].join('_').to_sym
            raise Error, "Duplicate flattened port #{key} at #{loc.join(':')}" if @names.key?(key) || @pin_aliases.key?(key)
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

      def instance(name, generator, **params)
        raise Error, 'Expected a typed component class' unless generator.is_a?(Class) && generator <= Component
        child = child_definition(generator, params)
        # A child's inputs are sinks when viewed through its instance.
        fields = child.ports.transform_values { |v| v.direction == :source ? v.type.flipped : v.type }
        inst = add(bundle(**fields), name: name.to_sym, op: :instance, module: child.name)
        @children[inst.id] = child
        if generator.clocked?
          connect(inst[:clock], clock)
          connect(inst[:reset], reset)
        end
        inst
      end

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
        return owned(value) if value.is_a?(Value)
        if hint && (hint.aggregate? || exact || %i[bool enum].include?(hint.kind))
          return lit(value, type: hint)
        end
        lit(value, signed: hint&.signed?)
      end

      def prim(op, type, *args, params: [], signed: false)
        expr = {op: :prim, name: op, args: args.map { |v| owned(v).id }, params: params, signed: signed}
        type = type.with(width: inferred_primitive_width(expr)) unless type.width
        add(type, **expr)
      end

      def local(name, value)
        add(owned(value).type, op: :node, arg: value.id, name: name.to_sym)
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
          key = key.resize((type.length - 1).bit_length)
          expr = { op: :index, by: key.id }
          selected = type.element
        elsif type.kind == :vec
          raise Error, 'Expected a vector index' unless key.is_a?(Integer)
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

      def native_graph(monitors: nil)
        modules, layers = [], {}
        insert = lambda do |mod|
          if mod.klass.simulation_only?
            callback = mod.klass.simulation_callback
            raise Unsupported, "#{mod.name} has a simulation-only #{callback.name} callback at #{callback.source_location.join(':')}"
          end
          items = mod.items.dup
          descendants = {}
          mod.children.each do |id, child|
            child_name, monitors_for_child = insert.call(child)
            items[id] = items[id].merge(module: child_name)
            descendants[id] = monitors_for_child
          end
          unless monitors
            mod.variants.each do |id, (option, alternatives)|
              mapping = alternatives.transform_values { |variant| insert.call(variant).first }
              items[id] = items[id].merge(op: :choice, option: option, choices: mapping)
            end
          end
          mod.layers.each do |path, style|
            raise Error, "Conflicting layer declarations for #{path}" if layers.key?(path) && layers[path] != style
            layers[path] = style
          end
          body = mod.body.dup
          observed = []
          if monitors
            observed = mod.observe_checks(items, body, descendants)
          else
            body.concat(mod.check_statements)
          end
          data = mod.module_options.merge(items: items, body: body, loc: mod.loc)
          data.delete(:tests) if monitors
          name = mod.name
          if !mod.equal?(self)
            match = modules.find { |m| m[:generator] == name && data.all? { |k, v| m[k] == v } }
            next [match[:name], observed] if match
            suffix = 0
            while name == self.name || modules.any? { |m| m[:name] == name }
              suffix += 1
              name = "#{mod.name}_#{suffix}"
            end
          end
          modules << data.merge(name: name, generator: mod.name)
          [name, observed]
        end
        _, observations = insert.call(self)
        modules.each { |m| m.delete(:generator) }
        monitors&.concat(observations)
        graph = { format: 'circt.construction.v2', top: name, modules: modules }
        graph[:layers] = layers.map { |path, style| {name: path, style: style} } unless layers.empty?
        graph
      end
    end
  end
end
