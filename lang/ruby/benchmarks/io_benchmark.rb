# frozen_string_literal: true

# Local benchmarks for Avro binary encoding and decoding. Not intended for upstream.
#
# Usage (from lang/ruby):
#   BUNDLE_GEMFILE=benchmarks/Gemfile bundle exec ruby --yjit benchmarks/io_benchmark.rb
#
# Environment variables:
#   AVRO_LIB    - lib directory of the Avro checkout to benchmark (default: ../lib)
#   BENCHMARKS  - comma separated list of benchmark names to run (default: all)
#   VARIANTS    - number of variant records in the large datum (default: 50)
#   PROPERTIES  - number of properties per variant (default: 10)
#   WARMUP/TIME - benchmark-ips warmup and measurement seconds (default: 2/5)

$LOAD_PATH.unshift(File.expand_path(ENV.fetch('AVRO_LIB', File.join(__dir__, '..', 'lib'))))
require 'avro'
require 'benchmark/ips'
require 'stringio'

module IOBenchmark
  VARIANTS = Integer(ENV.fetch('VARIANTS', 50))
  PROPERTIES = Integer(ENV.fetch('PROPERTIES', 10))

  MONEY = {
    type: 'record', name: 'money', fields: [
      { name: 'amount', type: { type: 'bytes', logicalType: 'decimal', precision: 12, scale: 2 } },
      { name: 'currency', type: 'string' }
    ]
  }.freeze

  PROPERTY = {
    type: 'record', name: 'property', fields: [
      { name: 'name', type: 'string' },
      { name: 'locale', type: ['null', 'string'], default: nil },
      { name: 'value', type: ['string', 'long', 'boolean', 'double', 'money'] }
    ]
  }.freeze

  IMAGE = {
    type: 'record', name: 'image', fields: [
      { name: 'url', type: 'string' },
      { name: 'width', type: 'int' },
      { name: 'height', type: 'int' },
      { name: 'checksum', type: { type: 'fixed', name: 'md5', size: 16 } }
    ]
  }.freeze

  VARIANT = {
    type: 'record', name: 'variant', fields: [
      { name: 'id', type: 'string' },
      { name: 'sku', type: ['null', 'string'], default: nil },
      { name: 'status', type: { type: 'enum', name: 'status', symbols: %w(ACTIVE INACTIVE DELETED) } },
      { name: 'weight', type: ['null', 'float'], default: nil },
      { name: 'price', type: ['null', MONEY], default: nil },
      { name: 'images', type: { type: 'array', items: IMAGE } },
      { name: 'properties', type: { type: 'array', items: PROPERTY } },
      { name: 'attributes', type: { type: 'map', values: ['null', 'string', 'long'] } },
      { name: 'updated_at', type: { type: 'long', logicalType: 'timestamp-micros' } }
    ]
  }.freeze

  PRODUCT = {
    type: 'record', name: 'product', namespace: 'bench', fields: [
      { name: 'id', type: 'string' },
      { name: 'tenant_id', type: 'long' },
      { name: 'name', type: 'string' },
      { name: 'description', type: ['null', 'string'], default: nil },
      { name: 'active', type: 'boolean' },
      { name: 'tags', type: { type: 'array', items: 'string' } },
      { name: 'variants', type: { type: 'array', items: VARIANT } },
      { name: 'created_on', type: { type: 'int', logicalType: 'date' } }
    ]
  }.freeze

  KEY = {
    type: 'record', name: 'product_key', namespace: 'bench', fields: [
      { name: 'id', type: 'string' },
      { name: 'tenant_id', type: 'long' }
    ]
  }.freeze

  PRODUCT_SCHEMA = Avro::Schema.parse(PRODUCT.to_json)
  KEY_SCHEMA = Avro::Schema.parse(KEY.to_json)

  # A reader's schema that adds a field with a default to every variant and drops the
  # product description to exercise schema resolution
  EVOLVED_PRODUCT_SCHEMA = Avro::Schema.parse(
    PRODUCT.merge(
      fields: PRODUCT[:fields].reject { |field| field[:name] == 'description' }.map do |field|
        next field unless field[:name] == 'variants'

        variant = VARIANT.merge(fields: VARIANT[:fields] + [{ name: 'origin', type: 'string', default: 'unknown' }])
        field.merge(type: { type: 'array', items: variant })
      end
    ).to_json
  )

  def self.build_product
    random = Random.new(42)
    {
      'id' => 'product-1',
      'tenant_id' => 123_456_789,
      'name' => 'A product name',
      'description' => 'A longer product description ' * 4,
      'active' => true,
      'tags' => %w(red blue green),
      'created_on' => Date.new(2024, 1, 15),
      'variants' => Array.new(VARIANTS) do |v|
        {
          'id' => "variant-#{v}",
          'sku' => v.even? ? "SKU-#{v}" : nil,
          'status' => 'ACTIVE',
          'weight' => v.even? ? random.rand * 10 : nil,
          'price' => { 'amount' => BigDecimal("#{v}.99"), 'currency' => 'USD' },
          'images' => Array.new(2) do |i|
            { 'url' => "https://example.com/#{v}/#{i}.png", 'width' => 640, 'height' => 480,
              'checksum' => random.bytes(16) }
          end,
          'properties' => Array.new(PROPERTIES) do |p|
            value = case p % 5
                    when 0 then "value #{p}"
                    when 1 then p * 1000
                    when 2 then p.even?
                    when 3 then p * 1.5
                    else { 'amount' => BigDecimal("#{p}.25"), 'currency' => 'EUR' }
                    end
            { 'name' => "property-#{p}", 'locale' => p.even? ? 'en-US' : nil, 'value' => value }
          end,
          'attributes' => { 'color' => 'red', 'size' => 42, 'material' => nil },
          'updated_at' => Time.utc(2024, 1, 15, 12, 30, 45, 123_456)
        }
      end
    }
  end

  PRODUCT_DATUM = build_product
  KEY_DATUM = { 'id' => 'product-1', 'tenant_id' => 123_456_789 }.freeze

  def self.encode(schema, datum)
    buffer = StringIO.new
    Avro::IO::DatumWriter.new(schema).write(datum, Avro::IO::BinaryEncoder.new(buffer))
    buffer.string
  end

  def self.decode(writers_schema, readers_schema, data)
    Avro::IO::DatumReader.new(writers_schema, readers_schema).read(Avro::IO::BinaryDecoder.new(StringIO.new(data)))
  end

  PRODUCT_DATA = encode(PRODUCT_SCHEMA, PRODUCT_DATUM)
  KEY_DATA = encode(KEY_SCHEMA, KEY_DATUM)
  DATA_FILE_RECORDS = 20

  def self.write_data_file(codec)
    buffer = StringIO.new
    writer = Avro::DataFile::Writer.new(buffer, Avro::IO::DatumWriter.new(PRODUCT_SCHEMA), PRODUCT_SCHEMA, codec)
    DATA_FILE_RECORDS.times { writer << PRODUCT_DATUM }
    writer.flush
    buffer.string
  end

  DATA_FILE = write_data_file('null')

  def self.read_data_file(data)
    count = 0
    Avro::DataFile::Reader.new(StringIO.new(data), Avro::IO::DatumReader.new).each { count += 1 }
    count
  end

  BENCHMARKS = {
    'encode' => -> { encode(PRODUCT_SCHEMA, PRODUCT_DATUM) },
    'encode key' => -> { encode(KEY_SCHEMA, KEY_DATUM) },
    'decode' => -> { decode(PRODUCT_SCHEMA, PRODUCT_SCHEMA, PRODUCT_DATA) },
    'decode (schema resolution)' => -> { decode(PRODUCT_SCHEMA, EVOLVED_PRODUCT_SCHEMA, PRODUCT_DATA) },
    'decode key' => -> { decode(KEY_SCHEMA, KEY_SCHEMA, KEY_DATA) },
    'Schema.validate' => -> { Avro::Schema.validate(PRODUCT_SCHEMA, PRODUCT_DATUM) },
    'DataFile write' => -> { write_data_file('null') },
    'DataFile read' => -> { read_data_file(DATA_FILE) }
  }.freeze

  # Sanity check that the benchmarked operations produce the expected results
  def self.verify!
    decoded = decode(PRODUCT_SCHEMA, PRODUCT_SCHEMA, PRODUCT_DATA)
    raise 'round trip failed' unless encode(PRODUCT_SCHEMA, decoded) == PRODUCT_DATA

    evolved = decode(PRODUCT_SCHEMA, EVOLVED_PRODUCT_SCHEMA, PRODUCT_DATA)
    raise 'schema resolution failed' unless evolved['variants'].all? { |v| v['origin'] == 'unknown' }
    raise 'invalid datum' unless Avro::Schema.validate(PRODUCT_SCHEMA, PRODUCT_DATUM)
    raise 'data file read failed' unless read_data_file(DATA_FILE) == DATA_FILE_RECORDS
  end
end

if $PROGRAM_NAME == __FILE__
  IOBenchmark.verify!
  puts "#{RUBY_DESCRIPTION}, avro lib: #{$LOAD_PATH.first}"
  puts "product datum: #{IOBenchmark::PRODUCT_DATA.bytesize} bytes, key: #{IOBenchmark::KEY_DATA.bytesize} bytes"

  selected = ENV.fetch('BENCHMARKS', IOBenchmark::BENCHMARKS.keys.join(',')).split(',').map(&:strip)
  Benchmark.ips do |x|
    x.config(warmup: Float(ENV.fetch('WARMUP', 2)), time: Float(ENV.fetch('TIME', 5)))
    selected.each do |name|
      blk = IOBenchmark::BENCHMARKS.fetch(name)
      x.report(name) { blk.call }
    end
  end
end
