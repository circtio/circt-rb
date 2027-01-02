# frozen_string_literal: true

require_relative 'taps'

module CIRCT
  module IP
    # The transition receives and returns a UInt. A reseed on the same edge
    # as an increment has priority, with the optional step applied to it.
    class PRNG < CIRCT::Component
      clocked!
      parameter :width, default: 16
      parameter :seed, default: 1
      parameter :step, default: 1
      parameter :update_seed, default: false
      parameter :transition, default: nil
      input :increment, bool
      input :reseed, -> { valid_io(uint(param(:width))) }
      output :value, uint(:width)
      behavior do
        bits = param(:width)
        raise Typed::Error, 'Expected positive generator width and step' unless bits.positive? && param(:step).positive?
        delta = param(:transition)
        raise Typed::Error, 'Provide a generator transition' unless delta.respond_to?(:call)
        advance = lambda do |data|
          param(:step).times do
            data = instance_exec(data, &delta)
            raise Typed::Error, 'PRNG must return a UInt' unless owned(data).type.kind == :uint
            data = data.resize(bits)
          end
          data
        end
        state = reg(:state, uint(bits), init: seed)
        when_(increment) { state <= advance.call(state) }
        when_(reseed.valid) { state <= (update_seed ? advance.call(reseed.bits) : reseed.bits) }
        value <= state
      end
    end

    class LFSR < PRNG
      parameter :kind, default: :fibonacci
      parameter :reduction, default: :xor
      parameter :taps, default: nil
      parameters[:transition] = lambda do
        lambda do |state|
          points = param(:taps) || LFSR_TAPS[state.width]
          unless points && points.include?(state.width) && points.uniq.size == points.size &&
                 points.all? { |t| t.is_a?(Integer) && t.between?(1, state.width) }
            raise Typed::Error, "Provide valid one-based taps for width #{state.width}"
          end
          xnor = reduction == :xnor
          raise Typed::Error, 'Expected XOR or XNOR' unless xnor || reduction == :xor
          stuck = xnor ? (1 << state.width) - 1 : 0
          raise Typed::Error, 'The requested seed locks the LFSR' if seed == stuck
          combine = ->(a, b) { xnor ? !(a ^ b) : a ^ b }
          case param(:kind)
          when :fibonacci
            feedback = points.sort.map { |t| state[t - 1] }.reduce(&combine)
            cat(state.tail(1), feedback)
          when :galois
            # In Galois form the departing bit also changes selected stages.
            mask = points.reject { |t| t == state.width }.sum { |t| 1 << (t - 1) }
            rotated = state.rotate_right(1)
            rotated ^ mux(xnor ? !state[0] : state[0], lit(mask, width: state.width), 0)
          else raise Typed::Error, 'Expected Fibonacci or Galois feedback'
          end
        end
      end
    end
  end
end
