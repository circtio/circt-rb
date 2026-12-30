# circt-import

Read source-level Verilog, SystemVerilog, FIRRTL and CHIRRTL, or inspect
an existing MLIR module. The mixed-language compilation path also accepts VHDL.

```ruby
require 'circt/import'

report = CIRCT::Import.from_source('Counter.sv', frontend: :systemverilog,
                                    top: 'Counter', parameters: { WIDTH: 12 })
abort report.diagnostics.map(&:message).join("\n") unless report.success?
p report.metadata.fetch('modules').fetch('Counter')
```

The Verilog route uses the pinned CIRCT tools and `pyslang==10.0.0` in
the Python interpreter selected by `CIRCT_SLANG_PYTHON`. The source report
compares Moore interfaces and events with Slang's elaborated declarations.
It records which modules retain parameters and which have fixed configurations.

For Chisel output, use `CIRCT::Import.from_source('Core.fir', frontend: :firrtl)`
or `CIRCT::Import.from_firrtl(text)`. This route uses the typed FIRRTL dialect
and works without Python. Use [circt-raise](../circt-raise) to write editable
Ruby and [the import guide](https://github.com/circtio/circt-docs/blob/main/docs/public/reference/import.md)
to check startup and unsupported constructs.

Use the same SDK version for all CIRCT Ruby packages. See the
[SDK guide](https://github.com/circtio/circt-rb)
for development setup, examples and compiler prerequisites.
