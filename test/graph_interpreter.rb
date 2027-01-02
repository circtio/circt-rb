# frozen_string_literal: true

# Run from an installed gem home with PATH empty. The Ruby oracle and the
# graph interpreter share generators. They must never share simulation state.
require 'circt/graph_interpreter'
require_relative 'graph_vectors'

module GraphInterpreterTest
  Graph = CIRCT::GraphInterpreter

  class Classic < CIRCT::Component
    input :clk
    input :rst
    input :data, width: 8
    input :addr, width: 2
    input :we
    output :q, width: 8
    output :word, width: 8
    sequential clock: :clk, reset: :rst, reset_values: {q: 19} do
      q <= data
    end
    memory :bank, depth: 4, width: 8
    sync_write :bank, clock: :clk, addr: :addr, data: :data, enable: :we
    async_read :word, from: :bank, addr: :addr
    attr_reader :bank
  end

  class MemoryReset < CIRCT::Component
    clocked!
    input :enable, bool
    input :addr, uint(1)
    output :active, uint(1)
    output :q, uint(8)
    memory :bank, depth: 2, width: 1
    async_read :active, from: :bank, addr: :addr
    attr_reader :bank
    behavior do
      reset_line = (enable & active).as_async_reset
      held = reg(:held, uint(8), reset: reset_line, init: 19, preset: 42)
      held <= held
      q <= held
    end
  end

  class GeneratedClock < CIRCT::Component
    clocked!
    input :valid, bool
    output :count, uint(4)
    behavior do
      divider = reg(:divider, bool, preset: 0)
      divider <= !divider
      generated = divider.as_clock
      n = reg(:n, uint(4), preset: 0, clock: generated)
      n <= n.add_wrap(1)
      count <= n
      cover(valid, name: :active, clock: generated, disable: false)
    end
  end

  class Recorded < CIRCT::Component
    clocked!
    input :d, sint(129)
    output :q, sint(129)
    behavior do
      q <= reg_next(d)
      printf('q=%d d=%d', q, d, name: :trace)
      assert(d != 1, 'bad data', name: :check)
      assume(d != 1, 'bad stimulus', name: :stimulus)
      cover(d == 1, name: :one)
      when_(d == 1) { stop(17, name: :halt) }
    end
  end

  class Recorder < CIRCT::Component
    clocked!
    input :d, sint(129)
    output :q, sint(129)
    behavior do
      child = instance(:unit, Recorded)
      child.d <= d
      q <= child.q
    end
  end

  module_function

  def reject(error)
    yield
    raise "Expected #{error}"
  rescue error
    true
  end

  def replay
    GraphVectors.cases.sum do |entry|
      Graph.open(entry.fetch(:graph)) do |model|
        checks = entry.fetch(:vectors)
        vectors = checks.map { |v| v.merge(outputs: v[:outputs].keys) }
        results = model.vectors(vectors)
        raise 'Missing vector result' unless results.size == checks.size
        results.each_with_index do |actual, i|
          expected = checks.fetch(i)[:outputs].transform_values { |value| value&.to_i }
          raise "#{entry[:name]}[#{i}]: expected #{expected}, received #{actual}" unless actual == expected
        end
        checks.size
      end
    end
  end

  def handles
    model = Graph.open(GraphVectors::Nested)
    raise unless model.backend == :graph
    raise unless model.run == {'result.0' => 165, 'result.1' => 165}
    model.step(inputs: {'data.0' => 3, 'data.1' => 7})
    saved = model.snapshot
    model.write_register('left.saved', 19)
    raise unless model.read_register('left.saved') == 19 && model.peek('right.q') == 7
    model.restore(saved)
    raise unless model.peek('left.q') == 3
    model.reset
    raise unless model.peek('left.q') == 165
    reject(Graph::Error) { model.peek('missing') }
    model.close
    model.close
    reject(Graph::Error) { model.run }
    reject(Graph::Error) { model.events }

    handle = nil
    reject(ArgumentError) do
      Graph.open(GraphVectors::RAM.elaborate) do |session|
        handle = session
        raise unless session.read_memory(:bank, count: 4) == [nil] * 4
        session.write_memory(:bank, [5, 7], offset: 1)
        raise unless session.read_memory(:bank, count: 4) == [nil, 5, 7, nil]
        raise unless session.run(inputs: {address: 2}) == {'q' => 7}
        session.reset
        raise unless session.peek(:q).nil?
        raise ArgumentError
      end
    end
    raise 'Block leaked an open handle' unless handle.closed?
    reject(Graph::Error) { Graph.open({format: 'malformed'}) }
    Graph.open(GraphVectors::Widths, parameters: {bits: 129}) do |model|
      max = (1 << 129) - 1
      rows = model.batch(inputs: %i[a b], outputs: %i[full wrapped], rows: [[max, 1], [1, 5]], commit: false)
      raise unless rows == [[max + 1, 0], [6, 6]]
    end
    Graph.open(GraphVectors::Register) do |model|
      model.poke(:d, 17).poke(:clock, 1).evaluate
      raise unless model.peek(:q) == 165 && model.commit.peek(:q) == 17
      model.poke(:d, 99).commit
      raise 'Repeated high caused a second edge' unless model.peek(:q) == 17
      model.step(cycles: 2).poke(:d, 6)
      raise unless model.peek(:clock) == 0 && model.peek(:q) == 99
      rows = model.poke(:d, 7).vectors([{inputs: {clock: 1}, outputs: [:q], commit: true}])
      raise unless rows == [{'q' => 7}]
      model.poke(:d, 8).reset
      raise unless model.peek(:d).zero? && model.peek(:q) == 165
      reject(ArgumentError) { model.poke(:q, 2) }
      reject(ArgumentError) { model.poke(:d, 2.5) }
      reject(TypeError) { model.dup }
      reject(TypeError) { model.clone }
      GC.start
      raise 'Copied handle released the live session' unless model.peek(:q) == 165
    end
  end

  def hardware
    dut = GraphVectors::Nested.new
    raise unless dut.backend == :graph && dut.is_a?(GraphVectors::Nested)
    dut.poke(:data, [7, 13]).step.expect(:result, [7, 13])
    child = dut.subcomponents.fetch(:right)
    raise unless child.backend == :graph && child.get_output(:q) == 13 && child.inputs[:d].get == 13
    dut.reset.expect(:result, [2, 2])
    dut.close
    reject(Graph::Error) { child.peek(:q) }

    counter = GraphVectors::Counter.new(backend: :graph)
    reject(CIRCT::Typed::UnknownValue) { counter.peek(:count) }
    counter.reset.poke(:enable, true).step(cycles: 10).expect(:count, 10)
    counter.close
    arithmetic = GraphVectors::Widths.elaborate(bits: 129)
    arithmetic.simulate(backend: :graph) do |dut|
      dut.poke(:a, (1 << 129) - 1).poke(:b, 1).expect(:wrapped, 0).expect(:full, 1 << 129)
    end
    arithmetic.simulate(backend: :ruby) { |dut| raise unless dut.backend == :ruby }
  end

  def raw_events
    graph = Recorder.elaborate.native_graph
    checks = graph.fetch(:modules).first.fetch(:body).select { |op| op[:op] == :verify }
    location = checks.first.fetch(:loc)
    checks.last.delete(:loc) # Source locations are optional on portable graphs.
    Graph.open(graph) do |model|
      wide = -(1 << 128) + 7
      model.poke(:d, wide).poke(:clock, 1).evaluate
      raise 'Evaluation emitted events without a commit' unless model.events.empty?
      model.commit.commit
      trace = {kind: 'printf', name: 'trace', path: 'unit.trace', loc: location,
               message: 'q=%d d=%d', code: 0, args: [nil, wide]}
      raise 'Expected one pre-edge trace' unless model.events == [trace] && model.events.empty?
      model.poke(:d, 1)
      raise unless model.events.empty?
      model.step
      saved = model.snapshot
      events = model.events
      raise events.inspect unless events.map { |event| event[:kind] } == %w[printf assert assume cover stop]
      raise unless events.first == trace.merge(args: [wide, 1])
      raise unless events[1][:message] == 'bad data' && events[2][:message] == 'bad stimulus'
      raise unless events.last.values_at(:path, :args, :code, :loc) == ['unit.halt', [], 17, nil]
      raise unless model.restore(saved).events == events
      raise unless model.restore(saved).reset.events.empty?
      raise unless model.step(inputs: {reset: 1, d: 1}).events.empty?
    end
  end

  def generated_clock
    %i[ruby graph].each do |backend|
      GeneratedClock.elaborate.simulate(backend: backend) do |dut|
        dut.poke(:valid, 1)
        [0, 0, 1, 1, 1, 1, 2, 2].each_with_index do |count, tick|
          dut.poke(:clock, tick % 2).commit.expect(:count, count)
          raise "#{backend} delayed generated-clock coverage at #{tick}" unless dut.coverage['active'] == count
        end
      end
    end
  end

  def memory_reset
    Graph.open(MemoryReset) do |sim|
      sim.poke(:enable, 1).evaluate
      sim.poke(:enable, 0).write_memory(:bank, [1])
      raise 'RAM write used stale inputs' unless sim.peek(:q) == 42
      raise 'RAM read port was not connected' unless sim.poke(:enable, 1).peek(:q) == 19
    end
    dut = MemoryReset.new
    dut.set_input(:enable, 1)
    dut.propagate
    dut.set_input(:enable, 0)
    dut.bank[0] = 1
    dut.expect(:q, 42)
    dut.poke(:enable, 1).expect(:q, 19)
  ensure
    dut&.close
  end

  def classic
    dut = Classic.new
    raise unless dut.backend == :graph && dut.read_reg(:q) == 19 && dut.storage_snapshot.nil?
    dut.set_input(:rst, 1)
    dut.propagate
    dut.set_input(:rst, 0)
    dut.write_reg(:q, 0x103)
    raise 'Used the previous reset level for a register write' unless dut.read_reg(:q) == 3
    dut.expect(:q, 3)
    dut.set_input(:rst, 1)
    raise 'Register read ignored an asynchronous reset' unless dut.read_reg(:q) == 19
    dut.set_input(:rst, 0)
    dut.bank[1, 2] = [7, 11]
    dut.poke(:addr, 1).expect(:word, 7)
    dut.poke(:we, 1).poke(:data, 5).poke(:clk, 1).commit
    raise unless dut.bank.to_a == [0, 5, 11, 0] && dut.read_reg(:q) == 5
    raise unless dut.bank.reverse == [0, 11, 5, 0] && dut.bank.drop(2) == [11, 0]
    raise unless dut.storage_snapshot.fetch(:memories).values == [%w[0 5 11 0]]
    dut.bank.fill(0)
    raise unless dut.storage_snapshot.nil? && dut.peek(:word) == 0
    Graph.open(dut.definition) do |model|
      raise unless model.read_register(:q_reg) == 19 && model.read_memory(:bank, count: 4) == [0] * 4
      model.write_register(:q_reg, 22).write_memory(:bank, [33], offset: 0)
      raise unless model.peek(:q) == 22 && model.peek(:word) == 33
      model.poke(:rst, true)
      raise 'Raw register read ignored reset' unless model.read_register(:q_reg) == 19
      model.poke(:rst, false).poke(:data, 8).poke(:clk, 1).write_register(:q_reg, 3)
      raise 'Raw register write used stale inputs' unless model.peek(:q) == 3
      raise 'Settling the reset consumed the clock' unless model.commit.read_register(:q_reg) == 8
      model.reset
      raise unless model.peek(:q) == 19 && model.peek(:word) == 0
    end
  ensure
    dut&.close
  end
end

vectors = GraphInterpreterTest.replay
GraphInterpreterTest.handles
GraphInterpreterTest.hardware
GraphInterpreterTest.raw_events
GraphInterpreterTest.generated_clock
GraphInterpreterTest.classic
GraphInterpreterTest.memory_reset
abort 'Graph interpreter loaded a compiler or compiled backend' if defined?(CIRCT::Compiler) || defined?(CIRCT::Session)
puts "Verified #{vectors} graph vectors, raw handles, verification events and Ruby components."
