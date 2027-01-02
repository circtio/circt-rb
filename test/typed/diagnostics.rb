# frozen_string_literal: true

ENV['BACKENDS'] ? require('circt') : require('circt/dsl')

module TypedDiagnostics
  extend CIRCT::Typed::Types

  class Consumer < CIRCT::Component
    input :data, uint(4)
    output :q, uint(4)
    behavior { q <= data }
  end

  class Incomplete < CIRCT::Component
    clocked!
    input :valid, bool
    input :d, uint(8)
    output :q, uint(8)
    behavior do
      r = reg(:state, uint(8))
      when_(valid) { r <= d }
      q <= r
    end
  end

  class Envelope < CIRCT::Component
    clocked!
    input :d, uint(8)
    output :q, uint(8)
    behavior do
      unit = instance(:child, Incomplete)
      unit.d <= d
      unit.valid <= true
      q <= unit.q
    end
  end

  class Invalidated < CIRCT::Component
    input :use, bool
    output :data, vec(2, uint(4))
    behavior do
      data.invalidate
      when_(self[:use]) do
        data[0] <= 1
        data[1] <= 3
      end
    end
  end

  def self.reject(error, &body)
    klass = Class.new(CIRCT::Component)
    klass.behavior(&body)
    klass.elaborate
    raise "Accepted invalid design, expected #{error.inspect}"
  rescue CIRCT::Typed::Error => e
    raise "Expected #{error.inspect} in #{e.message}" unless e.message.match?(error)
    raise "Missing user source in #{e.message}" unless e.message.include?('diagnostics.rb:')
  end

  def self.check
    reject(/Unconnected.*q/) { output(:q, uint(4)) }
    reject(/Unconnected.*ready/) { io(:rx, flipped(decoupled(uint(4)))) }
    reject(/Unconnected.*data/) { instance(:x, Consumer) }
    reject(/Unconnected.*q/) do
      p = input(:p, bool)
      q = output(:q, bool)
      when_(p) { q <= true }
    end
    reject(/Unconnected.*\[1\]/) { output(:q, vec(2, uint(4)))[0] <= 1 }
    reject(/read-only/) { connect(input(:d, bool), 0) }
    reject(/Cannot connect/) { output(:q, uint(3)) <= lit(-1) }
    reject(/enum/) { output(:q, enum(one: 1, three: 3)) <= 2 }
    reject(/enum/) { output(:q, enum(:a, :b)) <= :unused }
    reject(/Cannot connect/) { output(:q, enum(:a, :b)) <= input(:d, enum(:a, :b)) }
    reject(/cannot|width/i) { wire(:v, uint) }
    reject(/Clock/) { reg(:bad, uint(2), clock: input(:d, bool)) }
    reject(/Invalid slice/) { input(:d, uint(3)).bits(3, 1) }
    reject(/Invalid bit/) { input(:d, uint(3))[3] }
    reject(/unsigned index/) { input(:v, vec(2, bool))[input(:idx, sint(2))] }
    reject(/outside/) { input(:v, vec(2, bool))[2] }
    reject(/two-state/) { lit("b1x01") }
    reject(/two-state/) { lit("Z") }
    reject(/Duplicate name/) { input(:d, bool); output(:d, bool) }
    reject(/flattened port/) { input(:p_q, bool); input(:p, bundle(q: bool)) }
    reject(/Duplicate case/) { switch(input(:d, uint(2))) { on(1) {}; on(1) {} } }
    reject(/unsigned|negative|fit/) { lit(-1, signed: false) }
    reject(/Expected an expression/) { output(:q, uint(4)) <= Consumer.elaborate[:data] }

    [Envelope, Invalidated].each do |generator|
      check = lambda do |dut|
        if generator == Envelope
          startup = dut.unknown_startup
          raise startup.inspect unless startup.size == 1 && startup.first[:path] == 'child.state' &&
                                      startup.first[:cause] == :uninitialized_register &&
                                      startup.first[:loc].first.end_with?('diagnostics.rb')
          dut.poke(:d, 211).step.expect(:q, 211)
        else
          begin
            if %i[ruby graph].include?(dut.backend)
              dut.peek(:data)
              raise 'Invalidation produced a known value'
            end
          rescue CIRCT::Typed::UnknownValue
            # The data is intentionally unobservable until use is high.
          end
          dut.poke(:use, 1).evaluate.expect(:data, [1, 3])
        end
      end
      if ENV['BACKENDS']
        ENV['BACKENDS'].split(',').each { |b| CIRCT::Test.simulate_raw(generator, backend: b.to_sym, &check) }
      else
        check.call(generator.new)
      end
    end
    puts 'Rejected invalid designs at their source and checked hierarchical startup metadata and invalidation.'
  end
end

TypedDiagnostics.check if $PROGRAM_NAME == __FILE__
