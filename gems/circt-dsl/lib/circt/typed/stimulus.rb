# frozen_string_literal: true

module CIRCT
  module Typed
    class Failure < Error; end
    class Timeout < Failure; end

    module PortAccess
      def seed = @seed || 1
      def random = @random ||= Random.new(seed)
      def coverage = @coverage ||= Hash.new(0)
      def finished? = !!@finished
      def context = "#{backend} #{definition.name} cycle=#{cycle} seed=#{seed}"

      def configure_test(seed: 1, log: $stdout, timeout: nil, waves: nil)
        raise Error, 'Invalid simulation seed' unless seed.is_a?(Integer)
        raise Error, 'Invalid cycle timeout' if timeout && !(timeout.is_a?(Integer) && timeout.positive?)
        @seed, @log, @timeout, @waves = seed, log, timeout, waves
        @random = Random.new(seed)
        mark = lambda do |d, path|
          d.checks.each { |e| coverage[path + e[:name]] = 0 if e[:kind] == :cover }
          d.children.each { |id, child| mark.call(child, "#{path}#{d.items[id][:name]}.") }
        end
        mark.call(definition, '')
        self
      end

      def run_until_success(pin = :success, max_cycles:, clock: :clock)
        step_until(pin, true, max_cycles: max_cycles, clock: clock)
      end

      def enable_waves
        raise Error, 'Set waves: to a VCD destination before enabling it' unless @waves
        @waves.enabled = true
        self
      end

      def disable_waves
        @waves.enabled = false if @waves
        self
      end

      def peek_boolean(name)
        port, path = pin(name)
        type = port.type[*path]
        raise Error, "Expected a one-bit signal at #{name}" unless type.integer? && type.width == 1
        !peek(name).zero?
      end

      # Randomize data inputs in declaration order. Keep clocks and reset
      # pins under explicit test control, including on bidirectional bundles.
      def randomize_inputs(*names)
        implicit = names.empty?
        targets = implicit ? definition.ports.keys - %i[clock reset init] : names
        targets.each do |target|
          port, base = pin(target)
          found = false
          port.type[*base].each_leaf do |suffix, ty, _|
            path = base + suffix
            next unless ty.integer? && Typed.input_leaf?(port, path)
            data = ty.codes ? ty.codes.values.sample(random: random) : ty.cast(random.rand(1 << ty.width))
            write_leaf(port, path, data)
            found = true
          end
          raise Error, "Cannot randomize output or clock #{target}" unless implicit || found
        end
        self
      end

      def drive(values)
        values.each { |name, value| poke(name, value) }
        self
      end

      # Visit only the named leaves. An omitted invalid payload or a
      # backwards-facing ready bit must not be sampled as a side effect.
      def expect_partial(name, expected, message = nil)
        port, path = pin(name)
        ty = port.type[*path]
        return expect(name, expected, message) unless ty.aggregate?
        unless expected.is_a?(Hash) || expected.is_a?(Array)
          raise Error, "Expected aggregate fields at #{name}"
        end
        pairs = expected.is_a?(Hash) ? expected : expected.each_with_index.map { |v, i| [i, v] }
        pairs.each { |key, v| expect_partial([*Array(name), key], v, message) }
        self
      end

      def step_until(pin = nil, expected = 1, max_cycles:, clock: :clock, &condition)
        raise Error, 'Expected a non-negative step bound' unless max_cycles.is_a?(Integer) && max_cycles >= 0
        unless condition
          port, path = self.pin(pin)
          type = port.type[*path]
          expected = type.code(expected) unless type.aggregate?
          condition = ->(dut) { dut.peek(pin) == expected }
        end
        (max_cycles + 1).times do |i|
          return self if condition.call(self)
          step(*Array(clock)) if i < max_cycles
        end
        raise Timeout, "#{context} timed out waiting for #{pin || 'condition'} after #{max_cycles} cycles"
      end

      def run_until_finished(max_cycles:, clock: :clock)
        step_until(:finish, max_cycles: max_cycles, clock: clock, &:finished?)
      end

      def check_deadline
        raise Timeout, "#{context} simulation timeout" if @timeout && cycle >= @timeout
        raise Failure, "#{context} already finished" if finished?
      end

      def process_events(events)
        events.each do |event, values|
          label = event[:name]
          kind = event[:kind]
          case kind
          when :cover
            coverage[label] += 1 if values.first == 1
          when :printf
            data = values.each
            text = event[:message].gsub(/%[%bdhc]/) do |format|
              next '%' if format == '%%'
              number = data.next
              raise UnknownValue, "#{context} #{label} prints an undefined value" if number.nil?
              format == '%h' ? number.to_s(16) : format % number
            end
            (@log || $stdout).write(text)
          when :stop
            @finished = true
            raise Failure, "#{context} #{label} exit=#{event[:code]} at #{event[:loc].join(':')}" unless event[:code].zero?
          when :assert, :assume
            next if values.first == 1
            raise Failure, "#{context} #{kind} #{label} #{event[:message]} at #{event[:loc].join(':')}"
          else raise Error, "Unknown event #{kind}"
          end
        end
      end
    end
  end
end
