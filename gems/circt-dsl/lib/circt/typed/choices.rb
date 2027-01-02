# frozen_string_literal: true

module CIRCT
  module Typed
    # Collect the values already built by each arm. Only explicit writes
    # participate in that arm's priority at each destination.
    class StatementChoices
      def initialize(owner, selector)
        @owner, @selector = owner, selector
        @arms = selector ? {} : []
        @fallback, @outputs = {}, {}
      end

      def when(label, &block)
        @arms[label] = capture(&block)
        self
      end

      def when_cond(condition, &block)
        @arms << [condition, capture(&block)]
        self
      end

      def default(&block)
        @fallback = capture(&block)
        self
      end
      alias else_do default

      def emit
        @outputs.each do |key, (dst, _, loc)|
          pairs = []
          @arms.each do |guard, writes|
            pairs << [guard, writes[key][1]] if writes.key?(key)
          end
          fallback = @fallback.key?(key) ? @fallback.fetch(key)[1] : 0
          @owner.at_source(loc) do
            src = if @selector
                    @owner.case_expr(@selector, pairs.to_h, width: dst.width, default: fallback)
                  else
                    @owner.choose(pairs, fallback, dst.width)
                  end
            @owner.connect(dst, src)
          end
        end
      end

      private

      def capture(&block)
        writes = @owner.capture_writes(&block)
        @outputs.merge!(writes)
        writes
      end
    end

    class ExpressionChoices
      def initialize(owner, width)
        @owner, @width, @pairs = owner, width, []
      end

      def when_cond(condition, value)
        @pairs << [condition, value]
        self
      end

      def else_val(value) = @owner.choose(@pairs, value, @width)
    end

    class Value
      Guard = Struct.new(:value, :condition) do
        def otherwise(other)
          value.owner.guarded_value(condition, value, other)
        end
      end

      def when_true(condition) = Guard.new(self, condition)
    end

    class Definition
      # A clocked mux keeps its first arm's width. Combinational choices
      # use the widest arm and extend unsized negative integers to that width.
      def mux(condition, yes, no)
        return typed_mux(condition, yes, no) unless numeric_arms?(yes, no)
        if @sequential
          yes = clocked_literal(yes)
          no = clocked_literal(no)
          width = yes.width
        elsif negative_integer?(yes) || negative_integer?(no)
          width = [choice_width(yes), choice_width(no)].max
        end
        select_value(condition, yes, no, width)
      end
      alias if_else mux

      def guarded_value(condition, yes, no)
        no = clocked_literal(no) if @sequential
        return typed_mux(condition, yes, no) unless numeric_arms?(yes, no)
        select_value(condition, yes, no, [choice_width(yes), choice_width(no)].max)
      end

      def if_chain(width: 8, &block)
        return ExpressionChoices.new(self, width) unless block
        collect_choices(nil, &block)
      end

      def case_of(selector, mapping = nil, &block)
        return collect_choices(selector, &block) if block
        case_select(selector, mapping.except(:default), default: mapping.fetch(:default, 0))
      end

      def case_select(selector, cases, default: 0)
        if @sequential
          first = cases.values.first
          width = first.is_a?(Value) ? first.width : 8
        else
          width = cases.each_value.reduce(choice_width(default)) { |n, value| [n, choice_width(value)].max }
        end
        case_expr(selector, cases, default: default, width: width)
      end

      def case_expr(selector, cases, width:, default: nil)
        selector = coerce_value(selector)
        pairs = cases.filter_map do |labels, arm|
          # Match labels as mathematical integers. Masking an unreachable
          # negative label would shadow a valid positive one. Keep the width
          # determined from all choices, including unreachable arms.
          tests = Array(labels).filter_map do |label|
            if label.is_a?(Integer) && selector.type.width
              next unless selector.type.cast(label) == label
            end
            selector == label
          end
          [tests.reduce(:|), arm] unless tests.empty?
        end
        choose(pairs, default || 0, width)
      end

      def choose(pairs, fallback, width)
        result = sized_arm(fallback, width)
        pairs.reverse_each do |condition, value|
          result = typed_mux(condition, sized_arm(value, width), result)
        end
        result
      end

      private

      def collect_choices(selector, &block)
        choices = StatementChoices.new(self, selector)
        block.arity.zero? ? choices.instance_eval(&block) : instance_exec(choices, &block)
        choices.emit
      end

      def numeric_arms?(yes, no)
        [yes, no].all? { |a| a.is_a?(Integer) || (a.is_a?(Value) && %i[uint bool].include?(a.type.kind)) }
      end

      def negative_integer?(value) = value.is_a?(Integer) && value.negative?

      def clocked_literal(value)
        value.is_a?(Integer) ? lit(value, width: [value.bit_length, 1].max) : value
      end

      def choice_width(value)
        return value.width if value.is_a?(Value)
        return 1 unless value.is_a?(Integer)
        value.negative? ? value.bit_length + 1 : [value.bit_length, 1].max
      end

      def sized_arm(value, width)
        return lit(value, width: width) if value.is_a?(Integer)
        value = coerce_value(value)
        value.type.width == width ? value : value.resize(width)
      end

      def select_value(condition, yes, no, width)
        return typed_mux(condition, yes, no) unless width
        typed_mux(condition, sized_arm(yes, width), sized_arm(no, width))
      end
    end
  end
end
