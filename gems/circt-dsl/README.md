# circt-dsl

Declare hardware and elaborate Ruby generators with the pure Ruby frontend.

```ruby
require 'circt/dsl'

class Add < CIRCT::Component
  input :a, width: 8
  input :b, type: uint(8)
  output :sum, type: uint(9)
  behavior { sum <= a + b }
end

definition = Add.elaborate
```

The hardware block runs once per specialization. Use `definition.compile`
and `Add.from_definition(definition)` to compile and simulate that same graph.
Each instance has its own state. An unannotated one-bit port, a width-only
declaration and a typed bundle can all appear in one component. Declare
`clocked!` to add an implicit clock and reset, or declare your own pins.

Hardware `+` keeps the carry by default. Call `add_wrap` for a modular
sum. A base class can define `def self.add(lhs, rhs) = lhs.add_wrap(rhs)`
to set the rule for its descendants. Call `add_full` to keep the carry
regardless of that rule.

- Add `circt-core` for compilation. `CIRCT.compile(Add, frontend: :ruby)`
  loads the installed compiler on first use and returns a verified design.
- Load `circt/graph_interpreter` from `circt-graph-interpreter` for
  interactive Rust simulation. With RubyGems enabled, a plain DSL session
  loads the graph interpreter for hardware on first use. A missing
  interpreter raises an error. Use `backend: :ruby` to select the
  reference simulator explicitly.
- Add `circt-sim-ruby` for reference simulation. Use `irb -rcirct/sim/ruby`
  with `new`, `poke`, `step` and `expect`. In a standalone Ruby script,
  require `circt/sim/ruby` before the first instance.
- The full `circt` gem includes all three packages and prefers Rust for hardware.

For `CIRCT::Component`, bundle fields such as `bus.ready` use the same pins
as `bus_ready`. In combinational logic, give every output vector lane a
default before overwriting a lane selected by hardware. For example, a
block can copy `words` with `words.each_with_index { |word, i| result[i] = word }`
and then set `result[index] = replacement`. An out-of-range index selects
the nearest end of the vector, matching Ruby simulation.

Generators run in standard Ruby and IRB, including with
`RHDL_MINIMAL_RUNTIME=1`. The browser runs compiled WebAssembly models.

Use the same SDK version for all CIRCT Ruby packages. See the
[SDK guide](https://github.com/circtio/circt-rb)
for development setup, examples and compiler prerequisites.
