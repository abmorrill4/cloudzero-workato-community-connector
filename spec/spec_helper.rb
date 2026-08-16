# frozen_string_literal: true

require 'json'
require 'cgi'
require 'yaml'

require 'workato-connector-sdk'

# Optional SDK testing helpers. Availability varies across SDK releases
# (`vcr_multipart_body_censor` does not ship with workato-connector-sdk 1.3.x),
# so both requires are guarded and the matcher is only registered if present.
%w[
  workato/testing/vcr_multipart_body_matcher
  workato/testing/vcr_multipart_body_censor
].each do |lib|
  require lib
rescue LoadError
  nil
end

require 'rspec'
require 'webmock/rspec'
require 'vcr'

# Support code for the CloudZero connector specs.
#
# Nothing here reaches the network: WebMock (via webmock/rspec) blocks all real
# connections and VCR is pinned to `record: :none`, so an HTTP call that has no
# matching cassette interaction fails the example instead of hitting the API.
module CloudZeroSpecSupport
  ROOT = File.expand_path('..', __dir__)
  CASSETTE_DIR = File.join(ROOT, 'spec', 'fixtures', 'vcr_cassettes')

  # Overridable so the harness can be exercised against a fixture connector.
  CONNECTOR_PATH = ENV.fetch('CLOUDZERO_CONNECTOR_PATH', File.join(ROOT, 'connector.rb'))

  # Fake credentials. These are the ONLY values the suite ever sends.
  TEST_API_KEY = 'test-api-key'
  TEST_API_HOST = 'https://api.cloudzero.com'
  TEST_CONNECTION_ID = 'test-connection-id'

  # Placeholders that stand in for secrets inside cassettes.
  API_KEY_PLACEHOLDER = '<CLOUDZERO_API_KEY>'
  REDACTED_PLACEHOLDER = '<REDACTED>'

  # Request/response headers that must never be persisted verbatim.
  # CloudZero authenticates with a *raw* key in `Authorization` (no "Bearer "
  # prefix), so that header is pure secret material.
  SECRET_HEADERS = {
    'authorization' => API_KEY_PLACEHOLDER,
    'api-key' => API_KEY_PLACEHOLDER,
    'x-api-key' => API_KEY_PLACEHOLDER,
    'cookie' => REDACTED_PLACEHOLDER,
    'set-cookie' => REDACTED_PLACEHOLDER
  }.freeze

  # Values an `Authorization` header is allowed to hold on disk.
  ALLOWED_AUTHORIZATION_VALUES = [API_KEY_PLACEHOLDER, REDACTED_PLACEHOLDER, TEST_API_KEY].freeze

  class SecretLeakError < StandardError; end

  class << self
    # Connection settings passed to the connector under test.
    def settings(overrides = {})
      {
        'api_key' => TEST_API_KEY,
        'api_host' => TEST_API_HOST
      }.merge(stringify(overrides))
    end

    # Loads connector.rb through the SDK. Not memoized across examples: each
    # example gets a connector with its own settings.
    def connector(overrides = {}, path: CONNECTOR_PATH)
      unless File.exist?(path)
        raise ArgumentError, "Connector source not found at #{path}. " \
                             'Set CLOUDZERO_CONNECTOR_PATH to point at it.'
      end

      Workato::Connector::Sdk::Connector.from_file(path, settings(overrides))
    end

    # Replaces every secret-bearing header value with a placeholder.
    # Mutates in place (no keys added or removed) so it is safe to call on a
    # VCR interaction's header hash while iterating.
    def scrub_headers!(headers)
      return headers if headers.nil?

      headers.each_key do |key|
        placeholder = SECRET_HEADERS[key.to_s.downcase]
        headers[key] = [placeholder] if placeholder
      end
      headers
    end

    # Fails fast at load time if a cassette carries anything that looks like a
    # real credential. This is the backstop for the `before_record` scrubber:
    # even a cassette committed by hand cannot smuggle a key past it.
    def assert_cassettes_scrubbed!(dir = CASSETTE_DIR)
      Dir.glob(File.join(dir, '**', '*.{yml,yaml}')).each do |path|
        # Only header VALUES are inspected -- never the raw file text, which
        # legitimately mentions these words in comments.
        secret_header_values(path).each do |header, value|
          value = value.to_s
          next if ALLOWED_AUTHORIZATION_VALUES.include?(value)

          if value.match?(/\ABearer\s/i)
            raise SecretLeakError,
                  "#{path} sends a 'Bearer' token in #{header}. CloudZero takes a raw key in " \
                  'Authorization with no Bearer prefix, so this is either a leaked secret or an ' \
                  'incorrect fixture.'
          end

          raise SecretLeakError,
                "#{path} has an unscrubbed #{header} header. Replace the value with " \
                "#{API_KEY_PLACEHOLDER}."
        end
      end
    end

    private

    # Every secret-bearing header on both sides of every interaction, as
    # [header_name, value] pairs.
    def secret_header_values(path)
      cassette = YAML.safe_load_file(path, aliases: true, permitted_classes: [Date, Time])
      return [] unless cassette.is_a?(Hash)

      Array(cassette['http_interactions']).flat_map do |interaction|
        %w[request response].flat_map do |side|
          headers = interaction.dig(side, 'headers') || {}
          headers.flat_map do |key, values|
            next [] unless SECRET_HEADERS.key?(key.to_s.downcase)

            Array(values).map { |value| [key, value] }
          end
        end
      end
    rescue Psych::Exception => e
      raise SecretLeakError, "#{path} is not parseable YAML, so it cannot be verified as scrubbed: #{e.message}"
    end

    def stringify(hash)
      hash.each_with_object({}) { |(key, value), acc| acc[key.to_s] = value }
    end
  end
