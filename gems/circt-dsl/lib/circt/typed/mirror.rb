# frozen_string_literal: true

module CIRCT
  module Typed
    class Type
      # Structural equality is stricter than connection compatibility.
      # Compare widths even when one type asks the compiler to infer them.
      def equivalent?(other, directions: true)
        return false unless other.is_a?(Type) && kind == other.kind && width == other.width &&
                            const? == other.const? && length == other.length && layer == other.layer
        return false if directions && flipped? != other.flipped?
        return codes.equal?(other.codes) if codes
        return element.equivalent?(other.element, directions: directions) if element
        return true unless fields

        fields.keys == other.fields.keys && fields.all? do |key, ty|
          ty.equivalent?(other[key], directions: directions)
        end
      end
    end

    # Read-only navigation over an elaboration. Never use Value#[] here:
    # selecting a field during construction would insert a new hardware item.
    class Mirror
      attr_reader :parent, :path, :design

      def initialize(design, parent = nil, instance = nil)
        @design, @parent, @instance = design, parent, instance
        @path = parent ? [*parent.path, parent.design.items.fetch(instance).fetch(:name)].freeze : [].freeze
        @children = design.children.to_h do |id, child|
          [id, self.class.new(child, self, id)]
        end.freeze
        freeze
      end

      def generator = @design.klass
      def name = @design.name
      def source_location = @design.loc&.dup
      def parameters = @design.params.dup.freeze

      def [](*parts)
        first, *rest = parts
        value = @design[first]
        if (child = @children[value.id])
          return rest.empty? ? child : child[*rest]
        end
        Signal.new(self, value.id, value.type.canonical_path(rest))
      end

      def signal(id)
        return nil unless id
        value = @design.values.fetch(id)
        return Signal.new(self, id, []) if value.root == id
        child = @children[value.root]
        child ? child[*value.path] : Signal.new(self, value.root, value.path)
      end

      def instances(klass = nil, deep: false)
        result = @children.values
        result = result.flat_map { |c| [c, *c.instances(deep: true)] } if deep
        klass ? result.select { |c| c.generator <= klass } : result
      end

      def definitions(klass = nil, deep: true)
        instances(klass, deep: deep).uniq { |inst| [inst.generator, inst.design.native_graph] }
      end

      def ports = @design.ports.values.map { |port| signal(port.id) }
      def registers(deep: false) = select(:reg, deep: deep)
      def wires(deep: false) = select(:wire, deep: deep)

      def select(*kinds, deep: false)
        local = @design.items.each_index.filter_map do |id|
          Signal.new(self, id, []) if kinds.empty? || kinds.include?(@design.items[id][:op])
        end
        return local unless deep
        local + @children.values.flat_map { |child| child.select(*kinds, deep: true) }
      end

      def operations(kind = nil, deep: false)
        all = select(:prim, :intrinsic, deep: deep)
        kind ? all.select { |signal| signal.name.to_s == kind.to_s } : all
      end

      def memories(sync: nil, deep: false)
        all = select(:memory, deep: deep)
        sync.nil? ? all : all.select { |memory| memory.synchronous? == sync }
      end

      def checks(kind = nil, deep: false)
        local = @design.checks.filter_map do |check|
          next if kind && kind != check.fetch(:kind)
          check.merge(path: [*path, check[:name]], clock: signal(check[:clock]), enable: signal(check[:enable]),
                      predicate: signal(check[:predicate])).freeze
        end
        return local unless deep
        local + @children.values.flat_map { |child| child.checks(kind, deep: true) }
      end

      Driver = Struct.new(:source, :guards, :location, keyword_init: true) do
        def invalidated? = source.nil?
      end

      def drivers(id, member)
        value = @design.values.fetch(id)
        if parent && value.direction != :duplex && %i[input output].include?(@design.items[id][:op]) &&
           Typed.input_leaf?(value, member)
          return parent.drivers(@instance, [@design.items[id][:name], *member])
        end
        Array(@design.drivers[id]).filter_map do |path, guards, src|
          next unless path.size == member.size && path.zip(member).all? { |a, b| a.is_a?(Value) || a == b }
          predicates = guards.map { |index, positive| [signal(index), positive].freeze }
          path.zip(member).each { |a, b| predicates << [signal(a.id), b].freeze if a.is_a?(Value) }
          Driver.new(source: signal(src), guards: predicates.freeze, location: signal(src)&.source_location).freeze
        end
      end

      class Signal
        attr_reader :owner, :id, :member

        def initialize(owner, id, member)
          @owner, @id, @member = owner, id, member.freeze
          freeze
        end

        def name = item[:name] || :"value_#{id}"
        def path = [*owner.path, name, *member]
        def kind = item[:op]
        def type = owner.design.types.fetch(id)&.[](*member)
        def width = type&.width
        def port? = %i[input output].include?(kind)
        def register? = kind == :reg
        def wire? = kind == :wire
        def source_location = item[:loc]&.dup
        def clock = owner.signal(item[:clock])
        def reset = owner.signal(item[:reset])
        def address = owner.signal(item[:addr])
        def depth = item[:depth]
        def synchronous? = item[:sync]
        def readers = ports_for(:read)
        def writers = ports_for(:write)

        def direction
          return :internal unless port?
          return :inout if type.kind == :analog
          Typed.input_leaf?(owner.design.values[id], member) ? :input : :output
        end

        def leaves
          return [self] unless type&.aggregate?
          type.each_leaf.map { |suffix, _, _| self.class.new(owner, id, member + suffix) }
        end

        def drivers
          return leaves.flat_map(&:drivers) if type&.aggregate?
          owner.drivers(id, member)
        end

        protected

        def item = owner.design.items.fetch(id)
        def ports_for(op) = owner.select(op).select { |ref| ref.item[:memory] == id }
      end
    end

    class Definition
      def mirror = Mirror.new(self)
    end

    module PortAccess
      def mirror = definition.mirror
    end
  end

  class TypedRawComponent
    def self.mirror(**options) = elaborate(**options).mirror
  end
end
