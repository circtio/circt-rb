# frozen_string_literal: true

module RHDL
  module DSL
    # Collect writes independently for each arm, then select one expression
    # per output. The evaluators supply capture_branch and write_branch for
    # their own signal representation, so Ruby execution never needs CIRCT IR.
    module Branching
      # The width of a choice is fixed at elaboration, independently of
      # which arm is selected. Raw negative integers use two's complement.
      def self.width(value)
        return value.width if value.respond_to?(:width)
        return 1 unless value.is_a?(Integer)

        value.negative? ? value.bit_length + 1 : [value.bit_length, 1].max
      end

      def self.case_width(cases, fallback)
        result = width(fallback)
        cases.each_value { |value| result = [result, width(value)].max }
        result
      end

      # Both legacy expression representations preserve ordered writes in
      # one arm until lowering. A read after a write sees the value limited
      # to the destination's width, with no changes to sibling branches.
      module OrderedWrites
        attr_reader :assignments, :name

        def to_ir(cache = nil)
          cache ||= {}
          bindings = cache[[self.class, @assignments.object_id]] ||= begin
            values = cache.fetch(:bindings, {}).dup
            @assignments.each do |write|
              expr = write[:expr].to_ir(bindings: values)
              if expr.width != write[:width]
                expr = RHDL::Codegen::CIRCT::IR::Resize.new(expr: expr, width: write[:width])
              end
              values[write[:target]] = expr
            end
            values
          end
          bindings.fetch(@name)
        end
      end

      class Branches
        def initialize(arms, &capture)
          @arms = arms
          @fallback = {}
          @capture = capture
        end

        def when(label, &block)
          @arms[label] = @capture.call(block)
          self
        end

        def when_cond(condition, &block)
          @arms << [condition, @capture.call(block)]
          self
        end

        def default(&block)
          @fallback = @capture.call(block)
          self
        end
        alias else_do default

        def each_output
          outputs = {}
          @arms.each do |key, assignments|
            assignments.each { |name, expr| (outputs[name] ||= []) << [key, expr] }
          end
          @fallback.each_key { |name| outputs[name] ||= [] }
          outputs.each { |name, choices| yield name, choices, @fallback[name] }
        end
      end

      def case_of(selector, &block)
        collect_branches({}, block).each_output do |target, choices, fallback|
          write_branch(target) do |width|
            case_expr(selector, choices.to_h, default: fallback || 0, width: width)
          end
        end
      end

      def if_chain(&block)
        collect_branches([], block).each_output do |target, choices, fallback|
          write_branch(target) do |width|
            result = fallback || lit(0, width: width)
            choices.reverse_each { |condition, expr| result = mux(condition, expr, result) }
            result
          end
        end
      end

      private

      def collect_branches(arms, block)
        branches = Branches.new(arms) { |arm| capture_branch(&arm) }
        # With an explicit builder, keep the evaluator as self so predicates
        # can refer to ports, parameters and locals directly.
        if block.arity.zero?
          branches.instance_eval(&block)
        else
          instance_exec(branches, &block)
        end
        branches
      end
    end
  end
end
