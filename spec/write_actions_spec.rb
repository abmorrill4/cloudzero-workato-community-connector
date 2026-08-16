# frozen_string_literal: true

# Specs for the WRITE side of the CloudZero connector:
#
#   * send_anycost_billing_drop  -> POST /v2/connections/billing/anycost/{id}/billing_drops
#   * send_unit_metric_telemetry -> POST   /v1/telemetry/{stream}/records
#   * delete_unit_metric_telemetry -> DELETE /v1/telemetry/{stream}/records
#   * delete_telemetry_stream    -> DELETE /v1/telemetry/{stream}
#   * send_allocation_telemetry  -> POST /v1/telemetry/allocation/{stream}/{sum|replace}
#   * delete_allocation_telemetry-> POST /v1/telemetry/allocation/{stream}/delete
#
# WHY THESE ASSERT ON THE REQUEST, NOT THE RESPONSE
# -------------------------------------------------
# Every response here is fabricated by us (a cassette or a WebMock stub), so an
# assertion on the parsed response only proves that the stub round-tripped. The
# thing a mock CAN prove is the request the connector built: the URL it embedded
# the connection_id / stream name into, the HTTP verb, and the exact JSON body.
# That is what CloudZero actually validates, so that is what is asserted -- with
# `have_requested` and with a request-capturing stub that hands back the parsed
# body.
#
# Two conventions used throughout:
#   * `.invoke(input)` applies the action's input schema (so `optional: false` is
#     enforced, exactly as the platform does).
#   * `.execute(settings, input)` skips schema enforcement. It is used ONLY where
#     the point of the example is to omit a required-but-defaulted input (the
#     `operation` default) or to send a deliberately invalid value that the
#     platform UI would not let through but a mapped datapill could.
RSpec.describe 'CloudZero connector write actions' do
  # ---------------------------------------------------------------------------
  # Fixtures
  # ---------------------------------------------------------------------------

  # The two rows committed in spec/fixtures/vcr_cassettes/anycost_billing_drop.yml,
  # interaction 1 (operation "replace_hourly"). Already in canonical CBF form:
  # slash-namespaced keys, string decimals.
  let(:cassette_replace_rows) do
    [
      {
        'lineitem/type' => 'Usage',
        'resource/service' => 'AmazonS3',
        'resource/id' => 'arn:aws:s3:::example-bucket',
        'time/usage_start' => '2024-09-16T13:00:00Z',
        'cost/cost' => '12',
        'cost/discounted_cost' => '10.5'
      },
      {
        'lineitem/type' => 'Discount',
        'resource/service' => 'AmazonS3',
        'resource/id' => 'arn:aws:s3:::example-bucket',
        'time/usage_start' => '2024-09-16T13:00:00Z',
        'cost/cost' => '-1.5',
        'cost/discounted_cost' => '-1.5'
        }
    ]
  end

  # Interaction 2 (operation "sum"). Carries `resource/tag:team`, an extra CBF
  # column that is not one of the six modelled ones.
  let(:cassette_sum_rows) do
    [
      {
        'lineitem/type' => 'CommittedUsePurchase',
        'resource/service' => 'AmazonEC2',
        'resource/id' => 'i-0abc123def4567890',
        'time/usage_start' => '2024-09-16T14:00:00Z',
        'cost/cost' => '48.75',
        'cost/discounted_cost' => '40',
        'resource/tag:team' => 'platform'
        }
    ]
  end

  # Minimal row that satisfies normalize_cbf_row's required columns.
  let(:minimal_cbf_row) do
    {
      'lineitem/type' => 'Usage',
      'time/usage_start' => '2024-09-16T13:00:00Z',
      'cost/cost' => '1'
    }
  end

  let(:telemetry_records) do
    [
      { 'timestamp' => '2024-09-16T13:00:00Z', 'element-name' => 'acme', 'value' => '12',
        'unit' => 'requests' },
      { 'timestamp' => '2024-09-16T14:00:00Z', 'element-name' => 'globex', 'value' => '7',
        'unit' => 'requests' }
    ]
  end

  # ---------------------------------------------------------------------------
  # Request capture
  # ---------------------------------------------------------------------------
  # `captured` collects the live WebMock::RequestSignature objects in call order,
  # so an example can assert on the *parsed* body without re-deriving the URL.
  let(:captured) { [] }

  # Stubs `method url` and records every matching request.
  def stub_capture(method, url, status: 200, body: '{"status":"accepted"}')
    recorder = captured
    stub_request(method, url).to_return do |request|
      recorder << request
      { status: status, headers: { 'Content-Type' => 'application/json' }, body: body }
    end
  end

  def captured_body(index = 0)
    JSON.parse(captured.fetch(index).body)
  end

  def billing_drop_url(id = connection_id)
    "#{api_host}/v2/connections/billing/anycost/#{id}/billing_drops"
  end

  #############################################################################
  # send_anycost_billing_drop
  #############################################################################
  describe 'send_anycost_billing_drop' do
    subject(:action) { connector.actions.send_anycost_billing_drop }

    describe 'request body envelope' do
      # This is the assertion CloudZero's own AnyCost integration tests make:
      # the drop envelope is exactly month + operation + data. A drop missing any
      # one of the three is rejected server-side, and `data` under a different
      # key (`records`, `rows`, ...) silently uploads nothing.
      it "sends all three of 'month', 'operation' and 'data' in the body" do
        stub_capture(:post, billing_drop_url, status: 201)

        action.invoke('connection_id' => connection_id, 'month' => '2024-09',
                      'operation' => 'replace_hourly', 'data' => cassette_replace_rows)

        body = captured_body
        expect(body.keys).to include('month', 'operation', 'data')
        expect(body['month']).to eq('2024-09')
        expect(body['operation']).to eq('replace_hourly')
        expect(body['data']).to be_an(Array).and have_attributes(length: 2)
      end

      it 'sends nothing beyond the three envelope keys' do
        stub_capture(:post, billing_drop_url, status: 201)

        action.invoke('connection_id' => connection_id, 'month' => '2024-09',
                      'operation' => 'sum', 'data' => cassette_sum_rows)

        expect(captured_body.keys.sort).to eq(%w[data month operation])
      end

      it 'sends the body as JSON with the raw API key in Authorization' do
        stub_capture(:post, billing_drop_url, status: 201)

        action.invoke('connection_id' => connection_id, 'month' => '2024-09',
                      'operation' => 'sum', 'data' => cassette_sum_rows)

        expect(a_request(:post, billing_drop_url).with { |request|
          request.headers['Content-Type'] == 'application/json' &&
            request.headers['Authorization'] == 'test-api-key'
        }).to have_been_made.once
      end
    end

    describe 'operation' do
      # =======================================================================
      # SAFETY PROPERTY: the destructive mode is NEVER reachable by accident.
      #
      # `replace_hourly` tells CloudZero to DELETE every existing row for the
      # target month before writing this job's rows. There is no dry run, no
      # undo, and no idempotency key. `sum` merely appends, so a mistaken `sum`
      # costs a double-count that can be corrected; a mistaken `replace_hourly`
      # destroys cost history that the customer may not be able to re-derive.
      #
      # The two failure modes are therefore NOT symmetric, which is why the
      # non-destructive mode is the default and the destructive one must be an
      # explicit, deliberate choice. These examples pin that asymmetry
      # directly: every path that does not NAME `replace_hourly` must put
      # "sum" on the wire, and must never put "replace_hourly" there.
      #
      # `.execute` rather than `.invoke`: `operation` is declared optional:
      # false, so the input schema rejects the omission before the fallback in
      # the execute lambda is ever reached. A real recipe reaches this path
      # when the datapill mapped onto Operation resolves to blank at runtime --
      # which is exactly the accident this property guards against.
      # =======================================================================
      #
      # Both no-`operation`-supplied shapes, driven through one body so neither
      # can be fixed in isolation while the other silently regresses.
      {
        'omitted entirely' => {},
        'present but blank' => { 'operation' => '' },
        'present but nil' => { 'operation' => nil },
        'present but whitespace' => { 'operation' => '   ' }
      }.each do |shape, operation_input|
        it "sends 'sum', never 'replace_hourly', when operation is #{shape}" do
          stub_capture(:post, billing_drop_url, status: 201)

          result = action.execute(
            settings,
            { 'connection_id' => connection_id, 'month' => '2024-09',
              'data' => [minimal_cbf_row] }.merge(operation_input)
          )

          # The positive half: the non-destructive mode really is what shipped.
          expect(captured_body['operation']).to eq('sum')
          expect(result['operation']).to eq('sum')
          expect(result['replaced_existing_data']).to be(false)

          # The negative half, asserted independently of the positive one. If a
          # future refactor reintroduces a destructive default, or routes it
          # through some third spelling, this fails even if the assertions
          # above were somehow satisfied.
          expect(captured_body['operation']).not_to eq('replace_hourly')
          expect(result['replaced_existing_data']).not_to be(true)

          # Nothing anywhere in the serialised request may carry the
          # destructive keyword -- not the body, not the URL. This is the
          # assertion that would catch the mode being smuggled through a
          # query param or a second key instead of `operation`.
          request = captured.fetch(0)
          expect(request.body).not_to include('replace_hourly')
          expect(request.uri.to_s).not_to include('replace_hourly')
        end
      end

      # The UI half of the same property. The execute lambda's fallback only
      # covers a blank value arriving at runtime; the field's declared `default`
      # is what a recipe author actually gets pre-filled in the editor. Both
      # must name the non-destructive mode, or the safe fallback is undone by a
      # destructive pre-selection one click away.
      it 'declares the non-destructive mode as the field default' do
        field = connector.actions.send_anycost_billing_drop
                         .input_fields
                         .find { |candidate| candidate['name'] == 'operation' }

        expect(field['default']).to eq('sum')
        expect(field['default']).not_to eq('replace_hourly')
      end

      # The opt-in half of the same property: making the default safe must not
      # make the destructive mode unreachable for a recipe that genuinely wants
      # it. Without this, the specs above could be satisfied by hardcoding
      # 'sum' and breaking replace_hourly altogether.
      it "still performs 'replace_hourly' when it is explicitly requested" do
        stub_capture(:post, billing_drop_url, status: 201)

        result = action.execute(settings,
                                'connection_id' => connection_id, 'month' => '2024-09',
                                'operation' => 'replace_hourly',
                                'data' => [minimal_cbf_row])

        expect(captured_body['operation']).to eq('replace_hourly')
        expect(result['operation']).to eq('replace_hourly')
        expect(result['replaced_existing_data']).to be(true)
      end

      it "accepts 'sum' and forwards it verbatim" do
        stub_capture(:post, billing_drop_url)

        result = action.invoke('connection_id' => connection_id, 'month' => '2024-09',
                               'operation' => 'sum', 'data' => [minimal_cbf_row])

        expect(captured_body['operation']).to eq('sum')
        expect(result['operation']).to eq('sum')
        expect(result['replaced_existing_data']).to be(false)
      end

      it 'rejects any other operation without issuing a request' do
        stub_capture(:post, billing_drop_url)

        expect do
          action.execute(settings,
                         'connection_id' => connection_id, 'month' => '2024-09',
                         'operation' => 'replace', 'data' => [minimal_cbf_row])
        end.to raise_error(/Unsupported operation 'replace'/)

        expect(a_request(:post, billing_drop_url)).not_to have_been_made
      end

      # Replaying a drop either wipes a month twice or double-counts it, and
      # CloudZero exposes no idempotency key -- so this action is TIER A and must
      # never be retried.
      it 'does not replay the POST when CloudZero returns an error' do
        stub_request(:post, billing_drop_url)
          .to_return(status: 500, headers: { 'Content-Type' => 'application/json' },
                     body: '{"message":"boom"}')

        expect do
          action.invoke('connection_id' => connection_id, 'month' => '2024-09',
                        'operation' => 'sum', 'data' => [minimal_cbf_row])
        end.to raise_error(/CloudZero server error \(HTTP 500\)/)

        expect(a_request(:post, billing_drop_url)).to have_been_made.once
      end
    end

    describe 'CBF row serialization' do
      it 'keeps slash-namespaced column keys verbatim' do
        stub_capture(:post, billing_drop_url, status: 201)

        action.invoke('connection_id' => connection_id, 'month' => '2024-09',
                      'operation' => 'replace_hourly', 'data' => cassette_replace_rows)

        expect(captured_body['data'].first.keys).to eq(
          ['lineitem/type', 'resource/service', 'resource/id', 'time/usage_start',
           'cost/cost', 'cost/discounted_cost']
        )
        # No key is rewritten into an underscored or dotted form.
        captured_body['data'].each do |row|
          expect(row.keys).to all(include('/'))
        end
      end

      it 'serializes every cost column as a STRING, never a JSON number' do
        stub_capture(:post, billing_drop_url, status: 201)

        action.invoke(
          'connection_id' => connection_id, 'month' => '2024-09', 'operation' => 'sum',
          'data' => [
            minimal_cbf_row.merge('cost/cost' => 12, 'cost/discounted_cost' => 10.5),
            minimal_cbf_row.merge('cost/cost' => '-1.5', 'cost/discounted_cost' => 0)
          ]
        )

        costs = captured_body['data'].flat_map { |row| row.select { |k, _| k.start_with?('cost/') }.values }
        expect(costs).to all(be_a(String))
        expect(captured_body['data'][0]['cost/cost']).to eq('12')
        expect(captured_body['data'][0]['cost/discounted_cost']).to eq('10.5')
        expect(captured_body['data'][1]['cost/cost']).to eq('-1.5')
        expect(captured_body['data'][1]['cost/discounted_cost']).to eq('0')
      end

      it 'renders a numeric cost in plain decimal notation, not scientific' do
        stub_capture(:post, billing_drop_url, status: 201)

        action.invoke('connection_id' => connection_id, 'month' => '2024-09',
                      'operation' => 'sum',
                      'data' => [minimal_cbf_row.merge('cost/cost' => 0.000045)])

        expect(captured_body['data'].first['cost/cost']).to eq('0.000045')
      end

      it 'preserves the hour component of time/usage_start' do
        stub_capture(:post, billing_drop_url, status: 201)

        action.invoke('connection_id' => connection_id, 'month' => '2024-09',
                      'operation' => 'sum',
                      'data' => [minimal_cbf_row.merge('time/usage_start' => '2024-09-16T13:00:00Z')])

        expect(captured_body['data'].first['time/usage_start']).to eq('2024-09-16T13:00:00Z')
      end

      it 'passes an unknown CBF column through untouched' do
        stub_capture(:post, billing_drop_url)

        action.invoke('connection_id' => connection_id, 'month' => '2024-09',
                      'operation' => 'sum', 'data' => cassette_sum_rows)

        row = captured_body['data'].first
        expect(row['resource/tag:team']).to eq('platform')
        expect(row).to eq(cassette_sum_rows.first)
      end

      it 'passes several unknown columns through with their values unchanged' do
        stub_capture(:post, billing_drop_url)
        extras = {
          'resource/account_id' => '123456789012',
          'resource/region' => 'us-east-1',
          'k8s/namespace' => 'checkout',
          'usage/amount' => '3600'
        }

        action.invoke('connection_id' => connection_id, 'month' => '2024-09',
                      'operation' => 'sum', 'data' => [minimal_cbf_row.merge(extras)])

        expect(captured_body['data'].first).to include(extras)
      end

      it 'folds design-time additional_columns into the row as real CBF columns' do
        stub_capture(:post, billing_drop_url)

        action.invoke(
          'connection_id' => connection_id, 'month' => '2024-09', 'operation' => 'sum',
          'data' => [minimal_cbf_row.merge(
            'additional_columns' => [
              { 'name' => 'resource/account_id', 'value' => '123456789012' },
              { 'name' => 'resource/region', 'value' => 'us-east-1' }
            ]
          )]
        )

        row = captured_body['data'].first
        expect(row).to include('resource/account_id' => '123456789012',
                               'resource/region' => 'us-east-1')
        expect(row).not_to have_key('additional_columns')
      end

      it 'rejects a non-decimal cost value before any request is made' do
        stub_capture(:post, billing_drop_url)

        expect do
          action.invoke('connection_id' => connection_id, 'month' => '2024-09',
                        'operation' => 'sum',
                        'data' => [minimal_cbf_row.merge('cost/cost' => '12 USD')])
        end.to raise_error(%r{CBF column 'cost/cost' must be a decimal number})

        expect(a_request(:post, billing_drop_url)).not_to have_been_made
      end

      it 'rejects an unknown lineitem/type before any request is made' do
        stub_capture(:post, billing_drop_url)

        expect do
          action.invoke('connection_id' => connection_id, 'month' => '2024-09',
                        'operation' => 'sum',
                        'data' => [minimal_cbf_row.merge('lineitem/type' => 'Credit')])
        end.to raise_error(%r{CBF column 'lineitem/type' must be one of})

        expect(a_request(:post, billing_drop_url)).not_to have_been_made
      end
    end

    describe 'URL construction' do
      it 'embeds the connection_id in the billing_drops path' do
        stub_capture(:post, billing_drop_url('cz-anycost-1234'), status: 201)

        result = action.invoke('connection_id' => 'cz-anycost-1234', 'month' => '2024-09',
                               'operation' => 'sum', 'data' => [minimal_cbf_row])

        expect(a_request(:post, billing_drop_url('cz-anycost-1234'))).to have_been_made.once
        expect(captured.first.uri.path)
          .to eq('/v2/connections/billing/anycost/cz-anycost-1234/billing_drops')
        expect(result['connection_id']).to eq('cz-anycost-1234')
      end

      it 'embeds a UUID connection_id without mangling it' do
        uuid = '3d7a1b9e-5c42-4f88-9a11-0b6e2f4c8d31'
        stub_capture(:post, billing_drop_url(uuid), status: 201)

        action.invoke('connection_id' => uuid, 'month' => '2024-09',
                      'operation' => 'replace_hourly', 'data' => [minimal_cbf_row])

        expect(captured.first.uri.path)
          .to eq("/v2/connections/billing/anycost/#{uuid}/billing_drops")
      end

      it "refuses a connection_id containing '/' rather than rewriting the path" do
        expect do
          action.invoke('connection_id' => 'tenant/cz-1', 'month' => '2024-09',
                        'operation' => 'sum', 'data' => [minimal_cbf_row])
        end.to raise_error(%r{AnyCost connection ID cannot contain '/'})

        expect(WebMock).not_to have_requested(:post, /.*/)
      end
    end

    describe 'input guards' do
      it "rejects a month that is not 'YYYY-MM'" do
        expect do
          action.invoke('connection_id' => connection_id, 'month' => '2024-09-01',
                        'operation' => 'sum', 'data' => [minimal_cbf_row])
        end.to raise_error(/Billing month must be formatted 'YYYY-MM'/)

        expect(WebMock).not_to have_requested(:post, /.*/)
      end

      it 'rejects a month with an out-of-range month number' do
        expect do
          action.invoke('connection_id' => connection_id, 'month' => '2024-13',
                        'operation' => 'sum', 'data' => [minimal_cbf_row])
        end.to raise_error(/Billing month must be formatted 'YYYY-MM'/)
      end

      # An empty replace_hourly drop is the worst possible request this action
      # could make: it would tell CloudZero to keep zero rows for the month.
      it 'refuses an empty rows array instead of wiping the month' do
        expect do
          action.execute(settings,
                         'connection_id' => connection_id, 'month' => '2024-09',
                         'operation' => 'replace_hourly', 'data' => [])
        end.to raise_error(/CBF rows is empty/)

        expect(WebMock).not_to have_requested(:post, /.*/)
      end
    end

    # The committed cassette is the closest thing to a recorded contract for this
    # endpoint. Matched on method + path + body_as_json, so the example only
    # passes if the connector reproduces the recorded envelope byte-for-byte
    # after JSON parsing.
    describe 'against the committed cassette' do
      it 'replays the recorded replace_hourly drop and returns 201' do
        result = VCR.use_cassette('anycost_billing_drop', match_requests_on: match_body) do
          action.invoke('connection_id' => connection_id, 'month' => '2024-09',
                        'operation' => 'replace_hourly', 'data' => cassette_replace_rows)
        end

        expect(result['http_status']).to eq(201)
        expect(result['rows_sent']).to eq(2)
        expect(result['replaced_existing_data']).to be(true)
        expect(result['response']).to include('status' => 'accepted', 'record_count' => 2)
        expect(a_request(:post, billing_drop_url)).to have_been_made.once
      end

      it 'replays the recorded sum drop, extra CBF column and all' do
        result = VCR.use_cassette('anycost_billing_drop', match_requests_on: match_body) do
          action.invoke('connection_id' => connection_id, 'month' => '2024-09',
                        'operation' => 'sum', 'data' => cassette_sum_rows)
        end

        expect(result['http_status']).to eq(200)
        expect(result['rows_sent']).to eq(1)
        expect(result['replaced_existing_data']).to be(false)
        expect(result['response']).to include('operation' => 'sum')
      end
    end
  end

  #############################################################################
  # TELEMETRY
  #############################################################################
  describe 'telemetry actions' do
    def telemetry_url(suffix)
      "#{api_host}/v1/telemetry/#{suffix}"
    end

    describe 'send_unit_metric_telemetry' do
      subject(:action) { connector.actions.send_unit_metric_telemetry }

      it 'POSTs to /v1/telemetry/{stream_name}/records' do
        stub_capture(:post, telemetry_url('active-users/records'))

        result = action.invoke('stream_name' => 'active-users', 'records' => telemetry_records)

        expect(a_request(:post, telemetry_url('active-users/records'))).to have_been_made.once
        expect(captured.first.uri.path).to eq('/v1/telemetry/active-users/records')
        expect(result['stream_name']).to eq('active-users')
        expect(result['records_sent']).to eq(2)
      end

      it "wraps the records in a 'records' envelope" do
        stub_capture(:post, telemetry_url('active-users/records'))

        action.invoke('stream_name' => 'active-users', 'records' => telemetry_records)

        expect(captured_body.keys).to eq(['records'])
        expect(captured_body['records']).to eq(telemetry_records)
      end

      it 'folds filter_entries into a filter object and drops response-only keys' do
        stub_capture(:post, telemetry_url('active-users/records'))

        action.invoke(
          'stream_name' => 'active-users',
          'records' => [{
            'id' => 'server-assigned',
            'raw_json' => '{"ignored":true}',
            'timestamp' => '2024-09-16T13:00:00Z',
            'value' => '12',
            'filter_entries' => [{ 'name' => 'Team', 'values' => %w[platform data] }],
            'additional_properties' => [{ 'name' => 'tenant', 'value' => 'acme' }]
          }]
        )

        record = captured_body['records'].first
        expect(record).to include('filter' => { 'Team' => %w[platform data] }, 'tenant' => 'acme')
        expect(record.keys).not_to include('id', 'raw_json', 'filter_entries',
                                           'additional_properties')
      end

      it 'does not replay the POST on failure' do
        stub_request(:post, telemetry_url('active-users/records'))
          .to_return(status: 503, headers: { 'Content-Type' => 'application/json' },
                     body: '{"message":"unavailable"}')

        expect do
          action.invoke('stream_name' => 'active-users', 'records' => telemetry_records)
        end.to raise_error(/CloudZero server error \(HTTP 503\)/)

        expect(a_request(:post, telemetry_url('active-users/records'))).to have_been_made.once
      end

      it 'refuses an empty records array' do
        expect do
          action.execute(settings, 'stream_name' => 'active-users', 'records' => [])
        end.to raise_error(/Telemetry records is empty/)

        expect(WebMock).not_to have_requested(:post, /.*/)
      end

      it "refuses a stream name containing '/'" do
        expect do
          action.invoke('stream_name' => 'team/active-users', 'records' => telemetry_records)
        end.to raise_error(%r{Stream name cannot contain '/'})
      end
    end

    describe 'delete_unit_metric_telemetry' do
      subject(:action) { connector.actions.delete_unit_metric_telemetry }

      it 'DELETEs /v1/telemetry/{stream_name}/records with the records in the body' do
        stub_capture(:delete, telemetry_url('active-users/records'), body: '{"message":"deleted"}')

        result = action.invoke('stream_name' => 'active-users', 'records' => telemetry_records)

        expect(a_request(:delete, telemetry_url('active-users/records'))).to have_been_made.once
        expect(captured.first.uri.path).to eq('/v1/telemetry/active-users/records')
        expect(captured_body).to eq('records' => telemetry_records)
        expect(result['records_submitted']).to eq(2)
      end

      it 'refuses an unqualified delete with no records' do
        expect do
          action.execute(settings, 'stream_name' => 'active-users', 'records' => [])
        end.to raise_error(/refusing to send an unqualified delete/)

        expect(WebMock).not_to have_requested(:delete, /.*/)
      end
    end

    describe 'delete_telemetry_stream' do
      subject(:action) { connector.actions.delete_telemetry_stream }

      it 'DELETEs /v1/telemetry/{stream_name} with no /records suffix' do
        stub_capture(:delete, telemetry_url('active-users'), body: '{"message":"stream deleted"}')

        result = action.invoke('stream_name' => 'active-users')

        expect(a_request(:delete, telemetry_url('active-users'))).to have_been_made.once
        expect(captured.first.uri.path).to eq('/v1/telemetry/active-users')
        expect(result).to include('stream_name' => 'active-users', 'deleted' => true,
                                  'http_status' => 200)
      end

      it "refuses a stream name containing '/'" do
        expect do
          action.invoke('stream_name' => 'a/b')
        end.to raise_error(%r{Stream name cannot contain '/'})

        expect(WebMock).not_to have_requested(:delete, /.*/)
      end
    end

    describe 'send_allocation_telemetry' do
      subject(:action) { connector.actions.send_allocation_telemetry }

      it 'POSTs to /v1/telemetry/allocation/{stream_name}/sum for the sum variant' do
        stub_capture(:post, telemetry_url('allocation/team-allocation/sum'))

        result = action.invoke('stream_name' => 'team-allocation', 'operation' => 'sum',
                               'records' => telemetry_records)

        expect(a_request(:post, telemetry_url('allocation/team-allocation/sum')))
          .to have_been_made.once
        expect(captured.first.uri.path).to eq('/v1/telemetry/allocation/team-allocation/sum')
        expect(captured_body.keys).to eq(['records'])
        expect(result).to include('operation' => 'sum', 'records_sent' => 2)
      end

      it 'POSTs to /v1/telemetry/allocation/{stream_name}/replace for the replace variant' do
        stub_capture(:post, telemetry_url('allocation/team-allocation/replace'))

        result = action.invoke('stream_name' => 'team-allocation', 'operation' => 'replace',
                               'records' => telemetry_records)

        expect(a_request(:post, telemetry_url('allocation/team-allocation/replace')))
          .to have_been_made.once
        expect(captured.first.uri.path).to eq('/v1/telemetry/allocation/team-allocation/replace')
        expect(result['operation']).to eq('replace')
      end

      it "defaults to the 'sum' endpoint when operation is omitted" do
        stub_capture(:post, telemetry_url('allocation/team-allocation/sum'))

        result = action.execute(settings, 'stream_name' => 'team-allocation',
                                          'records' => telemetry_records)

        expect(captured.first.uri.path).to eq('/v1/telemetry/allocation/team-allocation/sum')
        expect(result['operation']).to eq('sum')
      end

      # An unvalidated operation would be interpolated straight into the path, so
      # this guard is what keeps a typo from POSTing to an arbitrary URL.
      it 'rejects an operation outside sum/replace without issuing a request' do
        expect do
          action.execute(settings, 'stream_name' => 'team-allocation',
                                   'operation' => 'delete', 'records' => telemetry_records)
        end.to raise_error(/Unsupported operation 'delete'/)

        expect(WebMock).not_to have_requested(:post, /.*/)
      end

      it 'does not replay the POST on failure' do
        stub_request(:post, telemetry_url('allocation/team-allocation/sum'))
          .to_return(status: 500, headers: { 'Content-Type' => 'application/json' },
                     body: '{"message":"boom"}')

        expect do
          action.invoke('stream_name' => 'team-allocation', 'operation' => 'sum',
                        'records' => telemetry_records)
        end.to raise_error(/CloudZero server error \(HTTP 500\)/)

        expect(a_request(:post, telemetry_url('allocation/team-allocation/sum')))
          .to have_been_made.once
      end

      it 'refuses an empty records array' do
        expect do
          action.execute(settings, 'stream_name' => 'team-allocation', 'operation' => 'sum',
                                   'records' => [])
        end.to raise_error(/Allocation telemetry records is empty/)
      end
    end

    describe 'delete_allocation_telemetry' do
      subject(:action) { connector.actions.delete_allocation_telemetry }

      # CloudZero exposes this as a POST to /delete, not an HTTP DELETE.
      it 'POSTs to /v1/telemetry/allocation/{stream_name}/delete' do
        stub_capture(:post, telemetry_url('allocation/team-allocation/delete'),
                     body: '{"message":"deleted"}')

        result = action.invoke('stream_name' => 'team-allocation', 'records' => telemetry_records)

        expect(a_request(:post, telemetry_url('allocation/team-allocation/delete')))
          .to have_been_made.once
        expect(captured.first.method).to eq(:post)
        expect(captured.first.uri.path).to eq('/v1/telemetry/allocation/team-allocation/delete')
        expect(captured_body.keys).to eq(['records'])
        expect(result['records_submitted']).to eq(2)
      end

      it 'does not fall back to an HTTP DELETE' do
        stub_capture(:post, telemetry_url('allocation/team-allocation/delete'),
                     body: '{"message":"deleted"}')

        action.invoke('stream_name' => 'team-allocation', 'records' => telemetry_records)

        expect(WebMock).not_to have_requested(:delete, /.*/)
      end

      it 'refuses an unqualified delete with no records' do
        expect do
          action.execute(settings, 'stream_name' => 'team-allocation', 'records' => [])
        end.to raise_error(/refusing to send an unqualified delete/)

        expect(WebMock).not_to have_requested(:post, /.*/)
      end
    end

    describe 'stream name in the URL' do
      it 'uses the stream name given, for every telemetry endpoint' do
        stream = 'unit-metric.stream-2024_09'

        stub_capture(:post, telemetry_url("#{stream}/records"))
        connector.actions.send_unit_metric_telemetry
                 .invoke('stream_name' => stream, 'records' => telemetry_records)

        stub_capture(:post, telemetry_url("allocation/#{stream}/sum"))
        connector.actions.send_allocation_telemetry
                 .invoke('stream_name' => stream, 'operation' => 'sum',
                         'records' => telemetry_records)

        stub_capture(:delete, telemetry_url(stream))
        connector.actions.delete_telemetry_stream.invoke('stream_name' => stream)

        expect(captured.map { |request| request.uri.path }).to eq(
          ["/v1/telemetry/#{stream}/records",
           "/v1/telemetry/allocation/#{stream}/sum",
           "/v1/telemetry/#{stream}"]
        )
      end
    end
  end
end
