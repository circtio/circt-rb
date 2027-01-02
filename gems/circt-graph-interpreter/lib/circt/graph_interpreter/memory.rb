# frozen_string_literal: true

module CIRCT
  module GraphInterpreter
    # Class-declared memories expose an Array to existing device helpers.
    # The backing store lives only in Rust. Reading one word must not copy
    # a full ROM, and writes by a clocked port must be immediately visible.
    class Memory < Array
      attr_reader :size
      alias length size

      def initialize(session, path, size, &changed)
        super()
        @session, @path, @size, @changed = session, path, size, changed
        freeze
      end

      def [](index, *rest)
        return to_a[index, *rest] unless index.is_a?(Integer) && rest.empty?
        index += size if index.negative?
        @session.read_memory(@path, offset: index).first if index.between?(0, size - 1)
      end
      alias at []
      alias slice []

      def []=(index, *data)
        unless index.is_a?(Integer) && data.size == 1
          words = to_a
          words.public_send(:[]=, index, *data)
          replace(words)
          return data.last
        end
        index += size if index.negative?
        raise IndexError, "Address outside #{@path}" unless index.between?(0, size - 1)
        @session.write_memory(@path, data, offset: index)
        @changed.call
        data.first
      end

      def to_a = @session.read_memory(@path, count: size)
      alias to_ary to_a

      def replace(words)
        raise IndexError, "Expected #{size} words for #{@path}" unless words.size == size
        @session.write_memory(@path, words)
        @changed.call
        self
      end

      def fill(*args, &block)
        replace(to_a.fill(*args, &block))
      end

      # Array's built-in readers access its C storage directly. Redirect
      # them to a snapshot, leaving structural edits such as push/pop frozen.
      mutations = %i[<< append clear concat delete delete_at delete_if insert keep_if pop prepend push shift unshift]
      readers = Array.public_instance_methods(false) - public_instance_methods(false) - mutations
      (readers + %i[dup each_with_index]).each do |name|
        next if name.end_with?('!')
        define_method(name) { |*args, **kwargs, &block| to_a.public_send(name, *args, **kwargs, &block) }
      end
    end
  end
end
