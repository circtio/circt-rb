# frozen_string_literal: true

require 'circt/core'
require 'rhdl/codegen/circt/mixed_sources'

module RHDL
  module Codegen
    module CIRCT
      # Only partial and historical assembly needs the compatibility reader.
      autoload :Import, 'rhdl/codegen/circt/import'
    end
  end
end

module CIRCT
  module Import
    # Return the typed report for a verified translation unit. Executable
    # designs enter through CIRCT.compile, including mixed-source inputs.
    def self.from_mlir(text, **options)
      RHDL::Codegen.import_circt_mlir(text, **options)
    end
  end
end

require 'rhdl/codegen/circt/source/report'

module CIRCT
  module Import
    # Read a translation unit with its source structure intact. Paths, define
    # values and parameter overrides are passed as data, never shell programs.
    def self.from_source(path, frontend:, top: nil, **options)
      source = RHDL::Codegen::CIRCT::Source
      case frontend.to_sym
      when :verilog, :systemverilog
        require 'rhdl/codegen/circt/source/verilog'
        source::Verilog.read(File.expand_path(path), top: top, **options)
      when :firrtl, :chirrtl
        from_firrtl(File.read(path), top: top, path: File.expand_path(path), **options)
      else
        raise ArgumentError, "Unsupported source frontend #{frontend.inspect}"
      end
    rescue RHDL::Codegen::CIRCT::Source::Error, RHDL::Codegen::CIRCT::FrontendError, SystemCallError => e
      source::Report.failure(top, frontend, e)
    end

    def self.from_firrtl(text, top: nil, path: nil, **options)
      require 'rhdl/codegen/circt/source/firrtl'
      RHDL::Codegen::CIRCT::Source::FIRRTL.read(text, top: top, path: path, **options)
    rescue RHDL::Codegen::CIRCT::Source::Error, RHDL::Codegen::CIRCT::FrontendError, SystemCallError => e
      RHDL::Codegen::CIRCT::Source::Report.failure(top, :firrtl, e)
    end
  end
end
