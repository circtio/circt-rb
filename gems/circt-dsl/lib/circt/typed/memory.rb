# frozen_string_literal: true

module CIRCT
  module Typed
    # Resolve file data at elaboration. Construction documents and saved
    # models contain only the word bits, never machine-specific paths.
    class MemoryImage
      def initialize(path, radix)
        data = File.read(path).gsub(%r{//[^\n]*|/\*.*?\*/}m, ' ')
        @words = {}
        address = 0
        digits = radix == 2 ? /\A[01]+\z/ : /\A[\da-fA-F]+\z/
        data.split.each do |token|
          word = token.delete('_')
          if word.match?(/\A@[\da-fA-F]+\z/)
            address = Integer(word[1..], 16)
            next
          end
          raise Error, "#{path}: expected two-state base-#{radix} digits, got #{token}" unless digits.match?(word)
          raise Error, "#{path}: duplicate address #{address}" if @words.key?(address)
          @words[address] = Integer(word, radix)
          address += 1
        end
        @words.freeze
        freeze
      end

      def words(depth)
        values = []
        @words.keys.sort.each_with_index do |key, index|
          raise Error, "Image missing address #{index}" if key != index
          raise Error, "Image exceeds memory depth #{depth}" if index >= depth
          values << @words.fetch(key)
        end
        values
      end
    end

    module Types
      def hex_file(path) = MemoryImage.new(path, 16)
      def binary_file(path) = MemoryImage.new(path, 2)
    end

    # A logical aggregate word is made up of scalar banks. A Vec mask bit
    # controls every bank in the corresponding element, including bundles.
    class Memory
      attr_reader :name, :type, :depth, :sync, :read_under_write

      def initialize(owner, name, type, depth:, sync:, read_under_write:, initial:)
        @owner, @name, @type, @depth, @sync = owner, name, type.resolve(owner).passive, depth, sync
        @read_under_write = read_under_write
        raise Error, "Invalid depth #{depth.inspect}" unless depth.is_a?(Integer) && depth.between?(1, 0xffff_ffff)
        raise Error, 'Expected a sized memory element' unless @type.width&.positive?
        unless (sync ? %i[old new undefined] : [:undefined]).include?(read_under_write)
          raise Error, 'Only synchronous memories support old or new read-under-write'
        end
        @initial = encode(initial) unless initial.nil?
        @banks = {}
        @type.each_leaf do |path, leaf, _|
          raise Error, 'Expected sized integer memory leaves' unless leaf.integer? && leaf.width.positive?
          key = [name, *path].join('_').to_sym
          options = @initial ? {initial: @initial.fetch(path)} : {}
          @banks[path] = owner.add(leaf, op: :memory, name: key, type: leaf.wire_type, depth: depth,
                                   sync: sync, read_under_write: read_under_write, **options)
        end
      end

      # Preserve the logical leaf order for clients that emit an object
      # model with paths to every physical FIRRTL memory.
      def bank_paths = @banks.values.map { |bank| @owner.property_path(bank) }.freeze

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
        if @initial
          @write_clock ||= clk.id
          raise Error, 'Initialized write ports must share a clock' unless @write_clock == clk.id
        end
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

      def encode(initial)
        file = initial.is_a?(MemoryImage)
        words = file ? initial.words(depth) : initial
        raise Error, "Expected #{depth} words for #{name}" unless words.is_a?(Array) && words.size == depth
        # Files hold raw bits, including two's-complement signed words.
        # Ruby arrays also accept negative values for scalar SInt memories.
        bits = @owner.uint(type.width)
        checked = words.map { |w| file || type.aggregate? ? bits.check(w) : type.check(w) }
        offsets = {}
        visit = lambda do |ty, path, low|
          if ty.aggregate?
            order = ty.keys.to_a
            order.reverse! if ty.kind == :bundle
            order.each do |key|
              visit.call(ty[key], path + [key], low)
              low += ty[key].width
            end
          else
            offsets[path] = checked.map { |w| ty.check(ty.cast(w >> low)).to_s }.freeze
          end
        end
        visit.call(type, [], 0)
        offsets.freeze
      end

      def port(address, enable, clock)
        clk = clock || @owner.clock
        raise Error, 'Expected a memory port clock' unless @owner.owned(clk).type.kind == :clock
        if read_under_write == :new
          @common_clock ||= clk.id
          raise Error, 'Write-first ports must share a clock' unless @common_clock == clk.id
        end
        addr = @owner.coerce_value(address)
        raise Error, 'Expected unsigned address' unless %i[uint bool].include?(addr.type.kind)
        # FIRRTL still expects a one-bit port on a single-word memory.
        index = depth == 1 ? @owner.lit(0, width: 1) : addr.resize((depth - 1).bit_length)
        [index, @owner.guarded(enable), clk]
      end
    end

    class Definition
      def memory(name, type, depth:, sync: false, read_under_write: :undefined, initial: nil)
        Memory.new(self, name, type, depth: depth, sync: sync, read_under_write: read_under_write, initial: initial)
      end

      def sync_read_mem(name, type, depth:, read_under_write: :undefined, initial: nil)
        memory(name, type, depth: depth, sync: true, read_under_write: read_under_write, initial: initial)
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
