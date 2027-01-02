# circt-raise

Raise CIRCT designs into editable Ruby hardware components.

```ruby
require 'circt/raise'

report = CIRCT::Import.from_source('Core.fir', frontend: :firrtl)
files = CIRCT::Raise.to_dsl(report, out_dir: 'build/core', strict: true)
abort files.diagnostics.map(&:message).join("\n") unless files.success?
puts files.files_written
```

Start with a [source report](../circt-import) to retain the design's
declarations, control flow and source locations. Inspect with `to_sources`,
write files with `to_dsl` or load a private namespace with `to_components`.
Source-raised classes contain editable logic. Changes take effect on fresh
Ruby elaboration. When a module has several identical parameterized bodies,
the variants share one implementation and supply their own defaults.

`to_sources` also accepts verified hardware MLIR and bytecode. The
[shared Rust planner](https://github.com/circtio/circt-host/tree/main/crates/circt-raise/src/hw)
recovers state updates, reset guards, memory channels and instance
connections. Ruby maps names to valid identifiers and prints the
resulting graph. Information lost before hardware lowering, such as
the source of a generator width, needs the original source or FIRRTL.

Use `strict: true` to reject missing output assignments. Historical
assembly signatures and incomplete library fragments still use the
compatibility reader for reports. A verified design uses the native
typed operation graph.

Use the same SDK version for all CIRCT Ruby packages. See the
[SDK guide](https://github.com/circtio/circt-rb)
for development setup, examples and compiler prerequisites.
