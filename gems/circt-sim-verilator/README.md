# circt-sim-verilator

Compile and simulate CIRCT designs with **Verilator 5.048**. Put that
release on PATH, unset stale `VERILATOR_ROOT` and `VERILATOR_BIN` overrides,
then check `verilator --version`. The compiler and runtime headers must match.
In a workspace checkout, `bundle exec rake deps:verilator` installs the pin.

```ruby
require 'circt/sim/verilator'
```

Use the same SDK version for all CIRCT Ruby packages. See the
[SDK guide](https://github.com/circtio/circt-rb)
for development setup, examples and compiler prerequisites.
