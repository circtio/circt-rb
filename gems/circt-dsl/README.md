# circt-dsl

Ruby hardware frontend and dependency-free reference interpreter.

```ruby
require 'circt/dsl'
```

In a source checkout, subclass `CIRCT::TypedComponent` for clocked
generators or `CIRCT::TypedRawComponent` for explicit ports. Typed `+`
wraps and `add_full` keeps a carry bit. Use `new`, `poke`, `step` and
`expect` in IRB before installing any compiler tools. Existing
`CIRCT::Component` arithmetic is unchanged.

The browser terminal embeds mruby without regular expression support.
Use `CIRCT::Component` there. Typed generators run in standard Ruby and IRB,
including with `RHDL_MINIMAL_RUNTIME=1`.

Use the same SDK version for all CIRCT Ruby packages. See the
[SDK guide](https://github.com/circtio/circt-rb)
for development setup, examples and compiler prerequisites.
