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

- Add `circt-core` for compilation. Use `require 'circt/core'` and
  `CIRCT.compile(Add, frontend: :ruby)` to get a verified hardware design.
- Add `circt-sim-ruby` for reference simulation. Use `irb -rcirct/sim/ruby`
  with `new`, `poke`, `step` and `expect`. Existing scripts can rely on
  `.new` to load the installed simulator automatically.
- The full `circt` gem includes both packages.

The browser terminal embeds mruby without regular expression support.
Use `CIRCT::Component` there. Typed generators run in standard Ruby and IRB,
including with `RHDL_MINIMAL_RUNTIME=1`.

Use the same SDK version for all CIRCT Ruby packages. See the
[SDK guide](https://github.com/circtio/circt-rb)
for development setup, examples and compiler prerequisites.
