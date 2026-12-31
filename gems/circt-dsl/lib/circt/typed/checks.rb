# frozen_string_literal: true

module CIRCT
  module Typed
    class Definition
      %i[assert assume cover].each do |kind|
        define_method(kind) do |predicate, message = '', **options|
          check = coerce_value(predicate, bool)
          raise Error, "Expected #{kind} condition to be a bit" unless check.type.integer? && check.width == 1
          verification(kind, predicate: check.id, message: message, **options)
        end
      end

      def with_disable(condition)
        previous = @disable
        if condition.is_a?(Value)
          raise Error, 'Expected a one-bit disable' unless owned(condition).type.integer? && condition.width == 1
        elsif !%i[before_reset never reset].include?(condition)
          raise Error, "Unknown disable option #{condition.inspect}"
        end
        @disable = condition
        yield
      ensure
        @disable = previous
      end

      def disable(clock: self.clock, default: :reset)
        case option = @disable || default
        when :never then nil
        when :reset then reset.as_uint.as_bool if @current_reset || @klass.clocked?
        when :before_reset
          return unless @current_reset || @klass.clocked?
          @seen_reset ||= {}
          @seen_reset[[clock.id, reset.id]] ||= reset_disable(clock)
        else option
        end
      end

      # The reset history belongs to a clock domain. It must update even
      # when the first use appears inside a conditional verification block.
      def reset_disable(clock)
        previous = [@current, @branches]
        @current, @branches = @body, []
        asserted = reset.as_uint.as_bool
        seen = reg(unique('seen_reset'), bool, clock: clock, preset: false)
        seen <= seen | asserted
        !seen | asserted
      ensure
        @current, @branches = previous
      end
      private :reset_disable

      def stop(code = 0, **options)
        if code.is_a?(String)
          printf(code.gsub('%', '%%'), **options.except(:name))
          code = 0
        end
        raise Error, 'Invalid exit code' unless code.is_a?(Integer) && code.between?(0, 255)
        verification(:stop, code: code, **options)
      end

      def verification(kind, name: nil, clock: self.clock, enable: true, disable: nil, **fields)
        raise Error, 'Expected a verification clock' unless owned(clock).type.kind == :clock
        label = (name || "#{kind}_#{@checks.size}").to_s
        raise Error, "Invalid verification label #{label}" unless label.match?(/\A[a-zA-Z_]\w*\z/)
        raise Error, "Duplicate verification label #{label}" if @checks.any? { |s| s[:name] == label }
        active = guarded(enable)
        disable = self.disable(clock: clock) if disable.nil?
        active &= !coerce_value(disable, bool) unless disable.nil?
        @checks << {op: :verify, kind: kind, name: label, clock: clock.id, enable: active.id, loc: origin, layer: @active_layer, **fields}
        nil
      end

      def past(value, cycles = 1, init: nil, **options)
        shift_register(value, cycles, init: init, **options)
      end

      def rose(value) = value & !past(value, init: false)
      def fell(value) = !value & past(value, init: false)
      def stable(value, **opts) = value == past(value, **opts)
      def changed(value, **opts) = !stable(value, **opts)

      def assert_next(request, response, message = 'missing next-cycle response', **options)
        assert(!past(request, init: false) | response, message, **options)
      end

      # A matching response satisfies every overlapping open request. The
      # response window includes the triggering edge and the deadline edge.
      def assert_eventually(request, response, within:, message: 'response deadline expired', **options)
        raise Error, 'Invalid response window' unless within.is_a?(Integer) && within >= 0
        pending = request
        within.times { pending = reg_next(pending & !response, init: false) }
        assert(!pending | response, message, **options)
      end

      # Simulation-only construction. Compute every predicate, data word
      # and enable inside the selected hardware backend. Sampling registers
      # retain pre-edge values until the host has settled every clock, even
      # for events in nested, independently clocked modules.
      def observe_checks(items, body, descendants)
        observed = []
        append = lambda do |**op|
          id = items.length
          items << op
          id
        end
        port = lambda do |src, width, loc|
          name = :"circt_observe_#{items.length}"
          ty = {kind: :uint, width: width}
          id = append.call(op: :output, name: name, type: ty, loc: loc)
          body << {op: :connect, dst: id, src: src, loc: loc}
          [name, width]
        end
        descendants.each do |id, events|
          events.each do |event|
            pins = event[:pins].map do |pin, width|
              src = append.call(op: :field, arg: id, name: pin, loc: items[id][:loc])
              port.call(src, width, items[id][:loc])
            end
            observed << event.merge(name: "#{items[id][:name]}.#{event[:name]}", pins: pins)
          end
        end
        checks.each do |event|
          clk = event.fetch(:clock)
          loc = event.fetch(:loc)
          pins = [clk, event[:enable], event[:predicate], *event[:args]].compact.map.with_index do |src, i|
            width = @types.fetch(src).width
            raise Error, "Cannot observe zero-width event #{event[:name]}" unless width&.positive?
            value = append.call(op: :prim, name: :asUInt, args: [src], loc: loc)
            if i.positive?
              reg = append.call(op: :reg, name: :"circt_capture_#{items.length}", type: {kind: :uint, width: width},
                                clock: clk, loc: loc)
              body << {op: :connect, dst: reg, src: value, loc: loc}
              value = reg
            end
            port.call(value, width, loc)
          end
          observed << event.merge(pins: pins)
        end
        observed
      end
    end
  end
end
