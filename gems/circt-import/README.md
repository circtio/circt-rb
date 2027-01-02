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

The native [import and raising libraries](https://github.com/circtio/circt-host/tree/main/crates/circt-import)
compare Moore interfaces, instances and events with Slang's elaborated
declarations. Only source-level Verilog import needs `pyslang==10.0.0`
in the interpreter selected by `CIRCT_SLANG_PYTHON` or `python3`. Python
extracts facts. The shared Rust core chooses which parameters remain
editable, records fixed configurations and reports uninitialized state
in `startup_unknown`. It rejects behavior that depends on X or Z.

For Chisel output, use `CIRCT::Import.from_source('Core.fir', frontend: :firrtl)`
or `CIRCT::Import.from_firrtl(text)`. This route uses the typed FIRRTL dialect
and works without Python. Use [circt-raise](../circt-raise) to write editable
Ruby and [the import guide](https://github.com/circtio/circt-docs/blob/main/docs/public/reference/import.md)
to check startup and unsupported constructs.

For execution without editable source, use
`CIRCT.compile('Counter.sv', frontend: :systemverilog, top: 'Counter')`.
For VHDL or a version 1 mixed-language manifest use `frontend: :mixed`.
The native compiler runs GHDL for VHDL inputs only. Both compilation
paths return a verified design for simulation. Neither requires Python.

The pinned direct Verilog reader can drop an initializer on an ANSI
output declaration such as `output reg q = 1'b1`. Compilation reports
this when Moore identifies the declaration in the primary source.
For includes and macros, use `from_source` and
`CIRCT::Raise.to_components` to preserve that initializer, or use an
explicit `initial q = 1'b1` block for direct compilation.

Use the same SDK version for all CIRCT Ruby packages. See the
[SDK guide](https://github.com/circtio/circt-rb)
for development setup, examples and compiler prerequisites.
