# frozen_string_literal: true

# Profiles one of the IO benchmarks with vernier. Not intended for upstream.
#
# Usage (from lang/ruby):
#   BUNDLE_GEMFILE=benchmarks/Gemfile bundle exec ruby --yjit benchmarks/profile.rb encode [iterations]
#
# Prints a summary of the hottest methods and writes a profile that can be viewed with
# https://vernier.prof to benchmarks/<name>.json

require_relative 'io_benchmark'
require 'vernier'

name = ARGV.fetch(0)
iterations = Integer(ARGV.fetch(1, 200))
blk = IOBenchmark::BENCHMARKS.fetch(name)
iterations.times { blk.call } # warm up YJIT

output = File.join(__dir__, "#{name.tr(' ()', '_')}.json")
result = Vernier.profile(out: output, interval: 50) do
  iterations.times { blk.call }
end

puts result.to_markdown
