# frozen_string_literal: true

module CIRCT
  module Typed
    # A logical aggregate word is made up of scalar banks. A Vec mask bit
    # controls every bank in the corresponding element, including bundles.
    class Memory
      attr_reader :name, :type, :depth, :sync, :read_under_write

      def initialize(owner, name, type, depth:, sync:, read_under_write:)
        @owner, @name, @type, @depth, @sync = owner, name, type.resolve(owner).passive, depth, sync
        @read_under_write = read_under_write
        raise Error, "Invalid depth #{depth.inspect}" unless depth.is_a?(Integer) && depth.between?(1, 0xffff_ffff)
        raise Error, 'Expected a sized memory element' unless @type.width&.positive?
        unless (sync ? %i[old new undefined] : [:undefined]).include?(read_under_write)
          raise Error, 'Only synchronous memories support old or new read-under-write'
        end
        @banks = {}
        @type.each_leaf do |path, leaf, _|
          raise Error, 'Expected sized integer memory leaves' unless leaf.integer? && leaf.width.positive?
          key = [name, *path].join('_').to_sym
          @banks[path] = owner.add(leaf, op: :memory, name: key, type: leaf.wire_type, depth: depth,
                                   sync: sync, read_under_write: read_under_write)
        end
      end

      def read(address, enable: true, clock: nil)
        addr, cond, clk = port(address, enable, clock)
        result = @owner.wire(@owner.unique('word'), type) if type.aggregate?
        @banks.each do |path, bank|
          item = @owner.add(bank.type, op: :read, memory: bank.id, addr: addr.id, enable: cond.id, clock: clk.id)
          return item if path.empty?
          @owner.connect(path.reduce(result, :[]), item)
        end
        result
      end
      alias [] read

      def write(address, data, enable: true, mask: nil, clock: nil)
        addr, cond, clk = port(address, enable, clock)
        data = @owner.coerce_value(data, type, exact: true)
        @owner.check_types(type, data.type)
        if mask
          raise Error, 'A write mask requires a Vec memory' unless type.kind == :vec
          expected = @owner.vec(type.length, @owner.bool)
          mask = @owner.coerce_value(mask, expected)
          @owner.check_types(expected, mask.type)
          raise Error, 'Write mask must have one bit per element' unless mask.width == type.length
        end
        @banks.each do |path, bank|
          value = path.reduce(data, :[])
          active = mask ? cond & mask[path.first] : cond
          @owner.add(nil, op: :write, memory: bank.id, addr: addr.id, enable: active.id, clock: clk.id, data: value.id)
        end
        self
      end

      def []=(address, data)
        write(address, data)
      end

      def read_write(address, data, enable:, write:, mask: nil, clock: nil)
        mode = @owner.coerce_value(write, @owner.bool)
        active = @owner.coerce_value(enable, @owner.bool)
        self.write(address, data, enable: active & mode, mask: mask, clock: clock)
        read(address, enable: active & !mode, clock: clock)
      end

      private

      def port(address, enable, clock)
        clk = clock || @owner.clock
        raise Error, 'Expected a memory port clock' unless @owner.owned(clk).type.kind == :clock
        if read_under_write == :new
          @common_clock ||= clk.id
          raise Error, 'Write-first ports must share a clock' unless @common_clock == clk.id
        end
        addr = @owner.coerce_value(address)
        raise Error, 'Expected unsigned address' unless %i[uint bool].include?(addr.type.kind)
        [addr.resize([(depth - 1).bit_length, 1].max), @owner.guarded(enable), clk]
      end
    end

    class Definition
      def memory(name, type, depth:, sync: false, read_under_write: :undefined)
        Memory.new(self, name, type, depth: depth, sync: sync, read_under_write: read_under_write)
      end

      def sync_read_mem(name, type, depth:, read_under_write: :undefined)
        memory(name, type, depth: depth, sync: true, read_under_write: read_under_write)
      end

      def guarded(enable)
        cond = coerce_value(enable, bool)
        raise Error, 'Expected one-bit enable' unless cond.type.integer? && cond.width == 1
        @branches.reduce(cond) do |value, (index, positive)|
          signal = @values.fetch(index)
          value & (positive ? signal : !signal)
        end
      end
    end
  end
end
