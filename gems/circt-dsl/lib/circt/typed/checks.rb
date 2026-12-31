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

      def printf(format, *values, **options)
        fields = format.scan(/%(?:%|[bdhxc])/).reject { |v| v == '%%' }
        if fields.size != values.size || format.gsub(/%(?:%|[bdhxc])/, '').include?('%')
          raise Error, 'Expected one printf argument for each %b, %d, %h, %x or %c'
        end
        args = values.map { |v| coerce_value(v).as_uint.id }
        verification(:printf, message: format.gsub('%x', '%h'), args: args, **options)
      end

      def stop(code = 0, **options)
        raise Error, 'Invalid exit code' unless code.is_a?(Integer) && code.between?(0, 255)
        verification(:stop, code: code, **options)
      end

      def verification(kind, name: nil, clock: self.clock, enable: true, disable: nil, **fields)
        raise Error, 'Expected a verification clock' unless owned(clock).type.kind == :clock
        label = (name || "#{kind}_#{@checks.size}").to_s
        raise Error, "Invalid verification label #{label}" unless label.match?(/\A[a-zA-Z_]\w*\z/)
        raise Error, "Duplicate verification label #{label}" if @checks.any? { |s| s[:name] == label }
        active = guarded(enable)
        disable = reset.as_uint.as_bool if disable.nil? && (@current_reset || @klass.clocked?)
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
