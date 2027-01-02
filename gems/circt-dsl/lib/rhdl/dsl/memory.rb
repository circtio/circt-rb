# frozen_string_literal: true

require 'rhdl/support/concern'

module RHDL
  module DSL
    # A storage declaration and its ports are immutable inputs to each
    # specialization. They never hold the contents of a running instance.
    module Memory
      extend RHDL::Support::Concern

      Port = Struct.new(:kind, :memory, :addr, :data, :clock, :enable, :loc)
      Bank = Struct.new(:element, :depth, :initial, :readonly)

      class MemoryPortBuilder
        def initialize(owner, name)
          @owner, @name = owner, name
        end

        def write_port(**options)
          @owner.sync_write(@name, **options)
        end

        def sync_read_port(output:, **options)
          @owner.sync_read(output, from: @name, **options)
        end

        def async_read_port(output:, **options)
          @owner.async_read(output, from: @name, **options)
        end
      end

      class LookupTableBuilder
        attr_reader :input_signal, :outputs, :entries, :default_values, :origin

        def initialize(origin)
          @origin = origin
          @outputs, @entries, @default_values = {}, {}, {}
        end

        def input(name, width: 8)
          @input_signal = name
        end

        def output(name, width: 1)
          @outputs[name] = width
        end

        def entry(input_val, **values)
          @entries[input_val] = values
        end

        def add_entries(hash)
          @entries.merge!(hash)
        end

        def default(**values)
          @default_values = values
        end
      end

      class_methods do
        def _memories = (@_memories ||= inherited_storage(:_memories, {}))
        def _memory_ports = (@_memory_ports ||= inherited_storage(:_memory_ports, []))
        def _lookup_tables = (@_lookup_tables ||= inherited_storage(:_lookup_tables, {}))

        def memory(name, depth:, width: nil, type: nil, initial: nil, readonly: false)
          raise ::CIRCT::Typed::Error, "Duplicate memory #{name}" if _memories.key?(name)
          element = ::CIRCT::Typed::Declaration.new(:memory, name, type, width, {}, storage_location)
          _memories[name] = Bank.new(element, depth, initial, readonly)
          yield MemoryPortBuilder.new(self, name) if block_given?
        end

        def sync_write(memory, clock:, enable:, addr:, data:)
          _memory_ports << Port.new(:write, memory, addr, data, clock, enable, storage_location)
        end

        def async_read(output, from:, addr:, enable: nil)
          _memory_ports << Port.new(:read, from, addr, output, nil, enable, storage_location)
        end

        def sync_read(output, from:, clock:, addr:, enable: nil)
          _memory_ports << Port.new(:read, from, addr, output, clock, enable, storage_location)
        end

        def lookup_table(name, &block)
          table = LookupTableBuilder.new(block.source_location)
          block.call(table)
          _lookup_tables[name] = table
        end

        private

        def inherited_storage(key, empty)
          superclass.respond_to?(key) ? superclass.public_send(key).dup : empty
        end

        def storage_location
          frame = caller_locations(2, 4).find { |f| f.path != __FILE__ }
          [frame.path, frame.lineno] if frame
        end
      end
    end
  end
end
