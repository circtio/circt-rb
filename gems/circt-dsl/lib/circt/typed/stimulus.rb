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

      def drive(values)
        values.each { |name, value| poke(name, value) }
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
