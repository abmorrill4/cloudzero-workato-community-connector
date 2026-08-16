# frozen_string_literal: true

require 'cgi'
require 'net/http'

# =============================================================================
# WHY THIS FILE ASSERTS ON THE RAW WIRE REQUEST
# =============================================================================
# Three points of the CloudZero contract live entirely in the OUTGOING request,
# and a mocked response can never prove them:
#
#   1. Authorization is the RAW api key (no 'Bearer ' prefix).
#   2. `filters` is ONE JSON-encoded query param -- filters={"CloudProvider":["AWS"]}
#      -- never bracket params (filters[CloudProvider]=AWS).
#   3. `group_by` is a REPEATED query param (group_by=A&group_by=B), never
#      group_by[]=A.
#
# WebMock cannot be used to check (3), and is misleading for (2): a
# WebMock::RequestSignature normalizes its URI through
# WebMock::Util::URI.normalize_uri, which parses the query into a Hash. That
# sorts the keys and FOLDS DUPLICATE KEYS DOWN TO THE LAST VALUE, so a request
# that really carried group_by=CloudProvider&group_by=Service is remembered as
# group_by=Service. Asserting repeatability through `have_requested` would pass
# against a connector that dropped every group_by but the last one.
#
# So this file taps Net::HTTP one layer below WebMock and keeps the request line
# byte-for-byte, exactly as it would reach api.cloudzero.com. WebMock/VCR still
# serve every response; nothing here touches the network.
# =============================================================================
module CloudZeroWireLog
  Entry = Struct.new(:verb, :path, :headers, keyword_init: true) do
    # 'group_by=A&group_by=B&start_date=2024-09-01' -- percent-encoded, in the
    # order the connector emitted it.
    def query_string
      path.split('?', 2)[1].to_s
    end

    def endpoint
      path.split('?', 2)[0].to_s
    end

    # Every [key, decoded_value] pair, duplicates preserved and in wire order.
    def query_pairs
      query_string.split('&').reject(&:empty?).map do |pair|
        key, value = pair.split('=', 2)
        [CGI.unescape(key.to_s), CGI.unescape(value.to_s)]
      end
    end

    def query_keys
      query_pairs.map(&:first)
    end

    # All decoded values sent under `key`, in wire order. Repeated params come
    # back as a multi-element array -- that is the whole point.
    def values_for(key)
      query_pairs.select { |pair_key, _| pair_key == key }.map(&:last)
    end

    def authorization
      Array(headers['authorization']).first
    end
  end

  class << self
    def requests
      @requests ||= []
    end

    def clear
      requests.clear
    end

    def record(verb, path, headers)
      requests << Entry.new(verb: verb, path: path, headers: headers)
    end
  end

  # Prepended to Net::HTTP (which is WebMock's stand-in class by the time this
  # file loads), so the entry is taken before WebMock normalizes anything.
  module Tap
    def request(request_object, *args, &)
      CloudZeroWireLog.record(
        request_object.method.to_s.upcase,
        request_object.path.to_s,
        request_object.to_hash
      )
      super
    end
  end
end

Net::HTTP.prepend(CloudZeroWireLog::Tap) unless Net::HTTP.ancestors.include?(CloudZeroWireLog::Tap)

