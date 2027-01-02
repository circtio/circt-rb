# circt-dsl

Declare hardware and elaborate Ruby generators with the pure Ruby frontend.

```ruby
require 'circt/dsl'

class Add < CIRCT::TypedRawComponent
  input :a, uint(8)
  input :b, uint(8)
  output :sum, uint
  behavior { sum <= a.add_full(b) }
end

definition = Add.elaborate
```

Use `CIRCT::TypedComponent` for clocked generators or `CIRCT::TypedRawComponent`
for explicit ports. Typed `+` wraps and `add_full` keeps a carry bit.
Existing `CIRCT::Component` arithmetic is unchanged. Both syntaxes use the
same native typed builder when compiling.

- Add `circt-core` for compilation. `CIRCT.compile(Add, frontend: :ruby)`
  loads the installed compiler on first use and returns a verified design.
- Add `circt-sim-ruby` for reference simulation. Use `irb -rcirct/sim/ruby`
  with `new`, `poke`, `step` and `expect`. Existing scripts can rely on
  `.new` to load the installed simulator automatically.
- The full `circt` gem includes both packages.

For `CIRCT::Component`, bundle fields such as `bus.ready` use the same pins
as `bus_ready`. In combinational logic, give every output vector lane a
default before overwriting a lane selected by hardware. For example, a
block can copy `words` with `words.each_with_index { |word, i| result[i] = word }`
and then set `result[index] = replacement`. An out-of-range index selects
the nearest end of the vector, matching Ruby simulation.

The browser terminal embeds mruby without regular expression support.
Use `CIRCT::Component` there. Typed generators run in standard Ruby and IRB,
including with `RHDL_MINIMAL_RUNTIME=1`.

Use the same SDK version for all CIRCT Ruby packages. See the
[SDK guide](https://github.com/circtio/circt-rb)
for development setup, examples and compiler prerequisites.
