# frozen_string_literal: true

module CIRCT
  module Test
    # Hardware tests expose an explicit init signal. The user test runs
    # with init as the default register reset and assertion disable.
    class Harness < TypedRawComponent
      input :clock, clock_type
      input :init, bool
      output :done, bool
      output :success, bool

      def self.test(&block)
        raise ArgumentError, 'Expected a hardware test' unless block
        behavior { with_clock_and_reset(clock, init, &block) }
      end
    end

    TestResult = Struct.new(:cycles, :seed, :coverage, keyword_init: true)

    # FIRRTL markers are also executable by name. Preserve arbitrary
    # metadata on export. Forward only recognized controls to the runner.
    def self.run_test(generator, name, parameters: {}, choices: {}, layers: nil, **options)
      design = generator.elaborate(choices: choices, layers: layers, **parameters)
      test = design.tests.find { |marker| marker[:name] == name.to_sym }
      raise ArgumentError, "Unknown test #{name} on #{design.name}" unless test
      config = {parameters: parameters, choices: choices, layers: layers}
      if test[:kind] == :formal
        controls = test[:params].slice(:bound)
        generator.prove(**config, **controls, **options)
      else
        controls = test[:params].slice(:max_cycles, :init_cycles, :seed, :timeout)
        simulate_test(generator, **config, **controls, **options)
      end
    rescue Typed::Error => e
      raise e.class, "#{name}: #{e.message}", e.backtrace
    end

    def self.simulate_test(generator, max_cycles:, init_cycles: 1, **options)
      simulate_raw(generator, **options) do |dut|
        dut.reset(:init, cycles: init_cycles)
        start = dut.cycle
        dut.step_until(:done, true, max_cycles: max_cycles)
        dut.expect(:success, true, 'hardware test failed')
        TestResult.new(cycles: dut.cycle - start, seed: dut.seed, coverage: dut.coverage.dup.freeze).freeze
      end
    end

    # Each configuration gets a fresh session and an independent reset.
    # Keys identify the failing test even when a generator is reused.
    def self.simulate_tests(tests, **options)
      raise ArgumentError, 'Expected a nonempty hash of tests' unless tests.is_a?(Hash) && !tests.empty?
      tests.to_h do |name, spec|
        generator, parameters = spec.is_a?(Array) ? spec : [spec, {}]
        [name, simulate_test(generator, **options, parameters: parameters)]
      rescue Typed::Error => e
        raise e.class, "#{name}: #{e.message}", e.backtrace
      end
    end
  end
end

module CIRCT
  module Test
    # Apply only to the private elaboration of one test. Use a random
    # stream separate from stimulus, shared by the whole instance tree.
    def self.seed_state(design, mode, seed)
      unless %i[all registers memories].include?(mode) && seed.is_a?(Integer)
        raise ArgumentError, 'Expected an integer seed and randomize: :all, :registers or :memories'
      end
      rng = Random.new(seed)
      word = lambda do |ty|
        raise Typed::Unsupported, "Cannot randomize #{ty.inspect}" unless ty.integer? && ty.width.positive?
        value = ty.codes ? ty.codes.values.sample(random: rng) : ty.cast(rng.rand(1 << ty.width))
        value.to_s
      end
      visit = lambda do |unit|
        unit.remember_startup
        unit.items.each_with_index do |item, id|
          type = unit.types[id]
          case item[:op]
          when :reg
            next if mode == :memories || item[:preset] || type.width.zero?
            item[:type] = type.wire_type
            item[:preset] = type.each_leaf.map { |_, ty, _| word.call(ty) }
          when :memory
            next if mode == :registers || item[:initial]
            item[:initial] = Array.new(item[:depth]) { word.call(type) }
          when :instance
            visit.call(unit.children.fetch(id))
          end
        end
      end
      visit.call(design)
    end
    private_class_method :seed_state
  end
end