RSpec.describe 'CloudZero connector: connection and cost actions' do
  # A JSON 200 for any CloudZero URL, for the examples whose subject is the
  # request rather than the response.
  def stub_any_cost_request(body = { 'data' => [], 'pagination' => { 'next' => nil } })
    stub_request(:get, %r{\Ahttps://api\.cloudzero\.com/v2/billing/costs})
      .to_return(status: 200,
                 headers: { 'Content-Type' => 'application/json' },
                 body: body.to_json)
  end

  # The single request the example under test produced.
  def wire_request
    expect(CloudZeroWireLog.requests.length).to eq(1)
    CloudZeroWireLog.requests.first
  end

  def wire_requests
    CloudZeroWireLog.requests
  end

  # Input that matches the committed cost cassettes.
  let(:cassette_input) do
    {
      'start_date' => '2024-09-01',
      'end_date' => '2024-09-02',
      'granularity' => 'daily',
      'cost_type' => 'real_cost',
      'group_by' => ['CloudProvider']
    }
  end

  before { CloudZeroWireLog.clear }

  # ---------------------------------------------------------------------------
  # CONNECTION + TEST
  # ---------------------------------------------------------------------------
  describe 'connection test' do
    it 'targets GET /v2/billing/dimensions and never spends cost-API quota' do
      result = VCR.use_cassette('billing_dimensions') { connector.test(settings) }

      expect(wire_request.verb).to eq('GET')
      expect(wire_request.endpoint).to eq('/v2/billing/dimensions')
      expect(wire_request.query_string).to eq('')
      expect(a_request(:get, "#{api_host}/v2/billing/dimensions")).to have_been_made.once
      # /v2/billing/costs is capped at 60 requests per DAY; a connection test
      # must never touch it, or repeated "Connect" clicks burn the quota.
      expect(a_request(:get, %r{/v2/billing/costs})).not_to have_been_made
      expect(result).to eq('dimensions' => 3)
    end

    it 'sends the api key as the entire Authorization header, with no Bearer prefix' do
      VCR.use_cassette('billing_dimensions') { connector.test(settings) }

      authorization = wire_request.authorization

      expect(authorization).to eq('test-api-key')
      expect(authorization).not_to start_with('Bearer')
      expect(authorization).not_to match(/\Abearer\s/i)
      expect(authorization).not_to include(' ')
    end

    it 'sends a token-shaped key verbatim rather than re-wrapping it' do
      key = 'czk_live_9f8e7d6c5b4a3210'
      stub_request(:get, "#{api_host}/v2/billing/dimensions")
        .to_return(status: 200,
                   headers: { 'Content-Type' => 'application/json' },
                   body: { 'data' => [] }.to_json)

      connector('api_key' => key).test(settings('api_key' => key))

      expect(wire_request.authorization).to eq(key)
      expect(wire_request.authorization).not_to match(/bearer/i)
    end

    it 'uses a custom api_host and strips its trailing slash' do
      stub_request(:get, 'https://staging.cloudzero.example/v2/billing/dimensions')
        .to_return(status: 200,
                   headers: { 'Content-Type' => 'application/json' },
                   body: { 'data' => [] }.to_json)

      overrides = { 'api_host' => 'https://staging.cloudzero.example/' }
      connector(overrides).test(settings(overrides))

      expect(a_request(:get, 'https://staging.cloudzero.example/v2/billing/dimensions'))
        .to have_been_made.once
      expect(wire_request.endpoint).to eq('/v2/billing/dimensions')
    end
  end

  # ---------------------------------------------------------------------------
  # GET COSTS -- OUTGOING REQUEST SHAPE
  # ---------------------------------------------------------------------------
  describe 'get_costs request shape' do
    before { stub_any_cost_request }

    def get_costs(input)
      connector.actions.get_costs.execute(nil, input)
    end

    it 'GETs /v2/billing/costs with the raw api key' do
      get_costs('start_date' => '2024-09-01')

      expect(wire_request.verb).to eq('GET')
      expect(wire_request.endpoint).to eq('/v2/billing/costs')
      expect(wire_request.authorization).to eq('test-api-key')
      expect(wire_request.authorization).not_to start_with('Bearer')
    end

    it 'sends filters as ONE JSON-encoded query param in its literal serialized form' do
      get_costs('start_date' => '2024-09-01',
                'filters' => { 'CloudProvider' => ['AWS'] })

      # filters={"CloudProvider":["AWS"]} percent-encoded.
      expect(wire_request.query_string)
        .to include('filters=%7B%22CloudProvider%22%3A%5B%22AWS%22%5D%7D')
      expect(wire_request.values_for('filters')).to eq(['{"CloudProvider":["AWS"]}'])
      expect(wire_request.query_keys.count('filters')).to eq(1)
    end

    it 'never uses bracket-style filter params' do
      get_costs('start_date' => '2024-09-01',
                'filters' => { 'CloudProvider' => ['AWS'], 'Service' => ['AmazonS3'] })

      query = wire_request.query_string

      # filters[CloudProvider]=AWS and its encoded form filters%5BCloudProvider%5D=AWS
      # are both WRONG on this API.
      expect(query).not_to include('filters[')
      expect(query).not_to include('filters%5B')
      expect(wire_request.query_keys).to all(satisfy { |key| !key.include?('[') })
      expect(wire_request.values_for('filters'))
        .to eq(['{"CloudProvider":["AWS"],"Service":["AmazonS3"]}'])
    end

    it 'wraps a single filter value into a JSON array' do
      get_costs('start_date' => '2024-09-01', 'filters' => { 'Service' => 'AmazonS3' })

      expect(wire_request.values_for('filters')).to eq(['{"Service":["AmazonS3"]}'])
    end

    it 'accepts filters supplied as a JSON string and still sends one encoded param' do
      get_costs('start_date' => '2024-09-01', 'filters' => '{"CloudProvider":["AWS"]}')

      expect(wire_request.values_for('filters')).to eq(['{"CloudProvider":["AWS"]}'])
      expect(wire_request.query_string).not_to include('filters%5B')
    end

    it 'transmits group_by as repeatable params, not bracket-encoded ones' do
      get_costs('start_date' => '2024-09-01', 'group_by' => %w[CloudProvider Service])

      query = wire_request.query_string

      # This is the assertion WebMock cannot make: the API must receive the key
      # twice.
      expect(query).to include('group_by=CloudProvider')
      expect(query).to include('group_by=Service')
      expect(wire_request.values_for('group_by')).to eq(%w[CloudProvider Service])
      expect(query).not_to include('group_by[]')
      expect(query).not_to include('group_by%5B%5D')
      expect(query).not_to include('group_by=CloudProvider%2CService')
    end

    it 'de-duplicates and trims group_by values before repeating them' do
      get_costs('start_date' => '2024-09-01',
                'group_by' => ['  CloudProvider ', 'CloudProvider', 'Service', ''])

      expect(wire_request.values_for('group_by')).to eq(%w[CloudProvider Service])
    end

    it 'accepts a comma-separated group_by string and still repeats the param' do
      get_costs('start_date' => '2024-09-01', 'group_by' => 'CloudProvider, Service')

      expect(wire_request.values_for('group_by')).to eq(%w[CloudProvider Service])
    end

    it 'formats dates as YYYY-MM-DD by default' do
      get_costs('start_date' => '2024-09-01T14:27:46+00:00',
                'end_date' => '2024-09-30',
                'granularity' => 'daily')

      expect(wire_request.values_for('start_date')).to eq(['2024-09-01'])
      expect(wire_request.values_for('end_date')).to eq(['2024-09-30'])
      expect(wire_request.values_for('granularity')).to eq(['daily'])
    end

    it 'keeps the hour for hourly granularity by sending full ISO 8601 timestamps' do
      get_costs('start_date' => '2024-09-01',
                'end_date' => '2024-09-02',
                'granularity' => 'hourly')

      # A date-only value would silently collapse an hourly range to midnight.
      expect(wire_request.values_for('start_date')).to eq(['2024-09-01T00:00:00+00:00'])
      expect(wire_request.values_for('end_date')).to eq(['2024-09-02T00:00:00+00:00'])
      expect(wire_request.values_for('granularity')).to eq(['hourly'])
    end

    it 'omits blank and nil params entirely instead of sending empty values' do
      get_costs('start_date' => '2024-09-01',
                'end_date' => '',
                'granularity' => nil,
                'cost_type' => '   ',
                'group_by' => [],
                'filters' => {},
                'cursor' => nil)

      expect(wire_request.query_keys).to eq(['start_date'])
      expect(wire_request.query_string).to eq('start_date=2024-09-01')
    end

    it 'sends cost_type through untouched' do
      get_costs('start_date' => '2024-09-01', 'cost_type' => 'amortized_cost')

      expect(wire_request.values_for('cost_type')).to eq(['amortized_cost'])
    end

    it 'passes an absolute pagination cursor back verbatim and adds nothing to it' do
      cursor = "#{api_host}/v2/billing/costs" \
               '?cost_type=real_cost&cursor=Y3Vyc29yOnBhZ2UtMg&granularity=daily' \
               '&group_by=Service&start_date=2024-09-01'
      stub_request(:get, cursor)
        .to_return(status: 200,
                   headers: { 'Content-Type' => 'application/json' },
                   body: { 'data' => [] }.to_json)

      # Deliberately different input values: a cursor URL already carries the
      # whole query, so none of these may be re-applied on top of it.
      get_costs('start_date' => '2099-12-31', 'granularity' => 'monthly', 'cursor' => cursor)

      expect(wire_request.path).to eq(URI(cursor).request_uri)
      expect(wire_request.values_for('start_date')).to eq(['2024-09-01'])
      expect(wire_request.values_for('granularity')).to eq(['daily'])
      expect(wire_request.values_for('cursor')).to eq(['Y3Vyc29yOnBhZ2UtMg'])
      expect(wire_request.authorization).to eq('test-api-key')
    end

    it 'sends an opaque cursor token as a cursor query param' do
      get_costs('start_date' => '2024-09-01', 'cursor' => 'Y3Vyc29yOnBhZ2UtMg')

      expect(wire_request.values_for('cursor')).to eq(['Y3Vyc29yOnBhZ2UtMg'])
      expect(wire_request.endpoint).to eq('/v2/billing/costs')
    end

    it 'refuses to spend a request when start_date is missing' do
      expect { get_costs('granularity' => 'daily') }
        .to raise_error(Workato::Connector::Sdk::RuntimeError, /start_date is required/)

      expect(wire_requests).to be_empty
    end
  end

  # ---------------------------------------------------------------------------
  # GET COSTS -- RESPONSE HANDLING (recorded cassette)
  # ---------------------------------------------------------------------------
  describe 'get_costs response handling' do
    it 'issues exactly one request and flattens one row per group and timestamp' do
      output = VCR.use_cassette('billing_costs_single_page',
                                match_requests_on: match_query) do
        connector.actions.get_costs.execute(nil, cassette_input)
      end

      expect(wire_requests.length).to eq(1)
      expect(output['group_count']).to eq(3)
      expect(output['row_count']).to eq(6)
      expect(output['rows'].length).to eq(6)
      expect(output['rows'].first).to include(
        'CloudProvider' => 'AWS',
        'group' => { 'CloudProvider' => 'AWS' },
        'group_json' => '{"CloudProvider":"AWS"}',
        'cost_type' => 'real_cost',
        'granularity' => 'daily',
        'timestamp' => '2024-09-01T00:00:00Z',
        'value' => 1234.56
      )
    end

    it 'reports the end of the data when pagination.next is null' do
      output = VCR.use_cassette('billing_costs_single_page',
                                match_requests_on: match_query) do
        connector.actions.get_costs.execute(nil, cassette_input)
      end

      expect(output['next_cursor']).to be_nil
      expect(output['previous_cursor']).to be_nil
      expect(output['has_more']).to be(false)
      expect(output['total']).to eq(3)
    end
  end

  # ---------------------------------------------------------------------------
  # GET ALL COSTS -- CURSOR PAGING
  # ---------------------------------------------------------------------------
  describe 'get_all_costs' do
    let(:paged_input) do
      cassette_input.merge('group_by' => ['Service'])
    end

    # reinvoke_after sleeps for real in the SDK gem; 0 keeps the checkpointing
    # examples fast without changing the control flow under test.
    around do |example|
      previous = ENV.fetch('WAIT_REINVOKE_AFTER', nil)
      ENV['WAIT_REINVOKE_AFTER'] = '0'
      example.run
    ensure
      ENV['WAIT_REINVOKE_AFTER'] = previous
    end

    # The page budget the connector itself computes, read from the connector
    # rather than duplicated here -- the examples below then tie THIS number
    # back to the installed gem's reinvoke limit, which is what makes the
    # advertised cap verifiable instead of self-consistent.
    let(:page_budget) { connector.methods.cost_page_budget }
    let(:pages_per_invocation) { page_budget['pages_per_invocation'] }
    let(:reachable_page_ceiling) { page_budget['max_pages'] }

    def stub_page(cursor, next_cursor, service)
      base = "#{api_host}/v2/billing/costs"
      body = {
        'data' => [{ 'group' => { 'Service' => service },
                     'cost' => [{ 'timestamp' => '2024-09-01T00:00:00Z', 'value' => 1.5 }] }],
        'pagination' => { 'next' => next_cursor, 'previous' => nil, 'total' => 42 }
      }
      request = if cursor
                  stub_request(:get, base).with(query: hash_including('cursor' => cursor))
                else
                  stub_request(:get, base).with(query: hash_excluding('cursor'))
                end
      request.to_return(status: 200,
                        headers: { 'Content-Type' => 'application/json' },
                        body: body.to_json)
    end

    it 'follows the 3-page cursor sequence and stops when pagination.next is null' do
      output = VCR.use_cassette('billing_costs_paged',
                                match_requests_on: %i[method uri]) do
        connector.actions.get_all_costs.execute(nil, paged_input.merge('max_pages' => 5))
      end

      expect(wire_requests.length).to eq(3)
      expect(output['pages_fetched']).to eq(3)
      # 3 + 3 + 1 groups, two timestamps each.
      expect(output['group_count']).to eq(7)
      expect(output['row_count']).to eq(14)
      expect(output['total']).to eq(7)
      expect(output['truncated']).to be(false)
      expect(output['next_cursor']).to be_nil
    end

    it 'threads each cursor into the following request and never repeats a page' do
      VCR.use_cassette('billing_costs_paged', match_requests_on: %i[method uri]) do
        connector.actions.get_all_costs.execute(nil, paged_input.merge('max_pages' => 5))
      end

      cursors = wire_requests.map { |request| request.values_for('cursor') }

      expect(cursors).to eq([[], ['Y3Vyc29yOnBhZ2UtMg'], ['Y3Vyc29yOnBhZ2UtMw']])
      expect(wire_requests.map(&:path).uniq.length).to eq(3)
      expect(wire_requests.map(&:endpoint).uniq).to eq(['/v2/billing/costs'])
      # The first page still carries the repeated group_by; the cursor pages
      # inherit it from the absolute next URL.
      expect(wire_requests.first.values_for('group_by')).to eq(['Service'])
      expect(wire_requests.map(&:authorization).uniq).to eq(['test-api-key'])
      expect(wire_requests.map(&:authorization)).to all(satisfy { |header| !header.start_with?('Bearer') })
    end

    it 'collects the rows of every page in order' do
      output = VCR.use_cassette('billing_costs_paged',
                                match_requests_on: %i[method uri]) do
        connector.actions.get_all_costs.execute(nil, paged_input.merge('max_pages' => 5))
      end

      expect(output['rows'].map { |row| row['Service'] }.uniq).to eq(
        %w[AmazonEC2 AmazonS3 AmazonRDS AWSLambda AmazonCloudWatch AmazonDynamoDB AmazonRoute53]
      )
      expect(output['rows'].first).to include('cost_type' => 'real_cost', 'granularity' => 'daily')
    end

    it 'halts at max_pages and hands back the cursor to resume from' do
      output = VCR.use_cassette('billing_costs_paged',
                                match_requests_on: %i[method uri]) do
        connector.actions.get_all_costs.execute(nil, paged_input.merge('max_pages' => 2))
      end

      # The third page exists in the cassette and must NOT have been fetched:
      # every page spends one of the 60 requests allowed per day.
      expect(wire_requests.length).to eq(2)
      expect(output['pages_fetched']).to eq(2)
      expect(output['truncated']).to be(true)
      expect(output['max_pages']).to eq(2)
      expect(output['next_cursor']).to eq(
        "#{api_host}/v2/billing/costs?cost_type=real_cost&cursor=Y3Vyc29yOnBhZ2UtMw" \
        '&end_date=2024-09-02&granularity=daily&group_by=Service&start_date=2024-09-01'
      )
      expect(output['row_count']).to eq(12)
    end

    it 'stops after one request when max_pages is 1' do
      output = VCR.use_cassette('billing_costs_paged',
                                match_requests_on: %i[method uri]) do
        connector.actions.get_all_costs.execute(nil, paged_input.merge('max_pages' => 1))
      end

      expect(wire_requests.length).to eq(1)
      expect(output['pages_fetched']).to eq(1)
      expect(output['truncated']).to be(true)
      expect(output['next_cursor']).to include('cursor=Y3Vyc29yOnBhZ2UtMg')
    end

    it 'defaults the page budget to 5 when max_pages is not supplied' do
      stub_page(nil, "#{api_host}/v2/billing/costs?cursor=c2", 'p1')
      %w[c2 c3 c4 c5].each_with_index do |cursor, index|
        stub_page(cursor, "#{api_host}/v2/billing/costs?cursor=c#{index + 3}", "p#{index + 2}")
      end

      output = connector.actions.get_all_costs.execute(nil, 'start_date' => '2024-09-01')

      expect(wire_requests.length).to eq(5)
      expect(output['pages_fetched']).to eq(5)
      expect(output['max_pages']).to eq(5)
      expect(output['truncated']).to be(true)
    end

    it 'checkpoints across re-invocations so no page is fetched twice' do
      stub_page(nil, "#{api_host}/v2/billing/costs?cursor=c2", 'p1')
      stub_page('c2', "#{api_host}/v2/billing/costs?cursor=c3", 'p2')
      stub_page('c3', "#{api_host}/v2/billing/costs?cursor=c4", 'p3')
      stub_page('c4', nil, 'p4')

      output = connector.actions.get_all_costs.execute(
        nil, 'start_date' => '2024-09-01', 'max_pages' => 10
      )

      # Four pages cross the 3-pages-per-invocation checkpoint boundary.
      expect(wire_requests.length).to eq(4)
      expect(wire_requests.map { |request| request.values_for('cursor') })
        .to eq([[], ['c2'], ['c3'], ['c4']])
      expect(output['pages_fetched']).to eq(4)
      expect(output['row_count']).to eq(4)
      expect(output['rows'].map { |row| row['Service'] }).to eq(%w[p1 p2 p3 p4])
      expect(output['truncated']).to be(false)
      expect(output['next_cursor']).to be_nil
    end

    it 'clamps an oversized max_pages down to the reachable ceiling' do
      stub_page(nil, nil, 'only')

      output = connector.actions.get_all_costs.execute(
        nil, 'start_date' => '2024-09-01', 'max_pages' => 500
      )

      # Not 60. 60 is CloudZero's DAILY REQUEST QUOTA, which is a different
      # number from how many pages ONE RUN can fetch -- see the
      # 'advertised page ceiling' block below for why conflating the two
      # produced an action that promised 60 pages and delivered nothing.
      expect(output['max_pages']).to eq(reachable_page_ceiling)
      expect(wire_requests.length).to eq(1)
    end

    # =========================================================================
    # THE ADVERTISED CEILING MUST EQUAL THE REACHABLE CEILING
    # =========================================================================
    # get_all_costs yields back to the platform every `pages_per_invocation`
    # pages via reinvoke_after, and the number of those yields is finite: the
    # SDK gem grants the initial invocation plus MAX_REINVOKES more, so
    #
    #     reachable pages = pages_per_invocation * (1 + MAX_REINVOKES)
    #
    # Advertising any number ABOVE that is not a harmlessly optimistic label,
    # it is a trap with a real cost. The run burns one of CloudZero's 60
    # cost-API requests PER DAY for every page it fetches, then hits the
    # reinvoke wall, raises 'Max number of reinvokes on SDK Gem reached', and
    # returns NOTHING -- quota spent, no data, account-wide daily budget
    # damaged. The regression these examples exist to prevent is exactly that:
    # a cap set from the daily quota (60) rather than from the reinvoke
    # arithmetic (18).
    #
    # MAX_REINVOKES is read out of the INSTALLED GEM rather than hardcoded, so
    # a gem upgrade that changes the reinvoke budget fails these examples
    # instead of silently turning the advertised cap back into a lie.
    # =========================================================================
    describe 'advertised page ceiling' do
      let(:gem_max_reinvokes) do
        Workato::Connector::Sdk::Dsl::ReinvokeAfter.const_get(:MAX_REINVOKES)
      end

      # Every page the action ever fetches passes through this stub, and the
      # stream NEVER ends: `pagination.next` always points at another page. So
      # the only thing that can stop the loop is the action's own cap, which
      # makes 'how many pages did it fetch' a direct measurement of the
      # reachable ceiling rather than an artifact of the fixture running out.
      def stub_endless_stream
        base = "#{api_host}/v2/billing/costs"
        stub_request(:get, %r{\Ahttps://api\.cloudzero\.com/v2/billing/costs})
          .to_return do |_request|
            {
              status: 200,
              headers: { 'Content-Type' => 'application/json' },
              body: {
                'data' => [{ 'group' => { 'Service' => 'endless' },
                             'cost' => [{ 'timestamp' => '2024-09-01T00:00:00Z',
                                          'value' => 1.0 }] }],
                'pagination' => { 'next' => "#{base}?cursor=more",
                                  'previous' => nil, 'total' => 9_999 }
              }.to_json
            }
          end
      end

      it 'derives the ceiling from the installed gem, not from the daily quota' do
        expect(gem_max_reinvokes).to eq(5)
        expect(pages_per_invocation).to eq(3)

        # 3 * (1 + 5) = 18. Pinned against the gem, and explicitly NOT 60.
        expect(reachable_page_ceiling).to eq(pages_per_invocation * (1 + gem_max_reinvokes))
        expect(reachable_page_ceiling).to eq(18)
        expect(reachable_page_ceiling).not_to eq(60)
      end

      it 'advertises in the UI exactly the ceiling it enforces' do
        field = connector.actions.get_all_costs
                         .input_fields
                         .find { |candidate| candidate['name'] == 'max_pages' }

        # The label a recipe author reads when choosing a value, and the hint
        # that explains the clamp, must both name the reachable number. A label
        # promising 60 while the code stops at 18 is the user-visible half of
        # this bug.
        expect(field['label']).to include(reachable_page_ceiling.to_s)
        expect(field['label']).not_to include('60')

        expect(field['hint']).to include("Values above #{reachable_page_ceiling} are clamped")

        # The default must stay well under the ceiling: it is a safety default
        # for a 60-request-per-day account quota, not a throughput setting.
        expect(field['default']).to eq(5)
        expect(field['default']).to be < reachable_page_ceiling
      end

      it 'actually reaches every page it advertises, without hitting the reinvoke wall' do
        stub_endless_stream

        # Ask for far more than the ceiling against a stream that never ends.
        output = connector.actions.get_all_costs.execute(
          nil, 'start_date' => '2024-09-01', 'max_pages' => 500
        )

        # The promise and the delivery are the SAME number. Before the fix this
        # example could not pass in either direction: the action either
        # advertised 60 and delivered 18, or raised 'Max number of reinvokes'
        # and delivered nothing at all.
        expect(output['max_pages']).to eq(reachable_page_ceiling)
        expect(output['pages_fetched']).to eq(reachable_page_ceiling)
        expect(output['max_pages']).to eq(output['pages_fetched'])

        # One request per page, no page fetched twice across the re-invocations.
        expect(wire_requests.length).to eq(reachable_page_ceiling)
        expect(output['row_count']).to eq(reachable_page_ceiling)

        # Hitting the cap is a graceful stop, not a loss: the caller gets every
        # row fetched so far plus a cursor to resume from on the next run.
        expect(output['truncated']).to be(true)
        expect(output['next_cursor']).to be_present
      end

      it 'never reports a page budget it cannot deliver, at or past the boundary' do
        stub_endless_stream

        # One page past the ceiling is the precise regression boundary: it must
        # be clamped, not honoured.
        output = connector.actions.get_all_costs.execute(
          nil, 'start_date' => '2024-09-01', 'max_pages' => reachable_page_ceiling + 1
        )

        expect(output['max_pages']).to be <= reachable_page_ceiling
        expect(output['max_pages']).to eq(reachable_page_ceiling)
        expect(wire_requests.length).to be <= reachable_page_ceiling
      end

      # Proof that the equality above is load-bearing rather than a coincidence
      # of two numbers that happen to match. The gem reads its reinvoke budget
      # from ENV['MAX_REINVOKES'], so lowering it makes the REACHABLE ceiling
      # smaller while the connector's advertised ceiling stays at 18 -- and the
      # over-promise immediately produces the exact failure the cap exists to
      # prevent. This is what fetching one page past the boundary would do.
      it 'proves an over-advertised ceiling really does destroy the run' do
        stub_endless_stream

        previous = ENV.fetch('MAX_REINVOKES', nil)
        ENV['MAX_REINVOKES'] = (gem_max_reinvokes - 1).to_s

        begin
          expect do
            connector.actions.get_all_costs.execute(
              nil, 'start_date' => '2024-09-01', 'max_pages' => reachable_page_ceiling
            )
          end.to raise_error(/Max number of reinvokes/)
        ensure
          ENV['MAX_REINVOKES'] = previous
        end

        # Quota was spent and NOTHING came back -- the worst of both outcomes,
        # and why the advertised cap may never exceed the reachable one.
        expect(wire_requests.length).to be > 0
      end
    end

    it 'resumes from a supplied cursor instead of re-fetching page one' do
      stub_page('resume-me', nil, 'resumed')

      output = connector.actions.get_all_costs.execute(
        nil, 'start_date' => '2024-09-01', 'cursor' => 'resume-me'
      )

      expect(wire_requests.length).to eq(1)
      expect(wire_request.values_for('cursor')).to eq(['resume-me'])
      expect(output['rows'].map { |row| row['Service'] }).to eq(['resumed'])
    end

    it 'sends filters as one JSON param and group_by repeated on the first page' do
      stub_page(nil, nil, 'only')

      connector.actions.get_all_costs.execute(
        nil,
        'start_date' => '2024-09-01',
        'group_by' => %w[CloudProvider Service],
        'filters' => { 'CloudProvider' => ['AWS'] }
      )

      expect(wire_request.values_for('group_by')).to eq(%w[CloudProvider Service])
      expect(wire_request.values_for('filters')).to eq(['{"CloudProvider":["AWS"]}'])
      expect(wire_request.query_string)
        .to include('filters=%7B%22CloudProvider%22%3A%5B%22AWS%22%5D%7D')
      expect(wire_request.query_string).not_to include('filters%5B')
      expect(wire_request.query_string).not_to include('group_by%5B%5D')
    end
  end

  # ---------------------------------------------------------------------------
  # RATE LIMIT (429)
  # ---------------------------------------------------------------------------
  describe 'the 60-requests-per-day cost quota' do
    def invoke_and_capture_error
      error = nil
      VCR.use_cassette('billing_costs_429') do
        connector.actions.get_costs.execute(nil, cassette_input)
      rescue StandardError => e
        error = e
      end
      expect(error).not_to be_nil
      error
    end

    it 'turns a 429 into an actionable message that names the real limit' do
      message = invoke_and_capture_error.message

      expect(message).to match(/60 REQUESTS PER DAY/i)
      expect(message).to match(%r{/v2/billing/costs})
      expect(message).to include('429')
      # Not a bare HTTP error: it explains why a retry cannot help and what to
      # do instead.
      expect(message).to match(/will not help/i)
      expect(message).to match(/coarser granularity/i)
      expect(message).to match(/dimensions/)
      expect(message.length).to be > 200
      # And it still carries what CloudZero actually said.
      expect(message).to include('Rate limit exceeded.')
    end

    it 'raises the SDK error type rather than leaking a RestClient exception' do
      error = invoke_and_capture_error

      expect(error).to be_a(Workato::Connector::Sdk::RuntimeError)
      expect(error.message).not_to eq('429 Too Many Requests')
      expect(error.message).not_to match(/\ARestClient/)
    end

    it 'does not retry a 429, because every attempt erodes the daily quota' do
      invoke_and_capture_error

      expect(wire_requests.length).to eq(1)
      expect(a_request(:get, %r{/v2/billing/costs})).to have_been_made.once
    end

    it 'stops a multi-page pull on the first 429 without partial-success output' do
      base = "#{api_host}/v2/billing/costs"
      stub_request(:get, base).with(query: hash_excluding('cursor'))
        .to_return(status: 200,
                   headers: { 'Content-Type' => 'application/json' },
                   body: { 'data' => [{ 'group' => { 'Service' => 'p1' }, 'cost' => [] }],
                           'pagination' => { 'next' => "#{base}?cursor=c2" } }.to_json)
      stub_request(:get, base).with(query: hash_including('cursor' => 'c2'))
        .to_return(status: 429,
                   headers: { 'Content-Type' => 'application/json' },
                   body: { 'message' => 'Rate limit exceeded.' }.to_json)

      expect do
        connector.actions.get_all_costs.execute(
          nil, 'start_date' => '2024-09-01', 'max_pages' => 5
        )
      end.to raise_error(Workato::Connector::Sdk::RuntimeError, /60 REQUESTS PER DAY/i)

      expect(wire_requests.length).to eq(2)
    end
  end

  # ---------------------------------------------------------------------------
  # LIST DIMENSIONS
  # ---------------------------------------------------------------------------
  describe 'list_dimensions' do
    it 'GETs /v2/billing/dimensions with no query params and the raw api key' do
      VCR.use_cassette('billing_dimensions') do
        connector.actions.list_dimensions.execute(nil, {})
      end

      expect(wire_request.verb).to eq('GET')
      expect(wire_request.endpoint).to eq('/v2/billing/dimensions')
      expect(wire_request.query_string).to eq('')
      expect(wire_request.authorization).to eq('test-api-key')
      expect(wire_request.authorization).not_to start_with('Bearer')
      expect(a_request(:get, %r{/v2/billing/costs})).not_to have_been_made
    end

    it 'returns the dimension ids and names that group_by and filters keys come from' do
      output = VCR.use_cassette('billing_dimensions') do
        connector.actions.list_dimensions.execute(nil, {})
      end

      expect(output['count']).to eq(3)
      expect(output['ids']).to eq(%w[CloudProvider Service Region])
      expect(output['names']).to eq(['Cloud Provider', 'Service', 'Region'])
      expect(output['dimensions'].first).to include(
        'id' => 'CloudProvider',
        'name' => 'Cloud Provider',
        'type' => 'dimension'
      )
      # decorate_record adds the JSON passthrough pill.
      expect(output['dimensions'].first['raw_json'])
        .to eq('{"id":"CloudProvider","name":"Cloud Provider","type":"dimension"}')
    end

    it 'surfaces a curated credentials error on 401 instead of a bare HTTP error' do
      stub_request(:get, "#{api_host}/v2/billing/dimensions")
        .to_return(status: 401,
                   headers: { 'Content-Type' => 'application/json' },
                   body: { 'message' => 'Invalid API key' }.to_json)

      expect { connector.actions.list_dimensions.execute(nil, {}) }
        .to raise_error(Workato::Connector::Sdk::RuntimeError, /no "Bearer " prefix/)

      # A client error must fail fast, not burn retries.
      expect(wire_requests.length).to eq(1)
    end
  end
end
