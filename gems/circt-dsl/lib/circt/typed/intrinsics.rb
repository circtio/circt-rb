# frozen_string_literal: true

module CIRCT
  module Typed
    class Definition
      def intrinsic(name, *operands, returns: nil, parameters: {})
        raise Error, 'Expected a hardware result type' unless returns.nil? || returns.is_a?(Type)
        type = returns&.resolve(self)
        args = operands.map { |operand| owned(operand).id }
        @special << name unless @inside_contract
        result = add(type, op: :intrinsic, name: name, args: args,
                     parameters: parameters, type: type&.wire_type)
        result if type
      end

      # IsX matches an entirely unknown word. Reduction propagates any
      # single X or Z to a one-bit X in a four-state RTL simulator.
      def is_x(data) = intrinsic(:circt_isX, data, returns: bool)
      def is_unknown(data) = is_x(owned(data).as_uint.reduce_xor)
      def size_of(data) = intrinsic(:circt_sizeof, data, returns: uint(32))
      def clock_gate(clk, enable) = intrinsic(:circt_clock_gate, clk, enable, returns: clock_type)

      def plusarg_test(format)
        intrinsic(:circt_plusargs_test, returns: bool, parameters: {FORMAT: format})
      end

      def plusarg_value(type, format, default: nil)
        ret = bundle(found: bool, result: type)
        result = intrinsic(:circt_plusargs_value, returns: ret, parameters: {FORMAT: format})
        default.nil? ? result : mux(result.found, result.result, default)
      end

      def dpi(function, *inputs, returns: nil, enable: true, clock: nil, input_names: nil, output_name: nil)
        raise Error, 'Void DPI calls must be clocked' unless returns || clock
        names = [function, *input_names, output_name].compact
        raise Error, 'Invalid DPI identifier' unless names.all? { |n| n.to_s.match?(/\A[A-Za-z_]\w*\z/) }
        raise Error, 'DPI input names do not match operands' if input_names && input_names.size != inputs.size
        if clock && owned(clock).type.kind != :clock
          raise Error, 'Expected a DPI clock'
        end
        params = {functionName: function.to_s, isClocked: clock ? 1 : 0}
        params[:inputNames] = input_names.join(';') if input_names
        params[:outputName] = output_name.to_s if output_name
        intrinsic(:circt_dpi_call, *[clock, guarded(enable), *inputs].compact, returns: returns, parameters: params)
      end

      def mux_cell(sel, *choices)
        raise Error, 'A mux cell needs two or four inputs' unless [2, 4].include?(choices.size)
        result = choices.map(&:type).reduce { |a, b| common_type(a, b) }
        unless sel.type.width == (choices.size == 2 ? 1 : 2) && !sel.type.signed?
          raise Error, 'Mux cell selector width must match the number of inputs'
        end
        intrinsic(:"circt_mux#{choices.length}cell", sel, *choices, returns: result)
      end

      # A contract binds the result inside its own lexical region. Keep
      # temporary values private and reject accidental drives in a contract.
      def contract(value, name: unique('contract'), &block)
        raise Error, 'Expected a formal contract block' unless block
        @special << :contract
        result = add(owned(value).type, op: :contract, name: name, arg: value.id)
        outside = [@items, @values, @types, @names, @current, @inside_contract]
        @items, @values, @types, @names, @current = @items.dup, @values.dup, @types.dup, @names.dup, []
        @inside_contract = true
        begin
          instance_exec(result, &block)
          raise Error, 'Use requires and ensures in a contract' unless @current.empty?
          region = @items.drop(result.id + 1)
          unless region.any? { |item| item[:op] == :intrinsic && item[:name] == :circt_verif_ensure }
            raise Error, 'A contract needs at least one guarantee'
          end
          @items.fetch(result.id)[:items] = region
        ensure
          @items, @values, @types, @names, @current, @inside_contract = outside
        end
        result
      end

      def requires(condition)
        raise Error, 'Use requires within a contract' unless @inside_contract
        intrinsic(:circt_verif_require, condition)
      end

      def ensures(condition)
        raise Error, 'Use ensures within a contract' unless @inside_contract
        intrinsic(:circt_verif_ensure, condition)
      end

      def ltl(signal) = Temporal.new(self, owned(signal))

      def property_disable(domain)
        return @disable if @disable.is_a?(Value)
        return if @disable == :never || !domain.is_a?(Value) || (@current_reset.nil? && !@klass.clocked?)
        return reset if @disable == :reset
        @property_history ||= {}
        @property_history[[domain.id, reset.id]] ||= !intrinsic(:circt_has_been_reset, domain, reset, returns: bool)
      end
      private :property_disable

      %i[assert assume cover].each do |kind|
        define_method(:"#{kind}_property") do |prop, enable: nil, name: nil, clock: nil|
          prop = ltl(prop) unless prop.is_a?(Temporal)
          signal = owned(prop.signal)
          op = @items.fetch(signal.id)
          if op[:op] == :intrinsic && op[:name] == :circt_ltl_clock
            domain = @values.fetch(op.fetch(:args).last)
            raise Error, 'Property clock already specified' if clock && clock.id != domain.id
          elsif (domain = clock || @current_clock || (@klass.clocked? && self.clock))
            signal = prop.clocked_by(domain).signal
          end
          guard = prop.disable || property_disable(domain)
          enable = coerce_value(enable, bool) unless enable.nil?
          if guard
            allowed = !guard.as_uint.as_bool
            enable = enable ? allowed & enable : allowed
          end
          intrinsic(:"circt_verif_#{kind}", *[signal, enable].compact, parameters: name ? {label: name.to_s} : {})
        end
      end
    end

    # The sequence and property operations lower to the CIRCT LTL dialect.
    # Bounded executable checks for cycle simulation live in checks.rb.
    class Temporal
      include Types
      attr_reader :signal, :disable
      def initialize(owner, signal, disable = nil)
        @owner, @signal, @disable = owner, signal, disable
      end

      def apply(name, *args, **params)
        if args.any? { |a| a.is_a?(Temporal) && a.disable }
          raise Error, 'Apply disable_iff to the complete property'
        end
        operands = args.map { |a| a.is_a?(Temporal) ? a.signal : a }
        result = @owner.intrinsic(:"circt_ltl_#{name}", signal, *operands, returns: bool, parameters: params.compact)
        Temporal.new(@owner, result, @disable)
      end

      def delay(n, length: 0)
        interval(n, length)
        apply(:delay, delay: n, length: length)
      end

      def delay_range(min, max) = delay(min, length: max - min)
      def delay_at_least(n) = delay(n, length: nil)
      def repeat_range(min, max) = repeat(min, more: max - min)
      def repeat_at_least(n) = repeat(n, more: nil)
      %i[repeat goto_repeat non_consecutive_repeat].each do |op|
        define_method(op) do |base, more: 0|
          interval(base, more, minimum: op == :repeat ? 1 : 0)
          apply(op, base: base, more: more)
        end
      end

      def past(n = 1, clock: nil)
        interval(n, 0)
        apply(:past, *[clock].compact, delay: n)
      end
      def &(other) = apply(:and, other)
      def |(other) = apply(:or, other)
      def ! = apply(:not)
      def intersect(other) = apply(:intersect, other)
      def until_(other) = apply(:until, other)
      def concat(other) = apply(:concat, other)
      def implies(other) = apply(:implication, other)
      def eventually = apply(:eventually)
      def always = !(!self).eventually
      def implies_next(other) = concat(@owner.ltl(@owner.lit(true)).delay(1)).implies(other)
      def clocked_by(clock) = apply(:clock, clock)
      def disable_iff(cond) = Temporal.new(@owner, signal, @owner.owned(cond))

      private

      def interval(start, span, minimum: 0)
        unless start.is_a?(Integer) && start >= minimum && (span.nil? || (span.is_a?(Integer) && span >= 0))
          raise Error, 'Invalid temporal interval'
        end
      end
    end
  end
end
