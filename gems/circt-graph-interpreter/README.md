# circt-graph-interpreter

Use the in-process Rust simulator in IRB or a Ruby testbench. Installing
the source gem builds the library with Cargo, or copies the prebuilt shared
library selected by `CIRCT_GRAPH_LIBRARY`. Running it needs no compiler or
external tools.

```ruby
require 'circt/graph_interpreter'

class Counter < CIRCT::Component
  clocked!
  output :count, uint(8)
  behavior do
    n = reg(:n, uint(8), init: 0)
    n <= n.add_wrap(1)
    count <= n
  end
end

counter = Counter.new
counter.reset.step(cycles: 5).expect(:count, 5)
counter.close

CIRCT::GraphInterpreter.open(Counter) do |session|
  session.poke(:reset, 1).step
  session.poke(:reset, 0).step(cycles: 5)
  puts session.peek(:count) # 5
end
```

`Component.new` uses the graph interpreter for hardware and the Ruby
interpreter for software-only components and host callbacks. Use
`backend: :ruby` to select the reference simulator or `backend: :graph`
to require Rust. Missing libraries and unsupported operations raise errors.
A nested software-only device also selects Ruby for the enclosing session.
Each commit samples all device inputs before publishing callback results,
so connected devices see the previous state. Reads do not run callbacks.
Clocked callbacks receive the low phase needed to detect the next edge.

`GraphInterpreter.open` also accepts an elaborated definition or a parsed
`circt.construction.v2` graph. Raw sessions use dotted signal names such as
`left.q` or `packet.words.0`. Results are Ruby integers, with `nil` for
unknown values. `poke` stages inputs. `evaluate` and `peek` settle them,
while `commit` samples pending edges. Register and memory access first
settles pending input changes, including asynchronous resets, without
consuming a clock edge. `step` pulses clocks and leaves them low.
Use `run(inputs:, outputs:, commit:)` for one named request, `vectors` for a list or
`batch(inputs:, outputs:, rows:, commit:)` for repeated pin orders.
`snapshot` and `restore` save and restore session state. The raw session's
`reset` returns to power-on state. A component's `reset` pulses the design's
reset pin.

## Read verification events

On a raw session, `session.events` returns pending verification records in
order and clears the queue. Each hash has symbol keys. For example, a nested
`printf` might yield the following record.

```ruby
{kind: 'printf', path: 'unit.trace', name: 'trace', message: 'q=%d',
 args: [42], code: 0, loc: ['counter.rb', 12]}
```

Events capture values just before a committed rising edge. Arguments are
integers or `nil` for unknown values. A missing source location gives `loc: nil`.
Failed assertions and assumptions, coverage hits, prints and stops are
reported as records. Read them regularly during long runs. The queue holds
up to 4,096 events and rejects an edge that would exceed its event or
payload limit. Snapshots preserve the queue and `reset` clears it. For
automatic assertion failures, logging and coverage counters, use the
component's `simulate` interface.
