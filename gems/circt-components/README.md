# circt-components

Reusable combinational, sequential and memory components for CIRCT.

```ruby
require 'circt/components'
```

The source checkout adds typed generators under `CIRCT::IP`. Install
`circt-sim-ruby` to run them in Ruby, or install `circt-core` to compile
them. With the reference interpreter installed,
`CIRCT::IP::Queue.new(entries: 4, pipe: true).reset` creates a four-entry
FIFO in pure Ruby. A transfer occurs when both `valid` and `ready` are
asserted at the clock edge. A pipelined queue can accept a new value
on the edge that removes one from a full queue.

Use the same SDK version for all CIRCT Ruby packages. See the
[SDK guide](https://github.com/circtio/circt-rb)
for development setup, examples and compiler prerequisites.
