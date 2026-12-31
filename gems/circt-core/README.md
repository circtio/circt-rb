# circt-core

Compile FIRRTL, hardware MLIR or bytecode into a verified hardware design.

```ruby
require 'circt/core'

design = CIRCT.compile(File.read('board.fir'), frontend: :firrtl)
puts design.mlir
```

The SDK calls the [Rust compiler](https://github.com/circtio/circt-host)
through its C API. Compiling a design requires the full shared distribution
of `firtool-1.143.0`. Source gems build the client and workers with Cargo
on first use. A matching platform gem supplies those binaries. For pure Ruby
simulation in IRB, load `circt/dsl` and use the component directly.

Use the same SDK version for all CIRCT Ruby packages. See the
[SDK guide](https://github.com/circtio/circt-rb)
for development setup, examples and compiler prerequisites.
