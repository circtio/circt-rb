# circt-sim-ruby

Run hardware declarations directly in Ruby, including IRB. The reference
simulator depends only on the pure Ruby frontend and support libraries.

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
