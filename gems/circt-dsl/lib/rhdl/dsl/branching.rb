# frozen_string_literal: true

module RHDL
  module DSL
    # Collect writes independently for each arm, then select one expression
    # per output. The evaluators supply capture_branch and write_branch for
    # their own signal representation, so Ruby execution never needs CIRCT IR.
    module Branching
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
