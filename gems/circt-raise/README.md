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

`to_sources` also accepts verified hardware MLIR. Information lost before
that lowering, such as the source of a generator width, can only be
recovered from the original inputs.

Use the same SDK version for all CIRCT Ruby packages. See the
[SDK guide](https://github.com/circtio/circt-rb)
for development setup, examples and compiler prerequisites.
