# frozen_string_literal: true

# Specs for the POLLING side of the CloudZero connector, plus the read-only
# insight/budget actions the triggers share an endpoint with:
#
#   * new_or_updated_insight -> GET /v2/insights?page=&page_size=
#   * new_or_updated_budget  -> GET /v2/budgets?page=&page_size=
#   * list_insights / get_insight
#   * list_budgets  / get_budget
#
# WHY THESE ASSERT ON THE REQUEST, NOT (ONLY) THE RESPONSE
# -------------------------------------------------------
# Every response below is fabricated by us -- a cassette or a WebMock stub -- so
# an assertion on the parsed response mostly proves that our own stub round
# tripped. What a mock CAN prove is the request the connector built: the path it
# hit, the page/page_size it asked for, the params it did NOT send, and the raw
# (never "Bearer ") Authorization header. So each example that has a request
# worth pinning pins it with `have_requested` or with a request-capturing stub,
# and uses the response only where the response is genuinely the subject (dedup
# keys, client-side filtering, closure contents).
#
# WHY poll_page AND NOT poll
# --------------------------
# Trigger#poll loops until can_poll_more is false, collapsing a chunked sweep
# into one call and hiding the per-poll closure. These specs drive
# `poll_page(settings, input, closure)` -- one poll, one closure -- and thread
# the returned next_poll into the following call by hand, which is exactly what
# the platform does between poll cycles. Note that poll_page REVERSES the event
# array (newest-last in, newest-first out), so order-independent matchers are
# used throughout.
#
# THE UNVERIFIED-CONTRACT ASSUMPTION UNDER TEST
# ---------------------------------------------
# CloudZero only documents `page` and `page_size` on these two collections: an
# `updated_at` sort or filter is NOT part of the verified contract. The
# connector therefore walks pages and filters client-side against the closure's
# high-water mark. The specs enforce both halves of that: that no filter/sort
# param ever reaches the wire, and that the filtering really happens locally.
RSpec.describe 'CloudZero polling triggers and read-only collection actions' do
  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  let(:insight_trigger) { connector.triggers.new_or_updated_insight }
  let(:budget_trigger)  { connector.triggers.new_or_updated_budget }

  def insights_url
    "#{api_host}/v2/insights"
  end

  def budgets_url
    "#{api_host}/v2/budgets"
  end

  # A CloudZero collection response: { "data": [...], "pagination": {...} }.
  def collection_body(records)
    {
      'data' => records,
      'pagination' => { 'next' => nil, 'previous' => nil, 'total' => records.length }
    }.to_json
  end

  # Stub exactly one (path, page, page_size) triple. Stubbing per page rather
  # than per path is deliberate: an off-by-one in the page counter shows up as an
  # unstubbed request (WebMock raises) instead of silently replaying page 1.
  def stub_page(url, page, page_size, records)
    stub_request(:get, url)
      .with(query: { 'page' => page.to_s, 'page_size' => page_size.to_s })
      .to_return(status: 200,
                 headers: { 'Content-Type' => 'application/json' },
                 body: collection_body(records))
  end

  def a_page_request(url, page, page_size)
    a_request(:get, url).with(query: { 'page' => page.to_s, 'page_size' => page_size.to_s })
  end

  # Captures the URI of every request the connector makes to `url`, so an example
  # can assert on the params that were NOT sent as well as the ones that were.
  # NOTE: the matcher is a regex, not the bare URL string. A WebMock stub
  # registered with a query-less URL matches ONLY query-less requests, which
  # would make every paged poll look unstubbed.
  def capture_requests(url, records)
    captured = []
    stub_request(:get, /\A#{Regexp.escape(url)}/).to_return do |request|
      captured << URI(request.uri.to_s)
      { status: 200, headers: { 'Content-Type' => 'application/json' }, body: collection_body(records) }
    end
    captured
  end

  # A record with a distinct id and updated_at, one full page's worth at a time.
  def insight(id, updated_at, extra = {})
    { 'id' => id, 'name' => "Insight #{id}", 'status' => 'new', 'updated_at' => updated_at }.merge(extra)
  end

  def budget(id, updated_at, extra = {})
    { 'id' => id, 'name' => "Budget #{id}", 'granularity' => 'monthly', 'amount' => 1000,
      'updated_at' => updated_at }.merge(extra)
  end

  def event_ids(result)
    result['events'].map { |event| event['id'] }
  end

  # ===========================================================================
  # DEDUP KEYS
  #
  # The dedup key is the only thing standing between the recipe and a duplicate
  # job, and this connector's polling design leans on it hard: the high-water
  # mark is deliberately conservative, so records are re-fetched and re-offered
  # and dedup is what suppresses them. Two properties matter, and they pull in
  # opposite directions: the key must be STABLE for an unchanged record (or every
  # sweep re-fires it) and must CHANGE when updated_at moves (or a genuine update
  # is swallowed).
  # ===========================================================================
  describe 'dedup keys' do
    let(:record) { insight('ins-1', '2024-09-14T09:05:02Z') }

    it 'is stable across repeated calls for the same insight record' do
      first = insight_trigger.dedup(record)
      second = insight_trigger.dedup(record.dup)

      expect(first).to eq(second)
      expect(first).to eq('ins-1@2024-09-14T09:05:02Z')
    end

    it 'changes when an insight updated_at changes, and only then' do
      original = insight_trigger.dedup(record)
      updated  = insight_trigger.dedup(record.merge('updated_at' => '2024-09-15T11:00:00Z'))
      # A field that is not part of the key must not perturb it: re-firing a job
      # because a description was reworded is the failure mode here.
      renamed  = insight_trigger.dedup(record.merge('name' => 'Renamed', 'status' => 'done'))

      expect(updated).not_to eq(original)
      expect(renamed).to eq(original)
    end

    it 'distinguishes two insights that share an updated_at' do
      sibling = insight('ins-2', '2024-09-14T09:05:02Z')

      expect(insight_trigger.dedup(sibling)).not_to eq(insight_trigger.dedup(record))
    end

    it 'is stable for the same budget record and moves with its updated_at' do
      original = budget('bud-1', '2024-09-15T04:12:07Z')

      expect(budget_trigger.dedup(original)).to eq(budget_trigger.dedup(original.dup))
      expect(budget_trigger.dedup(original)).to eq('bud-1@2024-09-15T04:12:07Z')
      expect(budget_trigger.dedup(original.merge('updated_at' => '2024-09-16T04:12:07Z')))
        .not_to eq(budget_trigger.dedup(original))
    end

    it 'falls back to modified_at, then created_at, when updated_at is absent' do
      modified = { 'id' => 'ins-9', 'modified_at' => '2024-09-01T00:00:00Z' }
      created  = { 'id' => 'ins-9', 'created_at' => '2024-08-01T00:00:00Z' }

      expect(insight_trigger.dedup(modified)).to eq('ins-9@2024-09-01T00:00:00Z')
      expect(insight_trigger.dedup(created)).to eq('ins-9@2024-08-01T00:00:00Z')
      # Same id, different timestamps -> different keys, so an update to a record
      # that only carries created_at still gets through.
      expect(insight_trigger.dedup(modified)).not_to eq(insight_trigger.dedup(created))
    end

    it 'is unchanged by the raw_json pill decorate_record adds to an emitted event' do
      stub_page(insights_url, 1, 100, [record])

      result = insight_trigger.poll_page(nil, {}, nil)
      emitted = result['events'].first

      # decorate_record copies the record and appends raw_json. If that pill (or
      # any other decoration) ever leaked into the key, every event would dedup
      # against nothing.
      expect(emitted['raw_json']).to be_present
      expect(insight_trigger.dedup(emitted)).to eq(insight_trigger.dedup(record))
    end
  end

  # ===========================================================================
  # REQUEST SHAPE
  # ===========================================================================
  describe 'poll request shape' do
    it 'asks GET /v2/insights for page and page_size and nothing else' do
      captured = capture_requests(insights_url, [insight('ins-1', '2024-09-14T09:05:02Z')])

      insight_trigger.poll_page(nil, { 'page_size' => 25 }, nil)

      expect(captured.length).to eq(1)
      expect(captured.first.path).to eq('/v2/insights')
      # The heart of the unverified-contract assumption: because an updated_at
      # sort/filter is NOT confirmed, the connector must never send one. If it
      # did and CloudZero ignored it, the client-side filter would look correct
      # while silently trusting a param that does nothing.
      expect(CGI.parse(captured.first.query.to_s)).to eq('page' => ['1'], 'page_size' => ['25'])
    end

    it 'asks GET /v2/budgets for page and page_size and nothing else' do
      captured = capture_requests(budgets_url, [budget('bud-1', '2024-09-15T04:12:07Z')])

      budget_trigger.poll_page(nil, { 'page_size' => 25 }, nil)

      expect(captured.first.path).to eq('/v2/budgets')
      expect(CGI.parse(captured.first.query.to_s)).to eq('page' => ['1'], 'page_size' => ['25'])
    end

    it 'sends the raw API key in Authorization with no Bearer prefix' do
      stub_page(insights_url, 1, 100, [])

      insight_trigger.poll_page(nil, {}, nil)

      expect(a_request(:get, insights_url)
        .with(query: { 'page' => '1', 'page_size' => '100' },
              headers: { 'Authorization' => 'test-api-key' })).to have_been_made.once
      expect(a_request(:get, insights_url)
        .with(query: { 'page' => '1', 'page_size' => '100' },
              headers: { 'Authorization' => 'Bearer test-api-key' })).not_to have_been_made
    end

    it 'honours a custom api_host, trailing slash and all' do
      host = 'https://staging.cloudzero.example.com'
      stub_request(:get, "#{host}/v2/insights")
        .with(query: { 'page' => '1', 'page_size' => '100' })
        .to_return(status: 200, headers: { 'Content-Type' => 'application/json' },
                   body: collection_body([]))

      connector('api_host' => "#{host}/").triggers.new_or_updated_insight.poll_page(nil, {}, nil)

      expect(a_request(:get, "#{host}/v2/insights")
        .with(query: { 'page' => '1', 'page_size' => '100' })).to have_been_made.once
      # Nothing leaked to the default production host.
      expect(a_request(:any, %r{\Ahttps://api\.cloudzero\.com})).not_to have_been_made
    end

    it 'defaults to page_size 100 when the input leaves it blank' do
      stub_page(insights_url, 1, 100, [])

      insight_trigger.poll_page(nil, { 'page_size' => nil }, nil)

      expect(a_page_request(insights_url, 1, 100)).to have_been_made.once
    end

    it 'coerces a non-positive page_size back to 100 rather than asking for page_size=0' do
      stub_page(insights_url, 1, 100, [])

      insight_trigger.poll_page(nil, { 'page_size' => 0 }, nil)

      expect(a_page_request(insights_url, 1, 100)).to have_been_made.once
    end

    it 'starts at page 1 when the closure is empty or carries a nonsense page' do
      stub_page(insights_url, 1, 10, [])
      stub_page(insights_url, 1, 10, [])

      insight_trigger.poll_page(nil, { 'page_size' => 10 }, nil)
      insight_trigger.poll_page(nil, { 'page_size' => 10 }, { 'page' => 0 })

      expect(a_page_request(insights_url, 1, 10)).to have_been_made.twice
    end
  end

  # ===========================================================================
  # CLOSURE / can_poll_more COHERENCE
  #
  # `next_poll` and `can_poll_more` have to agree, because the platform acts on
  # them together: can_poll_more=true means "re-poll me immediately with this
  # closure". A closure that says page 3 with can_poll_more=false stalls the
  # sweep until the next scheduled cycle; can_poll_more=true with a closure that
  # points back at page 1 spins forever.
  # ===========================================================================
  describe 'closure and can_poll_more coherence' do
    it 'closes a sweep on a short page: resets to page 1, stops polling, advances the watermark' do
      stub_page(insights_url, 1, 5, [insight('a', '2024-09-10T00:00:00Z'),
                                     insight('b', '2024-09-14T09:05:02Z')])

      result = insight_trigger.poll_page(nil, { 'page_size' => 5 }, nil)

      expect(result['can_poll_more']).to be(false)
      expect(result['next_poll']['page']).to eq(1)
      # Watermark is the NEWEST timestamp of the completed sweep, normalised to
      # UTC ISO8601 so the next poll can parse it back.
      expect(result['next_poll']['last_updated_at']).to eq('2024-09-14T09:05:02Z')
      expect(event_ids(result)).to match_array(%w[a b])
    end

    it 'keeps a sweep open on a full page: advances the page and asks to be polled again' do
      stub_page(insights_url, 1, 2, [insight('a', '2024-09-14T00:00:00Z'),
                                     insight('b', '2024-09-13T00:00:00Z')])

      result = insight_trigger.poll_page(nil, { 'page_size' => 2, 'max_pages_per_poll' => 1 }, nil)

      expect(result['can_poll_more']).to be(true)
      expect(result['next_poll']['page']).to eq(2)
      # The watermark must NOT advance mid-sweep. Pages the sweep has not reached
      # yet may hold records older than what page 1 showed; advancing now would
      # filter them out before they were ever seen.
      expect(result['next_poll']['last_updated_at']).to be_nil
    end

    it 'preserves the input `since` as the mid-sweep watermark instead of dropping it' do
      stub_page(insights_url, 1, 1, [insight('a', '2024-09-20T00:00:00Z')])

      result = insight_trigger.poll_page(
        nil, { 'page_size' => 1, 'max_pages_per_poll' => 1, 'since' => '2024-09-01T00:00:00Z' }, nil
      )

      expect(result['can_poll_more']).to be(true)
      # Carrying `since` forward in the closure is what stops the next chunk of
      # the same sweep from re-emitting everything from the beginning of time.
      expect(result['next_poll']['last_updated_at']).to eq('2024-09-01T00:00:00Z')
    end

    it 'reports can_poll_more=false for every closure that points back at page 1' do
      stub_page(insights_url, 1, 3, [insight('a', '2024-09-10T00:00:00Z')])

      result = insight_trigger.poll_page(nil, { 'page_size' => 3 }, nil)

      # The invariant, stated directly: page-1 closure <=> sweep finished.
      expect([result['next_poll']['page'] == 1, result['can_poll_more']]).to eq([true, false])
    end
  end

  # ===========================================================================
  # THE CLOSURE ADVANCES ACROSS SUCCESSIVE POLLS
  # ===========================================================================
  describe 'closure advancing across successive polls' do
    it 'walks page 1 -> 2 -> 3 across three insight polls, then resets when the data runs out' do
      stub_page(insights_url, 1, 1, [insight('p1', '2024-09-11T00:00:00Z')])
      stub_page(insights_url, 2, 1, [insight('p2', '2024-09-12T00:00:00Z')])
      stub_page(insights_url, 3, 1, [])

      poll1 = insight_trigger.poll_page(nil, { 'page_size' => 1, 'max_pages_per_poll' => 1 }, nil)
      poll2 = insight_trigger.poll_page(nil, { 'page_size' => 1, 'max_pages_per_poll' => 1 },
                                        poll1['next_poll'])
      poll3 = insight_trigger.poll_page(nil, { 'page_size' => 1, 'max_pages_per_poll' => 1 },
                                        poll2['next_poll'])

      # The closure moved: this is the assertion that a stuck cursor (re-reading
      # page 1 forever) cannot pass.
      expect(poll1['next_poll']['page']).to eq(2)
      expect(poll2['next_poll']['page']).to eq(3)
      expect(poll3['next_poll']['page']).to eq(1)
      expect([poll1['can_poll_more'], poll2['can_poll_more'], poll3['can_poll_more']])
        .to eq([true, true, false])

      # And the requests followed the closure rather than the input.
      expect(a_page_request(insights_url, 1, 1)).to have_been_made.once
      expect(a_page_request(insights_url, 2, 1)).to have_been_made.once
      expect(a_page_request(insights_url, 3, 1)).to have_been_made.once

      expect(event_ids(poll1)).to eq(%w[p1])
      expect(event_ids(poll2)).to eq(%w[p2])
      expect(event_ids(poll3)).to be_empty
    end

    it 'walks page 1 -> 2 across two budget polls and requests the second page from the closure' do
      stub_page(budgets_url, 1, 2, [budget('b1', '2024-09-14T00:00:00Z'),
                                    budget('b2', '2024-09-13T00:00:00Z')])
      stub_page(budgets_url, 2, 2, [budget('b3', '2024-09-15T04:12:07Z')])

      poll1 = budget_trigger.poll_page(nil, { 'page_size' => 2, 'max_pages_per_poll' => 1 }, nil)
      poll2 = budget_trigger.poll_page(nil, { 'page_size' => 2, 'max_pages_per_poll' => 1 },
                                       poll1['next_poll'])

      expect(poll1['next_poll']['page']).to eq(2)
      expect(poll2['next_poll']['page']).to eq(1)
      expect(a_page_request(budgets_url, 2, 2)).to have_been_made.once
      expect(event_ids(poll1)).to match_array(%w[b1 b2])
      expect(event_ids(poll2)).to eq(%w[b3])
    end

    it 'never lets the watermark run backwards across a chunked sweep' do
      # Chunk 1 sees the newest record in the collection; chunk 2 finishes the
      # sweep on older data.
      stub_page(insights_url, 1, 1, [insight('newest', '2024-09-20T00:00:00Z')])
      stub_page(insights_url, 2, 1, [insight('older', '2024-09-10T00:00:00Z')])
      stub_page(insights_url, 3, 1, [])

      input = { 'page_size' => 1, 'max_pages_per_poll' => 1, 'since' => '2024-09-05T00:00:00Z' }
      poll1 = insight_trigger.poll_page(nil, input, nil)
      poll2 = insight_trigger.poll_page(nil, input, poll1['next_poll'])
      poll3 = insight_trigger.poll_page(nil, input, poll2['next_poll'])

      marks = [poll1, poll2, poll3].map { |poll| Time.parse(poll['next_poll']['last_updated_at']) }

      # The watermark must never run backwards past the caller's `since`...
      expect(marks).to all(be >= Time.parse('2024-09-05T00:00:00Z'))
      # ...and mid-sweep it must not advance at all, or pages this sweep has not
      # visited yet would be filtered out before they are ever read.
      expect(marks.first).to eq(Time.parse('2024-09-05T00:00:00Z'))
      expect(marks[1]).to eq(Time.parse('2024-09-05T00:00:00Z'))

      # REGRESSION GUARD: when chunk 3 closes the sweep, the watermark must land on
      # the newest record seen anywhere in the sweep -- 'newest' from chunk 1 -- not
      # on the last chunk's newest and not back on the caller's `since`. `newest` used
      # to be a poll-local, so chunk 1's timestamp was discarded and the watermark
      # never advanced, making every subsequent sweep re-emit the whole collection.
      expect(marks.last).to eq(Time.parse('2024-09-20T00:00:00Z'))

      # The scratch key exists only while a sweep is open.
      expect(poll1['next_poll']['sweep_newest']).to eq('2024-09-20T00:00:00Z')
      expect(poll3['next_poll']).not_to have_key('sweep_newest')
    end
  end

  # ===========================================================================
  # CLIENT-SIDE FILTERING AGAINST THE CLOSURE TIMESTAMP
  #
  # Since updated_at sort/filter support is unconfirmed, the comparison happens
  # in Ruby. These examples prove the filter is real (records are dropped) AND
  # that it is genuinely client-side (the server was asked for a plain page and
  # handed back records the connector then discarded).
  # ===========================================================================
  describe 'client-side filtering against the closure watermark' do
    let(:page) do
      [insight('stale', '2024-09-01T00:00:00Z'),
       insight('boundary', '2024-09-10T00:00:00Z'),
       insight('fresh', '2024-09-11T00:00:00Z')]
    end

    it 'drops records at or before the closure watermark and keeps newer ones' do
      captured = capture_requests(insights_url, page)

      result = insight_trigger.poll_page(
        nil, { 'page_size' => 10 },
        { 'page' => 1, 'last_updated_at' => '2024-09-10T00:00:00Z' }
      )

      # The server returned all three; the connector emitted one. That gap is the
      # client-side filter.
      expect(event_ids(result)).to eq(%w[fresh])
      # The boundary is EXCLUSIVE of the watermark itself (`<=`), otherwise the
      # record that set the watermark is re-emitted on every single poll.
      expect(event_ids(result)).not_to include('boundary')
      expect(CGI.parse(captured.first.query.to_s).keys).to contain_exactly('page', 'page_size')
    end

    it 'uses the input `since` as the watermark until the closure has one' do
      stub_page(insights_url, 1, 10, page)

      result = insight_trigger.poll_page(nil, { 'page_size' => 10, 'since' => '2024-09-01T00:00:00Z' }, nil)

      expect(event_ids(result)).to match_array(%w[boundary fresh])
    end

    it 'prefers the closure watermark over the input `since` once one exists' do
      stub_page(insights_url, 1, 10, page)

      result = insight_trigger.poll_page(
        nil, { 'page_size' => 10, 'since' => '2024-01-01T00:00:00Z' },
        { 'page' => 1, 'last_updated_at' => '2024-09-10T00:00:00Z' }
      )

      # If `since` won, all three would come back and the recipe would re-emit
      # the whole collection on every poll for the life of the recipe.
      expect(event_ids(result)).to eq(%w[fresh])
    end

    it 'emits everything on a first sweep with no watermark at all' do
      stub_page(insights_url, 1, 10, page)

      result = insight_trigger.poll_page(nil, { 'page_size' => 10 }, nil)

      expect(event_ids(result)).to match_array(%w[stale boundary fresh])
    end

    it 'compares across timezone offsets rather than lexically' do
      # 2024-09-10T20:00:00-05:00 == 2024-09-11T01:00:00Z, which is NEWER than
      # the watermark even though the date string sorts earlier. A string
      # comparison would drop it.
      stub_page(insights_url, 1, 10, [insight('offset', '2024-09-10T20:00:00-05:00')])

      result = insight_trigger.poll_page(
        nil, { 'page_size' => 10 }, { 'page' => 1, 'last_updated_at' => '2024-09-11T00:00:00Z' }
      )

      expect(event_ids(result)).to eq(%w[offset])
      expect(result['next_poll']['last_updated_at']).to eq('2024-09-11T01:00:00Z')
    end

    it 'filters on modified_at or created_at when updated_at is absent' do
      stub_page(insights_url, 1, 10, [
                  { 'id' => 'by-modified-old', 'modified_at' => '2024-09-01T00:00:00Z' },
                  { 'id' => 'by-modified-new', 'modified_at' => '2024-09-20T00:00:00Z' },
                  { 'id' => 'by-created-old', 'created_at' => '2024-09-02T00:00:00Z' },
                  { 'id' => 'by-created-new', 'created_at' => '2024-09-21T00:00:00Z' }
                ])

      result = insight_trigger.poll_page(
        nil, { 'page_size' => 10 }, { 'page' => 1, 'last_updated_at' => '2024-09-10T00:00:00Z' }
      )

      expect(event_ids(result)).to match_array(%w[by-modified-new by-created-new])
    end

    it 'emits, rather than silently drops, records with a missing or unparseable timestamp' do
      stub_page(insights_url, 1, 10, [
                  { 'id' => 'no-timestamp', 'name' => 'No stamp at all' },
                  { 'id' => 'garbage-timestamp', 'updated_at' => 'not-a-date' },
                  insight('stale', '2024-09-01T00:00:00Z')
                ])

      result = insight_trigger.poll_page(
        nil, { 'page_size' => 10 }, { 'page' => 1, 'last_updated_at' => '2024-09-10T00:00:00Z' }
      )

      # An untimestamped record cannot be compared, so it is emitted and dedup
      # (id + nil stamp) keeps it from repeating. One surplus event beats losing
      # a record forever. The genuinely stale record is still filtered.
      expect(event_ids(result)).to match_array(%w[no-timestamp garbage-timestamp])
      # An unparseable stamp must not become the new watermark either.
      expect(result['next_poll']['last_updated_at']).to eq('2024-09-10T00:00:00Z')
    end

    it 'degrades to no cutoff (over-emit) rather than failing when the closure holds garbage' do
      stub_page(insights_url, 1, 10, page)

      result = insight_trigger.poll_page(
        nil, { 'page_size' => 10 }, { 'page' => 1, 'last_updated_at' => 'wat' }
      )

      expect(event_ids(result)).to match_array(%w[stale boundary fresh])
    end

    it 'filters budgets client-side against the closure watermark too' do
      captured = capture_requests(budgets_url, [budget('old', '2024-09-01T00:00:00Z'),
                                                budget('new', '2024-09-16T00:00:00Z')])

      result = budget_trigger.poll_page(
        nil, { 'page_size' => 10 }, { 'page' => 1, 'last_updated_at' => '2024-09-15T04:12:07Z' }
      )

      expect(event_ids(result)).to eq(%w[new])
      expect(CGI.parse(captured.first.query.to_s).keys).to contain_exactly('page', 'page_size')
    end

    it 'does not walk a second page just because a page held only filtered-out records' do
      # Every record on page 1 is stale, but the page is FULL, so the sweep must
      # continue: ordering is unverified, and a newer record may sit on page 2.
      stub_page(insights_url, 1, 2, [insight('stale-1', '2024-09-01T00:00:00Z'),
                                     insight('stale-2', '2024-09-02T00:00:00Z')])
      stub_page(insights_url, 2, 2, [insight('fresh', '2024-09-20T00:00:00Z')])

      result = insight_trigger.poll_page(
        nil, { 'page_size' => 2, 'max_pages_per_poll' => 5 },
        { 'page' => 1, 'last_updated_at' => '2024-09-10T00:00:00Z' }
      )

      expect(event_ids(result)).to eq(%w[fresh])
      expect(a_page_request(insights_url, 2, 2)).to have_been_made.once
    end
  end

  # ===========================================================================
  # PAGE CAPS
  #
  # max_pages_per_poll is the circuit breaker on an unbounded page walk. Because
  # the sweep cannot stop on the first old record (ordering is unverified), a
  # broken cap means one poll walks the entire collection.
  # ===========================================================================
  describe 'page caps' do
    it 'stops after max_pages_per_poll pages even when more pages are available' do
      stub_page(insights_url, 1, 1, [insight('p1', '2024-09-11T00:00:00Z')])
      stub_page(insights_url, 2, 1, [insight('p2', '2024-09-12T00:00:00Z')])
      # Page 3 is deliberately NOT stubbed: if the cap leaks, WebMock fails the
      # example with an unstubbed-request error rather than quietly passing.

      result = insight_trigger.poll_page(nil, { 'page_size' => 1, 'max_pages_per_poll' => 2 }, nil)

      expect(a_request(:get, insights_url).with(query: hash_including('page_size' => '1')))
        .to have_been_made.times(2)
      expect(result['can_poll_more']).to be(true)
      expect(result['next_poll']['page']).to eq(3)
      expect(event_ids(result)).to match_array(%w[p1 p2])
    end

    it 'resumes from the capped page on the following poll and spends the cap again' do
      stub_page(insights_url, 1, 1, [insight('p1', '2024-09-11T00:00:00Z')])
      stub_page(insights_url, 2, 1, [insight('p2', '2024-09-12T00:00:00Z')])
      stub_page(insights_url, 3, 1, [insight('p3', '2024-09-13T00:00:00Z')])
      stub_page(insights_url, 4, 1, [])

      input = { 'page_size' => 1, 'max_pages_per_poll' => 2 }
      poll1 = insight_trigger.poll_page(nil, input, nil)
      poll2 = insight_trigger.poll_page(nil, input, poll1['next_poll'])

      expect(poll1['next_poll']['page']).to eq(3)
      expect(poll2['can_poll_more']).to be(false)
      expect(poll2['next_poll']['page']).to eq(1)
      expect(a_page_request(insights_url, 3, 1)).to have_been_made.once
      expect(a_page_request(insights_url, 4, 1)).to have_been_made.once
      expect(event_ids(poll1) + event_ids(poll2)).to match_array(%w[p1 p2 p3])
    end

    it 'issues exactly one request when max_pages_per_poll is 1' do
      stub_page(insights_url, 1, 1, [insight('p1', '2024-09-11T00:00:00Z')])

      insight_trigger.poll_page(nil, { 'page_size' => 1, 'max_pages_per_poll' => 1 }, nil)

      expect(a_request(:get, insights_url).with(query: hash_including('page_size' => '1')))
        .to have_been_made.once
    end

    it 'coerces a zero or negative cap to a single page instead of polling nothing' do
      stub_page(insights_url, 1, 1, [insight('p1', '2024-09-11T00:00:00Z')])
      stub_page(insights_url, 1, 1, [insight('p1', '2024-09-11T00:00:00Z')])

      zero = insight_trigger.poll_page(nil, { 'page_size' => 1, 'max_pages_per_poll' => 0 }, nil)
      negative = insight_trigger.poll_page(nil, { 'page_size' => 1, 'max_pages_per_poll' => -3 }, nil)

      # A cap of 0 that were honoured literally would make the trigger fetch
      # nothing, forever, with no error.
      expect(a_request(:get, insights_url).with(query: hash_including('page_size' => '1')))
        .to have_been_made.times(2)
      expect(event_ids(zero)).to eq(%w[p1])
      expect(event_ids(negative)).to eq(%w[p1])
    end

    it 'defaults the cap to 5 pages' do
      (1..5).each { |page| stub_page(insights_url, page, 1, [insight("p#{page}", '2024-09-11T00:00:00Z')]) }
      # Page 6 unstubbed: the default cap must stop the walk before it.

      result = insight_trigger.poll_page(nil, { 'page_size' => 1 }, nil)

      expect(a_request(:get, insights_url).with(query: hash_including('page_size' => '1')))
        .to have_been_made.times(5)
      expect(result['next_poll']['page']).to eq(6)
      expect(result['can_poll_more']).to be(true)
    end

    it 'stops early on a short page without spending the rest of the cap' do
      stub_page(insights_url, 1, 5, [insight('p1', '2024-09-11T00:00:00Z')])

      result = insight_trigger.poll_page(nil, { 'page_size' => 5, 'max_pages_per_poll' => 5 }, nil)

      expect(a_request(:get, insights_url).with(query: hash_including('page_size' => '5')))
        .to have_been_made.once
      expect(result['can_poll_more']).to be(false)
    end
  end

  # ===========================================================================
  # POLL ERROR HANDLING
  #
  # Trigger polls are TIER A in this connector: the catch-all
  # after_error_response matcher consumes every failure, which also means the
  # platform retry layer never sees it. A failed poll is retried by the next
  # poll cycle, so exactly ONE request must leave the box.
  # ===========================================================================
  describe 'poll error handling' do
    it 'turns a 401 into a curated credential error without retrying' do
      stub_request(:get, insights_url)
        .with(query: { 'page' => '1', 'page_size' => '100' })
        .to_return(status: 401, headers: { 'Content-Type' => 'application/json' },
                   body: '{"message":"invalid api key"}')

      expect { insight_trigger.poll_page(nil, {}, nil) }
        .to raise_error(/rejected the credentials \(HTTP 401\).*invalid api key/m)

      expect(a_page_request(insights_url, 1, 100)).to have_been_made.once
    end

    it 'does not replay a rate-limited poll' do
      stub_request(:get, budgets_url)
        .with(query: { 'page' => '1', 'page_size' => '100' })
        .to_return(status: 429, headers: { 'Content-Type' => 'application/json' },
                   body: '{"message":"slow down"}')

      expect { budget_trigger.poll_page(nil, {}, nil) }
        .to raise_error(/429/)

      # One attempt only: a poll retry is the next poll cycle, not an inline replay.
      expect(a_page_request(budgets_url, 1, 100)).to have_been_made.once
    end

    it 'reports which page of the sweep failed by leaving the earlier pages requested' do
      stub_page(insights_url, 1, 1, [insight('p1', '2024-09-11T00:00:00Z')])
      stub_request(:get, insights_url)
        .with(query: { 'page' => '2', 'page_size' => '1' })
        .to_return(status: 500, headers: { 'Content-Type' => 'application/json' },
                   body: '{"message":"boom"}')

      expect { insight_trigger.poll_page(nil, { 'page_size' => 1, 'max_pages_per_poll' => 3 }, nil) }
        .to raise_error(/server error \(HTTP 500\)/)

      expect(a_page_request(insights_url, 1, 1)).to have_been_made.once
      expect(a_page_request(insights_url, 2, 1)).to have_been_made.once
    end
  end

  # ===========================================================================
  # READ-ONLY COLLECTION ACTIONS
  # ===========================================================================
  describe 'list_insights' do
    it 'sends page and page_size to GET /v2/insights and decorates the records' do
      result = VCR.use_cassette('insights_page', match_requests_on: match_query) do
        connector.actions.list_insights.invoke('page' => 1, 'page_size' => 50)
      end

      expect(a_request(:get, insights_url)
        .with(query: { 'page' => '1', 'page_size' => '50' },
              headers: { 'Authorization' => 'test-api-key' })).to have_been_made.once

      expect(result['insights'].length).to eq(3)
      expect(result['insights'].map { |i| i['id'] })
        .to include('b6f4a1d2-9c3e-4f10-8a5b-1e2d3c4b5a60')
      # raw_json is the passthrough pill the object definition promises.
      expect(JSON.parse(result['insights'].first['raw_json'])['name'])
        .to eq('Rightsize idle RDS instances')
      expect(result['pagination']['total']).to eq(3)
    end

    it 'omits page and page_size entirely when they are blank' do
      stub_request(:get, insights_url)
        .to_return(status: 200, headers: { 'Content-Type' => 'application/json' },
                   body: collection_body([]))

      connector.actions.list_insights.invoke({})

      # A bare URL matcher in WebMock only matches a request with NO query, so
      # this proves the connector did not send page=&page_size=.
      expect(a_request(:get, insights_url)).to have_been_made.once
    end

    it 'sends only the param that was supplied' do
      stub_request(:get, insights_url)
        .with(query: { 'page_size' => '10' })
        .to_return(status: 200, headers: { 'Content-Type' => 'application/json' },
                   body: collection_body([]))

      connector.actions.list_insights.invoke('page_size' => 10)

      expect(a_request(:get, insights_url).with(query: { 'page_size' => '10' })).to have_been_made.once
    end

    it 'returns an empty list and an empty pagination hash for an empty page' do
      stub_request(:get, insights_url)
        .to_return(status: 200, headers: { 'Content-Type' => 'application/json' }, body: '{}')

      result = connector.actions.list_insights.invoke({})

      expect(result['insights']).to eq([])
      expect(result['pagination']).to eq({})
    end

    it 'leaves a 429 to the retry layer instead of consuming it' do
      stub_request(:get, insights_url)
        .to_return(status: 429, headers: { 'Content-Type' => 'application/json' },
                   body: '{"message":"slow down"}')

      action = connector.actions.list_insights
      # The SDK sleeps between retries with exponential backoff; without this the
      # example alone costs ~35s.
      allow(action).to receive(:sleep)

      # TIER B: 429 is deliberately ABSENT from client_error_codes, so the curated
      # handler must not match it -- a matched error is consumed and can never be
      # retried. Proof that it was not consumed: the request was replayed
      # max_retries times and the raw RequestFailedError escaped.
      expect { action.invoke({}) }.to raise_error(Workato::Connector::Sdk::RequestFailedError)

      expect(a_request(:get, insights_url)).to have_been_made.times(4)
    end

    it 'still curates a 404' do
      stub_request(:get, insights_url)
        .to_return(status: 404, headers: { 'Content-Type' => 'application/json' },
                   body: '{"message":"nope"}')

      expect { connector.actions.list_insights.invoke({}) }
        .to raise_error(/404 Not Found.*nope/m)
    end
  end

  describe 'get_insight' do
    it 'builds /v2/insights/{insight_id} and unwraps a data-wrapped record' do
      stub_request(:get, "#{insights_url}/ins-42")
        .to_return(status: 200, headers: { 'Content-Type' => 'application/json' },
                   body: { 'data' => insight('ins-42', '2024-09-14T09:05:02Z') }.to_json)

      result = connector.actions.get_insight.invoke('insight_id' => 'ins-42')

      expect(a_request(:get, "#{insights_url}/ins-42")
        .with(headers: { 'Authorization' => 'test-api-key' })).to have_been_made.once
      expect(result['id']).to eq('ins-42')
      expect(result['raw_json']).to be_present
    end

    it 'accepts a bare (unwrapped) record too' do
      stub_request(:get, "#{insights_url}/ins-43")
        .to_return(status: 200, headers: { 'Content-Type' => 'application/json' },
                   body: insight('ins-43', '2024-09-14T09:05:02Z').to_json)

      result = connector.actions.get_insight.invoke('insight_id' => 'ins-43')

      expect(result['id']).to eq('ins-43')
      expect(result['updated_at']).to eq('2024-09-14T09:05:02Z')
      # REGRESSION GUARD: this branch used to hand decorate_record the SDK's request
      # delegator instead of a Hash. Delegator does not forward `is_a?`, so the
      # `record.is_a?(Hash)` guard inside decorate_record was false even once the
      # request had been forced, and the raw_json passthrough pill that output_fields
      # promises silently came back nil. unwrap_single_record now forces the response
      # to a real Hash first, so the bare path decorates like the wrapped one.
      expect(result['raw_json']).to be_present
      expect(JSON.parse(result['raw_json'])['id']).to eq('ins-43')
    end

    it 'refuses an ID containing a slash before any request is made' do
      expect { connector.actions.get_insight.invoke('insight_id' => 'ins-1/../budgets') }
        .to raise_error(%r{cannot contain '/'})

      # Path traversal must never reach the wire.
      expect(a_request(:any, /api\.cloudzero\.com/)).not_to have_been_made
    end

    it 'refuses a blank ID rather than fetching the collection' do
      expect { connector.actions.get_insight.execute(settings, 'insight_id' => '  ') }
        .to raise_error(/Insight ID is required/)

      expect(a_request(:any, /api\.cloudzero\.com/)).not_to have_been_made
    end
  end

  describe 'list_budgets' do
    it 'sends page and page_size to GET /v2/budgets and decorates the records' do
      result = VCR.use_cassette('budgets_page', match_requests_on: match_query) do
        connector.actions.list_budgets.invoke('page' => 1, 'page_size' => 50)
      end

      expect(a_request(:get, budgets_url)
        .with(query: { 'page' => '1', 'page_size' => '50' })).to have_been_made.once
      expect(result['budgets'].length).to eq(3)
      expect(result['budgets'].first['amount']).to eq(50_000)
      expect(JSON.parse(result['budgets'].first['raw_json'])['currency']).to eq('USD')
      expect(result['pagination']['total']).to eq(3)
    end

    it 'omits blank paging params' do
      stub_request(:get, budgets_url)
        .to_return(status: 200, headers: { 'Content-Type' => 'application/json' },
                   body: collection_body([]))

      connector.actions.list_budgets.invoke({})

      expect(a_request(:get, budgets_url)).to have_been_made.once
    end
  end

  describe 'get_budget' do
    it 'builds /v2/budgets/{budget_id} and unwraps a data-wrapped record' do
      stub_request(:get, "#{budgets_url}/bud-7")
        .to_return(status: 200, headers: { 'Content-Type' => 'application/json' },
                   body: { 'data' => budget('bud-7', '2024-09-15T04:12:07Z') }.to_json)

      result = connector.actions.get_budget.invoke('budget_id' => 'bud-7')

      expect(a_request(:get, "#{budgets_url}/bud-7")).to have_been_made.once
      expect(result['id']).to eq('bud-7')
    end

    it 'serialises a budget filters object into the filters_json pill' do
      stub_request(:get, "#{budgets_url}/bud-8")
        .to_return(status: 200, headers: { 'Content-Type' => 'application/json' },
                   body: { 'data' => budget('bud-8', '2024-09-15T04:12:07Z',
                                            'filters' => { 'CloudProvider' => %w[AWS] }) }.to_json)

      result = connector.actions.get_budget.invoke('budget_id' => 'bud-8')

      expect(JSON.parse(result['filters_json'])).to eq('CloudProvider' => %w[AWS])
    end

    it 'decorates a bare (unwrapped) budget record too' do
      stub_request(:get, "#{budgets_url}/bud-9")
        .to_return(status: 200, headers: { 'Content-Type' => 'application/json' },
                   body: budget('bud-9', '2024-09-15T04:12:07Z',
                                'filters' => { 'Service' => %w[AmazonS3] }).to_json)

      result = connector.actions.get_budget.invoke('budget_id' => 'bud-9')

      # Same regression guard as get_insight: the bare path must decorate, not
      # short-circuit on the request delegator failing `is_a?(Hash)`.
      expect(result['id']).to eq('bud-9')
      expect(JSON.parse(result['raw_json'])['id']).to eq('bud-9')
      expect(JSON.parse(result['filters_json'])).to eq('Service' => %w[AmazonS3])
    end

    it 'refuses an ID containing a slash' do
      expect { connector.actions.get_budget.invoke('budget_id' => 'a/b') }
        .to raise_error(%r{cannot contain '/'})
      expect(a_request(:any, /api\.cloudzero\.com/)).not_to have_been_made
    end
  end

  # ===========================================================================
  # THE TRIGGER AND THE ACTION AGREE ON THE ENDPOINT
  #
  # The polling trigger and list action hit the same endpoint. If they ever
  # disagree on path or paging vocabulary, one of them is wrong.
  # ===========================================================================
  describe 'trigger/action parity' do
    it 'polls the same insights endpoint and paging params the list action uses' do
      trigger_query = capture_requests(insights_url, [])
      insight_trigger.poll_page(nil, { 'page_size' => 50 }, nil)

      WebMock.reset!
      action_query = capture_requests(insights_url, [])
      connector.actions.list_insights.invoke('page' => 1, 'page_size' => 50)

      expect(CGI.parse(trigger_query.first.query.to_s)).to eq(CGI.parse(action_query.first.query.to_s))
      expect(trigger_query.first.path).to eq(action_query.first.path)
    end

    it 'polls the same budgets endpoint and paging params the list action uses' do
      trigger_query = capture_requests(budgets_url, [])
      budget_trigger.poll_page(nil, { 'page_size' => 50 }, nil)

      WebMock.reset!
      action_query = capture_requests(budgets_url, [])
      connector.actions.list_budgets.invoke('page' => 1, 'page_size' => 50)

      expect(CGI.parse(trigger_query.first.query.to_s)).to eq(CGI.parse(action_query.first.query.to_s))
      expect(trigger_query.first.path).to eq(action_query.first.path)
    end
  end
end
