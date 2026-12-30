# frozen_string_literal: true

require 'tsort'
require_relative '../flat_names'

module RHDL
  module Codegen
    module CIRCT
      module FIRRTL
        # TypedView checks the contents of each definition, treating instances
        # as sources. Prove that no combinational cycle crosses those boundaries
        # without copying the contents of every instance. For each output bit
        # a mask records all input bits that can reach it without a register.
        # A possible cycle still needs the exact hold check on inlined logic.
        class Feedback
          include TSort
          Summary = Struct.new(:inputs, :outputs)

          def self.independent?(hierarchy)
            summaries = {}
            hierarchy.each_value do |mod|
              return false if mod.external? || mod.ports.any? { |port| port.width.zero? }

              summary = new(mod, summaries).analyze
              return false unless summary

              summaries[mod.name] = summary
            end
            true
          end

          def initialize(mod, summaries)
            @children = summaries
            @widths = []
            @producers = []
            @inputs = []
            @input_mask = {}
            @roots = []
            @edges = {}
            @support = {}
            mod.ports.select { |p| p.direction == :in }.each_with_index do |port, id|
              @widths[id] = port.width
              port.width.times do |bit|
                @input_mask[node(id, bit)] = 1 << @inputs.length
                @inputs << [id, bit]
              end
            end
            mod.operations.each do |op|
              @outputs = op.operands if op.name == 'hw.output'
              op.results.each_with_index do |result, i|
                @widths[result.id] = [result.width, 1].max
                @producers[result.id] = [op, i]
                @roots << result.id if op.name == 'hw.instance'
              end
            end
            @roots.concat(@outputs)
          end

          def analyze
            # Dependency components arrive first. A local latch may form a
            # component by itself, so join its external dependencies once.
            each_strongly_connected_component do |group|
              mask = 0
              group.each do |key|
                edges = @edges.delete(key)
                producer = @producers[key >> 32]
                if producer && producer.first.name == 'hw.instance' && (group.size > 1 || edges.include?(key))
                  return nil
                end
                mask |= @input_mask.fetch(key, 0)
                edges.each { |other| mask |= @support.fetch(other, 0) }
              end
              group.each { |key| @support[key] = mask }
            end
            Summary.new(@inputs, @outputs.map do |id|
              @widths.fetch(id).times.map { |bit| @support.fetch(node(id, bit)) }
            end)
          end

          private

          # Both quantities are unsigned 32-bit integers in the host record.
          def node(id, bit)
            (id << 32) | bit
          end

          def tsort_each_node
            @roots.each do |id|
              @widths.fetch(id).times { |bit| yield node(id, bit) }
            end
          end

          def tsort_each_child(key, &block)
            @edges[key] = dependencies(key >> 32, key & 0xffffffff)
            @edges[key].each(&block)
          end

          def dependencies(id, bit)
            op, result = @producers[id]
            return [] unless op

            args = op.operands
            case op.name
            when 'hw.instance'
              child = @children.fetch(op.attributes.fetch('moduleName'))
              children(args, child.inputs, child.outputs.fetch(result).fetch(bit))
            when *FlatNames::REGISTERS, 'seq.firmem'
              []
            when 'seq.firmem.read_port'
              memory = @producers.fetch(args.first).first
              return [] if memory.attributes.fetch('readLatency').split.first == '1'

              all_bits([args[1], args[3]].compact)
            when 'hw.wire', 'comb.and', 'comb.or', 'comb.xor'
              args.map { |arg| node(arg, bit) }
            when 'comb.mux'
              [node(args[0], 0), node(args[1], bit), node(args[2], bit)]
            when 'comb.extract'
              [node(args.first, bit + Integer(op.attributes.fetch('lowBit').split.first, 0))]
            when 'comb.replicate'
              [node(args.first, bit % @widths.fetch(args.first))]
            when 'comb.concat'
              args.reverse_each do |arg|
                width = @widths.fetch(arg)
                return [node(arg, bit)] if bit < width

                bit -= width
              end
              raise ArgumentError, 'Invalid concat width'
            else
              # Unknown lane mappings can only increase the dependency set.
              all_bits(args)
            end
          end

          def all_bits(ids)
            ids.flat_map { |id| @widths.fetch(id).times.map { |bit| node(id, bit) } }
          end

          def children(args, inputs, mask)
            result = []
            until mask.zero?
              low = mask & -mask
              port, bit = inputs.fetch(low.bit_length - 1)
              result << node(args.fetch(port), bit)
              mask -= low
            end
            result
          end
        end
      end
    end
  end
end
