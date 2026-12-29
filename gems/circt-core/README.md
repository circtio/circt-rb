# circt-core

Compile FIRRTL, hardware MLIR or bytecode into a verified hardware design.

```ruby
require 'circt/core'

design = CIRCT.compile(File.read('board.fir'), frontend: :firrtl)
puts design.mlir
```

Use the same SDK version for all CIRCT Ruby packages. See the
[SDK guide](https://github.com/circtio/circt-rb)
for development setup, examples and compiler prerequisites.
