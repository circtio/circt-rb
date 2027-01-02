# circt-test

Repeatable pin-level test vectors for CIRCT simulation sessions.

```ruby
require 'circt/test'
```

Use `CIRCT::Test.simulate` with a clocked typed generator in this source
checkout. It resets the generator before yielding. Use `simulate_raw`
for custom startup. `expect` checks a complete value and `expect_partial`
checks selected fields. Pass `seed:` for repeatable inputs, `timeout:`
for a cycle limit and `waves:` for a VCD destination. The harness prefers
the Rust graph interpreter for hardware. Install `circt-graph-interpreter`
or select `backend: :ruby` for reference simulation. Software callbacks
use Ruby automatically.
For compiled designs, load `circt/sim/rust` and pass `backend: :interpreter`.

Use the same SDK version for all CIRCT Ruby packages. See the
[SDK guide](https://github.com/circtio/circt-rb)
for development setup, examples and compiler prerequisites.