end

VCR.configure do |config|
  config.cassette_library_dir = CloudZeroSpecSupport::CASSETTE_DIR
  config.hook_into :webmock

  # `record: :none` is what keeps CI off the network: an unmatched request
  # raises VCR::Errors::UnhandledHTTPRequestError rather than being recorded.
  config.default_cassette_options = {
    record: :none,
    allow_playback_repeats: false,
    # Default is deliberately query-agnostic. Cassettes with several
    # interactions on the same path (cursor pagination, repeated POSTs) are
    # replayed in recorded order, which is what the pagination fixtures rely
    # on. Opt into `match_query`/`match_strict` when a spec needs to assert the
    # exact request the connector built.
    match_requests_on: %i[method path]
  }

  # --- SECURITY -------------------------------------------------------------
  # Two independent layers, because one bad `record:` override should not be
  # enough to write a key to disk:
  #
  #   1. filter_sensitive_data swaps the credential for a placeholder on write
  #      and swaps it back in memory on read.
  #   2. before_record blanks the secret headers outright, whatever they hold.
  config.filter_sensitive_data(CloudZeroSpecSupport::API_KEY_PLACEHOLDER) do
    key = ENV['CLOUDZERO_API_KEY'].to_s
    key.empty? ? CloudZeroSpecSupport::TEST_API_KEY : key
  end

  config.before_record do |interaction|
    CloudZeroSpecSupport.scrub_headers!(interaction.request.headers)
    CloudZeroSpecSupport.scrub_headers!(interaction.response.headers)
  end
  # -------------------------------------------------------------------------

  # NOTE: `:body_as_json` is a VCR built-in (compares parsed JSON so key order
  # and whitespace do not matter) -- do not re-register it here. It is the right
  # matcher for POSTs whose payload is the thing under test: AnyCost billing
  # drops and telemetry records.
  #
  # Every query param recorded in the cassette must be present, with the same
  # values, in the real request. Extra params in the real request are allowed,
  # and ordering is ignored. Good for asserting required params such as
  # start_date / granularity / cost_type without pinning the whole URI.
  #
  # VCR invokes matchers as matcher.matches?(live_request, recorded_request),
  # so the first argument is the request the connector actually made. Getting
  # this order backwards silently inverts the subset direction.
  config.register_request_matcher(:query_subset) do |actual, recorded|
    actual_query = CGI.parse(URI(actual.uri).query.to_s)
    recorded_query = CGI.parse(URI(recorded.uri).query.to_s)

    recorded_query.all? { |key, values| actual_query[key].sort == values.sort }
  end

  if defined?(Workato::Testing::VCRMultipartBodyMatcher)
    config.register_request_matcher(:multipart_body) do |request_a, request_b|
      Workato::Testing::VCRMultipartBodyMatcher.call(request_a, request_b)
    end
  end

  # Lets specs tag examples with `:vcr` instead of wrapping in use_cassette.
  config.configure_rspec_metadata!
end

# Refuse to run at all if a cassette holds a credential.
CloudZeroSpecSupport.assert_cassettes_scrubbed!

# Helpers available inside every example.
module CloudZeroSpecHelpers
  # { 'api_key' => 'test-api-key', 'api_host' => 'https://api.cloudzero.com' }
  def settings(overrides = {})
    CloudZeroSpecSupport.settings(overrides)
  end

  # Workato::Connector::Sdk::Connector.from_file('connector.rb', settings)
  def connector(overrides = {})
    if overrides.empty?
      @connector ||= CloudZeroSpecSupport.connector
    else
      CloudZeroSpecSupport.connector(overrides)
    end
  end

  def connection_id
    CloudZeroSpecSupport::TEST_CONNECTION_ID
  end

  def api_host
    CloudZeroSpecSupport::TEST_API_HOST
  end

  # Matcher sets for `VCR.use_cassette(name, match_requests_on: ...)`.
  def match_query
    %i[method path query_subset]
  end

  def match_strict
    %i[method uri body_as_json]
  end

  def match_body
    %i[method path body_as_json]
  end

  # Convenience: the parsed JSON body of a cassette interaction, for building
  # expectations without duplicating the fixture inline.
  def cassette_response_json(cassette_name, index = 0)
    path = File.join(CloudZeroSpecSupport::CASSETTE_DIR, "#{cassette_name}.yml")
    cassette = YAML.safe_load_file(path, aliases: true, permitted_classes: [Date, Time])
    JSON.parse(cassette.fetch('http_interactions')[index].dig('response', 'body', 'string'))
  end
end

RSpec.configure do |config|
  config.include CloudZeroSpecHelpers

  config.expect_with(:rspec) { |expectations| expectations.syntax = :expect }
  config.mock_with(:rspec) { |mocks| mocks.verify_partial_doubles = true }

  config.disable_monkey_patching!
  config.order = :random
  Kernel.srand config.seed

  config.filter_run_when_matching :focus
  config.shared_context_metadata_behavior = :apply_to_host_groups
  config.example_status_persistence_file_path = 'spec/examples.txt'

  # Belt and braces: no real connections, ever.
  config.before(:suite) { WebMock.disable_net_connect!(allow_localhost: false) }
end
