# frozen_string_literal: true

# The isolated gem installation and integration workspace share the same
# list. Files without a simulator loop still run during the portable check.
module TypedSuite
  PORTABLE = %w[
    arithmetic aggregates inference wide diagnostics memory images ip decode interfaces
    reflection domains metadata generators composition controls verification harness power_on
  ].freeze
  ADVANCED = %w[advanced properties exports].freeze

  def self.verify!
    files = Dir[File.join(__dir__, 'typed/*.rb')].map { |path| File.basename(path, '.rb') }
    return if files.sort == (PORTABLE + ADVANCED).sort

    raise 'Register every test/typed script exactly once in test/typed_suite.rb'
  end
end
