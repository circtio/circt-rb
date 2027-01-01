# circt-sim-ruby

Run hardware declarations directly in Ruby, including IRB. The reference
simulator depends only on `circt-dsl` and `circt-support`. See the
[standalone setup instructions](https://github.com/circtio/circt-rb#start-with-the-ruby-interpreter)
to install these three gems from a source checkout.

```sh
irb -rcirct/sim/ruby
```

```ruby
require 'circt/sim/ruby'

class Inverter < CIRCT::Component
  input :a
  output :y
  behavior { y <= ~a }
end

dut = Inverter.new('inv')
dut.set_input(:a, 0)
dut.propagate
puts dut.get_output(:y) # 1
```
