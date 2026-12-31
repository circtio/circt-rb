# frozen_string_literal: true

module CIRCT
  module Test
    def self.with_directory(parent: nil, &block)
      raise ArgumentError, 'A temporary test directory requires a block' unless block
      require 'tmpdir'
      Dir.mktmpdir('circt-test-', parent, &block)
    end

    # LLVM FileCheck is needed only for tests that inspect compiler output.
    def self.file_check(output, checks, prefix: 'CHECK')
      raise ArgumentError, 'Invalid check prefix' unless /\A[A-Za-z_][A-Za-z_0-9-]*\z/.match?(prefix)
      require 'open3'
      with_directory do |dir|
        file = File.join(dir, 'expectations.txt')
        File.write(file, checks)
        path = File.join(ENV.fetch('CIRCT_ROOT', ''), 'bin', 'FileCheck')
        tool = File.executable?(path) ? path : 'FileCheck'
        result, status = Open3.capture2e(tool, "--check-prefix=#{prefix}", file, stdin_data: output)
        raise Failure, "FileCheck failed\n#{result}" unless status.success?
      end
      true
    rescue Errno::ENOENT
      raise Typed::Unsupported, 'Install the CIRCT tools with FileCheck to run output checks'
    end
  end
end
