# frozen_string_literal: true

module CIRCT
  module IP
    # Transfers occur on valid && ready. A zero-depth queue is a wire.
    # Flow bypasses an empty buffer, and pipe permits simultaneous removal
    # and replacement when the buffer is full.
    class Queue < CIRCT::Component
      clocked!
      parameter :type, default: uint(8)
      parameter :entries, default: 2
      parameter :pipe, default: false
      parameter :flow, default: false
      parameter :sync, default: false
      parameter :has_flush, default: false
      parameter :shadow_type, default: nil
      parameter :shadow_layer, default: :Shadow

      io :enq, -> { flipped(decoupled(param(:type))) }
      io :deq, -> { decoupled(param(:type)) }
      output :count, -> { uint(log2_ceil(entries + 1)) }

      behavior do
        n = param(:entries)
        raise Typed::Error, 'Expected a non-negative queue depth' unless n.is_a?(Integer) && n >= 0
        clear = has_flush ? input(:flush, bool) : lit(false)
        if shadow_type && layer_enabled?(shadow_layer)
          tag = input(:tag, shadow_type)
          side = output(:shadow, valid_io(shadow_type))
          side.valid <= deq.valid
        end
        if n.zero?
          side.bits <= tag if side
          deq <= enq
          count <= lit(0, width: 0)
          next
        end

        head = reg(:head, uint(log2_up(n)), init: 0)
        tail = reg(:tail, uint(log2_up(n)), init: 0)
        occupancy = reg(:occupancy, uint(log2_up(n + 1)), init: 0)
        empty = occupancy == 0
        full = occupancy == n
        passing = flow ? empty : lit(false)
        enq.ready <= (param(:pipe) ? !full | deq.ready : !full)
        deq.valid <= (flow ? !empty | enq.valid : !empty)
        count <= occupancy
        push = enq.fire & !(passing & deq.ready)
        pop = deq.fire & !passing
        advance = ->(p) { mux(p == n - 1, 0, p.add_wrap(1)) }
        next_head = advance.call(head)

        mem = memory(:ram, param(:type), depth: n, sync: sync, read_under_write: sync ? :new : :undefined)
        mem.write(tail, enq.bits, enable: push)
        read_address = sync ? mux(pop, next_head, head) : head
        data = mem.read(read_address)
        if side
          # Share the actual read/write enables and pointers. An omitted
          # shadow layer has no ports or storage in the generated circuit.
          tags = memory(:tags, shadow_type, depth: n, sync: sync, read_under_write: sync ? :new : :undefined)
          tags.write(tail, tag, enable: push)
          observed = tags.read(read_address)
          side.bits <= (flow ? mux(empty, tag, observed) : observed)
        end
        deq.bits <= (flow ? mux(empty, enq.bits, data) : data)
        when_(push) { tail <= advance.call(tail) }
        when_(pop) { head <= next_head }
        when_(push != pop) { occupancy <= mux(push, occupancy.add_wrap(1), occupancy - 1) }
        when_(clear) do
          head <= 0
          tail <= 0
          occupancy <= 0
        end
      end
    end

    # Fixed-priority arbitration. A lock starts on a successful transfer
    # and holds the grant across bubbles until the requested beat count.
    class Arbiter < CIRCT::Component
      clocked!
      parameter :type, default: uint(8)
      parameter :ports, default: 2
      parameter :lock_count, default: 1
      parameter :needs_lock, default: nil
      parameter :round_robin, default: false
      parameter :init_last_grant, default: true
      parameter :explicit_release, default: false

      io :requests, -> { flipped(vec(param(:ports), decoupled(param(:type)))) }
      io :out, -> { decoupled(param(:type)) }
      output :chosen, -> { uint(log2_ceil(param(:ports))) }

      behavior do
        n = param(:ports)
        raise Typed::Error, 'An arbiter needs at least one port' unless n.positive?
        raise Typed::Error, 'Invalid lock length' unless lock_count.positive?
        release = input(:release, vec(n, bool)) if explicit_release
        if n == 1
          chosen <= lit(0, width: 0)
          out <= requests[0]
          next
        end

        width = log2_ceil(n)
        valid = requests.map(&:valid)
        priority = valid.each_with_index.map { |v, i| [v, lit(i, width: width)] }
        if round_robin
          last = reg(:last_grant, uint(width), init: init_last_grant ? 0 : nil)
          after = Array.new(n) { |i| last < i }
          preferred = priority.map.with_index { |(v, i), k| [v & after[k], i] }
          priority = preferred + priority
          when_(out.fire) { last <= chosen }
        end
        # Ready can be high for more than one *idle* request. Stop granting
        # only after the first valid request in arbitration order.
        open = lit(true)
        grants = priority.map do |v, _|
          eligible = open
          open &= !v
          eligible
        end
        choice = priority_mux(priority)
        if explicit_release || lock_count > 1
          held = reg(:held_index, uint(width))
          if explicit_release
            locked = reg(:locked, bool, init: false)
            when_(out.fire) do
              held <= chosen
              locked <= !release[chosen]
            end
          else
            beats = reg(:beats, uint(log2_up(lock_count)), init: 0)
            locked = beats != 0
            take = needs_lock ? instance_exec(out.bits, &needs_lock) : lit(true)
            when_(out.fire & take) do
              held <= chosen
              beats <= mux(beats == lock_count - 1, 0, beats.add_wrap(1))
            end
          end
          choice = mux(locked, held, choice)
        end
        chosen <= choice
        out.valid <= requests[chosen].valid
        out.bits <= requests[chosen].bits
        n.times do |i|
          g = round_robin ? (grants[i] & after[i]) | grants[i + n] : grants[i]
          g = mux(locked, held == i, g) if locked
          requests[i].ready <= g & out.ready
        end
      end
    end

    class RRArbiter < Arbiter
      parameters[:round_robin] = true
    end

    class LockingArbiter < Arbiter
      parameters[:lock_count] = 2
    end

    class LockingRRArbiter < RRArbiter
      parameters[:lock_count] = 2
    end

    class LockUntilReleaseRRArbiter < RRArbiter
      parameters[:explicit_release] = true
    end

    class Pipe < CIRCT::Component
      clocked!
      parameter :type, default: uint(8)
      parameter :latency, default: 1
      input :enq, -> { valid_io(param(:type)) }
      output :deq, -> { valid_io(param(:type)) }
      behavior do
        raise Typed::Error, 'Invalid pipe delay' unless latency.is_a?(Integer) && latency >= 0
        v, data = enq.valid, enq.bits
        latency.times do |i|
          data = reg_enable(data, v, name: :"data_#{i}")
          v = reg_next(v, init: false, name: :"valid_#{i}")
        end
        deq.valid <= v
        deq.bits <= data
      end
    end
  end
end
