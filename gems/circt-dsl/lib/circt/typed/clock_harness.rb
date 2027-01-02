# frozen_string_literal: true

module CIRCT
  module Typed
    # Some engines sample clocks at eval(), others remember the level
    # at eval() and only sample storage on tick(). Give each storage clock
    # a sense output and a drive input in the *test harness*. The design
    # still computes its own clock, including any gating. Clock-as-data,
    # asynchronous resets, enables and the data path remain connected.
    # The ordinary FIRRTL and model exports never pass through this code.
    class ClockHarness
      REFERENCES = %i[arg by init reset addr enable memory data dst src cond].freeze

      def self.attach(graph)
        ports = {}
        graph.fetch(:modules).each do |mod|
          ports[mod.fetch(:name)] = new(mod, ports).attach
        end
        ports.fetch(graph.fetch(:top))
      end

      def initialize(mod, children)
        @mod, @children = mod, children
        @items, @body, @ports = [], [], []
        @names = mod[:items].filter_map { |item| item[:name]&.to_s }.to_h { |n| [n, true] }
      end

      def attach
        storage = @mod[:items].filter_map { |item| item[:clock] }.uniq
        # An operation can only use an earlier item. Add drive ports up
        # front, rebasing local references but leaving widths, indices,
        # parameters, names and all other literal data alone.
        @offset = storage.length
        storage.each_with_index { |id, n| drive(n, @mod[:items].fetch(id)[:loc]) }
        @mod[:items].each do |item|
          op = rebase(item)
          op[:clock] = storage.index(item[:clock]) if item[:clock]
          @items << op
        end
        @body = @mod[:body].map { |stmt| rebase(stmt) }
        if @mod[:domains]
          @mod[:domains] = @mod[:domains].map { |d| d.merge(signals: d[:signals].map { |id| id + @offset }) }
        end
        storage.each_with_index do |id, n|
          loc = @mod[:items][id][:loc]
          sense(n, add(op: :prim, name: :asUInt, args: [id + @offset], loc: loc), loc)
        end
        @mod[:items].each_with_index do |item, id|
          next unless item[:op] == :instance
          @children.fetch(item[:module]).each do |stimulus, response|
            loc = item[:loc]
            n = @ports.size
            dst = add(op: :field, arg: id + @offset, name: stimulus, loc: loc)
            src = add(op: :field, arg: id + @offset, name: response, loc: loc)
            @body << {op: :connect, dst: dst, src: drive(n, loc), loc: loc}
            sense(n, src, loc)
          end
        end
        @mod[:items], @mod[:body] = @items, @body
        @ports
      end

      private

      def rebase(item)
        return item if @offset.zero?
        copy = item.dup
        item.each do |key, value|
          next if value.nil?
          case key
          when *REFERENCES then copy[key] = value + @offset
          when :args then copy[key] = value.map { |id| id + @offset }
          when :then, :otherwise, :body then copy[key] = value.map { |stmt| rebase(stmt) }
          end
        end
        copy
      end

      def add(**item)
        @items << item
        @items.length - 1
      end

      def drive(n, loc)
        prefix = "circt_clock_#{n}"
        prefix += '_' while @names["#{prefix}_drive"] || @names["#{prefix}_sense"]
        @ports << [:"#{prefix}_drive", :"#{prefix}_sense"]
        add(op: :input, name: @ports[n][0], type: {kind: :clock}, loc: loc)
      end

      def sense(n, src, loc)
        dst = add(op: :output, name: @ports[n][1], type: {kind: :uint, width: 1}, loc: loc)
        @body << {op: :connect, dst: dst, src: src, loc: loc}
      end
    end
  end
end
