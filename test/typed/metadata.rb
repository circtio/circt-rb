# frozen_string_literal: true

ENV['BACKENDS'] ? require('circt') : require('circt/components')

class MetadataBench < CIRCT::Component
  parameter :words, default: 256
  input :source, uint(8)
  output :sink, uint(8)
  behavior do
    sink <= source
    count = (prop(words) + 2) * 4
    size = (count << 3) >> 1
    tag = prop('ram').concat('-A')
    sizes = prop([64, 128]).concat([256, 512])
    valid = sizes.contains(words) & !tag.eq('rom')
    valid.assert(prop('bad ').concat('memory configuration'))
    (prop(true) ^ !valid | prop(false)).assert('XOR')
    (size & 15).eq(0).assert('unaligned')
    (~prop(3) | 2).eq(-2).assert('integer mask')
    (~prop(3)).eq(-4).assert('integer complement')
    leaf = property_object(:bank, :Bank, bytes: count, bits: size, label: tag,
                          valid: valid, sizes: sizes, pin: property_path(source))
    property_object(:device, :Device, banks: [leaf])
    raise 'Bad metadata arithmetic' unless size.value == 4 * (words + 2) * 4
  end
end

class MultiBank < CIRCT::Component
  input :d, uint(8)
  output :q, uint(8)
  behavior do
    one = instance(:a, MetadataBench, words: 64)
    two = instance(:b, MetadataBench, words: 128)
    one.source <= d
    two.source <= one.sink
    q <= two.sink
  end
end

def rejects(part)
  yield
  raise "Expected #{part}"
rescue CIRCT::Typed::Error => e
  raise unless e.message.include?(part)
end

dut = MetadataBench.new
dut.poke(:source, 42)
dut.evaluate
raise unless dut.peek(:sink) == 42
rejects('bad memory configuration') { MetadataBench.elaborate(words: 16) }
context = MetadataBench.elaborate
rejects('another module') { context.prop(dut.definition.prop(5)) }
rejects('Integer') { context.prop(4) + false }
rejects('Bool') { context.prop(4).assert('oops') }
rejects('list') { context.prop([4, 5]).contains('hello') }
rejects('list') { context.prop([1, 'word']) }
rejects('list') { context.prop([]) }
rejects('shift') { context.prop(123) << -1 }
rejects('String') { context.prop(false).assert(42) }
sram = CIRCT::IP::SRAM
config = {depth: 48, type: sram.vec(2, sram.uint(8)), read_ports: 2, write_ports: 0,
          readwrite_ports: 1, masked: true, description: true}
fields = sram.elaborate(**config).native_graph[:modules].last.fetch(:objects).first.fetch(:fields)
expected = {depth: '48', width: '16', read: '2', write: '0', readwrite: '1', masked: true, maskGranularity: '8'}
raise fields.inspect unless fields.slice(*expected.keys).transform_values { |p| p[:value] } == expected
raise unless fields.fetch(:bankPaths)[:items].size == 2
raise unless sram.elaborate.native_graph[:modules].last[:objects].empty?
puts 'Checked property values, static assertions and SRAM descriptions in Ruby.'

if ENV.fetch('BACKENDS', 'ruby').split(',').any? { |name| name != 'ruby' }
  firrtl = MetadataBench.export(:firrtl)
  %w[propassert integer_add integer_mul integer_and integer_not integer_or integer_shr integer_shl
     prop_eq bool_and bool_or bool_xor list_concat string_concat].each do |op|
    raise "Missing #{op}" unless firrtl.include?(op)
  end
  raise 'list_contains is unavailable in this firtool' if firrtl.include?('list_contains')
  hw = MetadataBench.export(:hw_mlir)
  raise hw unless hw.include?('om.object @Bank') && hw.include?('om.object @Device')
  om = MetadataBench.export(:object_model)
  %w[4128 1032 ram-A].each { |value| raise om unless om.include?(value) }
  raise om unless om.include?('om.elaborated_object @Bank') && om.include?('om.elaborated_object @Device')
  definition = MultiBank.elaborate
  graph = definition.native_graph
  banks = graph.fetch(:modules).map { |mod| mod.fetch(:name) } - [graph.fetch(:top)]
  raise 'Expected two specialized banks' unless banks.uniq.size == 2
  paths = definition.export(:object_model).fetch('text').lines.grep(/om\.frozenpath_create/)
  banks.each do |name|
    raise paths.inspect unless paths.any? { |p| p.include?("#{name}>source") }
  end
  model = sram.export(:object_model, parameters: config)
  raise model unless model.include?('om.elaborated_object @SRAMDescription')
  %w[storage_0 storage_1].each { |bank| raise model unless model.include?(bank) }
  puts 'CIRCT verified property expressions, SRAM bank paths, nested objects and assertions.'
end
