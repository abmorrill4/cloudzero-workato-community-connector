# =============================================================================
# CloudZero -- Workato community connector
#
# One Ruby hash literal, as the Workato SDK requires. No requires, no code
# outside the hash.
#
# -----------------------------------------------------------------------------
# PROVENANCE OF EVERY API CLAIM IN THIS FILE (read this first)
# -----------------------------------------------------------------------------
# This connector was built WITHOUT access to a live CloudZero account. Every
# statement about CloudZero's API here comes from documents, not from traffic:
#   * CloudZero's published OpenAPI spec,
#   * CloudZero's official adaptor source (cloudzero-anycost-example,
#     cloudzero-litellm-toolkit),
#   * docs.cloudzero.com.
# NOTHING in this file has been observed on the wire against api.cloudzero.com.
# Where a comment says "documented", that means "stated in one of the sources
# above". Statements about the Workato SDK itself are a different matter: those
# were read from the workato-connector-sdk gem's source (1.3.19) and are
# exercised by this connector's specs, which run under WebMock with real network
# access disabled.
#
# -----------------------------------------------------------------------------
# THREE CONTRACT POINTS THAT ARE EASY TO "FIX" INTO BUGS
# -----------------------------------------------------------------------------
#
# 1. AUTHORIZATION IS THE RAW KEY. There is no 'Bearer ' prefix. CloudZero's own
#    published code disagrees with itself (cloudzero-litellm-toolkit sends
#    Bearer, cloudzero-anycost-example sends the raw key); the OpenAPI security
#    scheme and the majority of CloudZero's tooling use the raw key, so that is
#    what this connector sends. See the comment at the apply lambda.
#
# 2. `filters` IS ONE JSON-ENCODED QUERY PARAM, never bracket parameters.
#      correct:  filters={"CloudProvider":["AWS"]}
#      WRONG:    filters[CloudProvider]=AWS
#    See build_cost_params.
#
# 3. `group_by` IS A REPEATED QUERY PARAM (group_by=A&group_by=B), which the
#    SDK's params serializer cannot express -- it emits group_by[]=A. See
#    fetch_cost_page for how the repeats are built, and why.
#
# -----------------------------------------------------------------------------
# ERROR HANDLING AND RETRIES: HOW THE TWO INTERACT (SDK gem 1.3.19)
# -----------------------------------------------------------------------------
# Every request in this connector routes failures through call(:handle_error,
# code, body) so recipe builders get one actionable message instead of a raw
# HTTP error. That choice interacts with `retry_on_response` in a way that is
# not obvious and that decides the retry policy of every operation below.
#
# Mechanism (workato/connector/sdk/request.rb): when a request fails, the SDK
# checks `after_error_response_matches?` FIRST. If the matcher matches, the
# block runs and the RestClient exception is consumed. The platform retry layer
# keys on the `RequestFailedError` that would otherwise have been raised, so a
# matched error is NEVER retried -- `retry_on_response` becomes dead config.
#
# Asserted by this connector's specs against SDK gem 1.3.19, with the responses
# stubbed by WebMock and real network access disabled - no live socket, and no
# real CloudZero response, is involved:
#   .after_error_response(/.*/)         -> 429 handled, 1 request,  no retry
#   .after_error_response(400, 401...)  -> 429 unhandled, 2 requests, retried
#
# So the matcher IS the retry switch, and this connector uses two tiers:
#
#   TIER A -- .after_error_response(/.*/), no retry_on_* declared.
#     Every error gets a curated message and nothing is ever replayed.
#     Used where a replay is harmful or pointless:
#       * /v2/billing/costs        - a 429 there is the 60-per-DAY quota; a
#                                    retry cannot succeed and each attempt
#                                    spends more quota (see handle_error).
#       * all POST writes         - billing drops and telemetry appends are
#                                    non-idempotent and CloudZero exposes no
#                                    idempotency key, so a replayed `sum` drop
#                                    or telemetry POST double-counts spend.
#       * trigger polls           - a failed poll is retried by the next poll
#                                    cycle anyway.
#
#   TIER B -- .after_error_response(*call(:client_error_codes)) plus real
#     retry_on_response / retry_on_request / max_retries.
#     Client errors (400/401/403/404/...) get the curated message and fail
#     fast; 429 and 5xx fall through to the platform retry layer where a retry
#     is actually useful and safe. Used for cheap idempotent reads
#     (dimensions, insights, budgets) and for the two genuine DELETEs, which
#     converge on the same terminal state however often they run.
# =============================================================================
{
  title: 'CloudZero',

  # ---------------------------------------------------------------------------
  # CONNECTION
  # ---------------------------------------------------------------------------
  connection: {
    fields: [
      {
        name: 'api_key',
        label: 'CloudZero API key',
        control_type: 'password',
        optional: false,
        hint: 'Create or copy a key in the CloudZero console under ' \
              '<b>Settings &rarr; API Keys</b>. The value becomes the whole Authorization ' \
              'header on every request (surrounding whitespace is trimmed for you), so ' \
              'paste the key only - do not add a "Bearer" prefix yourself.'
      },
      {
        name: 'api_host',
        label: 'API host',
        control_type: 'url',
        optional: true,
        default: 'https://api.cloudzero.com',
        hint: 'Only set this if CloudZero gave you a non-production host (staging, a ' \
              'dedicated tenant, or a local mock). Leave blank to use ' \
              '<b>https://api.cloudzero.com</b>.'
      }
    ],

    authorization: {
      type: 'custom_auth',

      # CloudZero expects the RAW API key as the entire Authorization header value.
      # There is NO 'Bearer ' prefix - adding one should be expected to fail
      # authentication (that failure has not been observed here, see PROVENANCE).
      #
      # Prior art disagrees on this point, so to be explicit:
      #   - cloudzero-litellm-toolkit sends "Bearer <key>"
      #   - cloudzero-anycost-example sends the raw "<key>"
      # The documented contract this connector is built against (CloudZero's published
      # OpenAPI security scheme plus the majority of its official adaptor source; not
      # observed against a live API) uses the RAW form, so we follow
      # cloudzero-anycost-example. Do not "fix" this to Bearer.
      #
      # The key is stripped: a value pasted with a trailing newline or space would
      # otherwise be sent verbatim and fail as a credential error with no hint why.
      apply: lambda do |connection|
        headers('Authorization' => connection['api_key'].to_s.strip)
      end
    },

    # Strips a trailing slash so every action can use leading-slash relative paths
    # ('/v2/billing/costs'). Absolute URLs still work where CloudZero hands one back
    # as a pagination cursor.
    base_uri: lambda do |connection|
      host = connection['api_host']
      host.present? ? host.to_s.strip.chomp('/') : 'https://api.cloudzero.com'
    end
  },

  # ---------------------------------------------------------------------------
  # TEST
  # ---------------------------------------------------------------------------
  # GET /v2/billing/dimensions is deliberately chosen as the connection test target.
  # It is a cheap metadata lookup, and the documented 60-requests-per-DAY budget is
  # described for /v2/billing/costs only - no source says dimensions shares it (an
  # inference, not a documented guarantee). Testing against the Cost API would let
  # repeated "Connect" clicks silently burn a customer's entire daily cost-query
  # quota, so never point this at /v2/billing/costs.
  test: lambda do |_connection|
    response = get('/v2/billing/dimensions')
               .after_error_response(/.*/) do |code, body, _headers, message|
                 call(:handle_error, code, body, message)
               end

    # Reading the payload is what actually SENDS the request. The SDK's request object is
    # a lazy delegator that only performs the call when something reads from it, so a bare
    # `get(...)` whose result is discarded would let the connection test pass green without
    # ever contacting CloudZero. Read from workato-connector-sdk 1.3.19 and covered by
    # this connector's specs (WebMock stubs, network disabled).
    { 'dimensions' => Array(response['data']).length }
  end,

  # ---------------------------------------------------------------------------
  # CUSTOM ACTION
  # ---------------------------------------------------------------------------
  custom_action: true,

  custom_action_help: {
    learn_more_url: 'https://docs.cloudzero.com/reference/introduction',
    learn_more_text: 'CloudZero API v2 reference',
    body: 'Build a request against any CloudZero API v2 endpoint that this connector ' \
          'does not wrap yet. Enter the path only - the host and the Authorization ' \
          'header from this connection are applied for you (for example ' \
          '<b>/v2/billing/dimensions</b>, <b>/v2/insights</b>, <b>/v2/budgets</b>, or ' \
          '<b>/v1/telemetry/{stream_name}/records</b>).' \
          '<br><br>' \
          'Two things to watch out for:' \
          '<br>&bull; <b>Rate limit.</b> <b>/v2/billing/costs</b> is capped at a hard ' \
          '<b>60 requests per day</b> for the whole organization, with a 30 second ' \
          'timeout per request. That budget is shared with every other recipe using ' \
          'this connection, so do not put a cost query on a fast schedule. CloudZero ' \
          'documents that limit for the cost endpoint only - other endpoints ' \
          '(dimensions, insights, budgets) are not described as sharing it.' \
          '<br>&bull; <b>Filters.</b> On <b>/v2/billing/costs</b> the ' \
          '<code>filters</code> query parameter is a <i>single JSON-encoded object</i>, ' \
          'not bracket parameters - <code>filters={"CloudProvider":["AWS"]}</code>, ' \
          'never <code>filters[CloudProvider]=AWS</code>. Keys are dimension names ' \
          'from /v2/billing/dimensions and values are arrays of strings.'
  },

  # ---------------------------------------------------------------------------
  # ACTIONS
  # ---------------------------------------------------------------------------
  actions: {

    #########################################################################
    # COST ANALYTICS (read)
    #
    # /v2/billing/costs is capped at 60 requests per DAY across the whole
    # account, with a 30 second server timeout and 10,000 records per page.
    # Every request issued here therefore has to count, which is why these two
    # actions are TIER A (see the header comment): nothing is ever retried, and
    # get_all_costs is page-capped.
    #########################################################################

    get_costs: {
      title: 'Get costs',
      subtitle: 'Fetch one page of grouped cost data from CloudZero',
      description: "Get <span class='provider'>costs</span> in <span class='provider'>CloudZero</span>",
      help: {
        body: 'Issues exactly ONE request to GET /v2/billing/costs and returns the raw grouped ' \
              'payload, flattened rows, and the pagination cursor. Pass the returned ' \
              '<b>Next cursor</b> back into the <b>Cursor</b> input to walk pages from the recipe ' \
              'itself. CloudZero allows only 60 cost requests per day, and a cursor stays valid ' \
              'for 24 hours. Results are static as of the time of the first query and sorted by ' \
              'usage date ascending.',
        learn_more_url: 'https://docs.cloudzero.com/reference/costs'
      },

      input_fields: lambda do |_object_definitions|
        [
          { name: 'start_date', label: 'Start date', type: 'date_time', control_type: 'date',
            optional: false, sticky: true,
            hint: 'Required. "YYYY-MM-DD" or ISO8601, e.g. 2023-10-26T14:27:46+00:00.' },
          { name: 'end_date', label: 'End date', type: 'date_time', control_type: 'date',
            optional: true, sticky: true,
            hint: 'Leave blank to let CloudZero use its default end of range.' },
          { name: 'granularity', label: 'Granularity', control_type: 'select',
            pick_list: 'granularities', optional: true, sticky: true,
            toggle_hint: 'Select granularity',
            toggle_field: { name: 'granularity', label: 'Granularity (custom value)',
                            type: 'string', control_type: 'text', optional: true,
                            toggle_hint: 'Use custom value',
                            hint: 'One of: hourly, daily, weekly, monthly, yearly.' } },
          { name: 'group_by', label: 'Group by', type: 'array', of: 'string',
            control_type: 'multiselect', pick_list: 'dimensions', optional: true, sticky: true,
            hint: 'One or more dimension IDs from Get dimensions. Sent as repeatable ' \
                  'group_by params.' },
          { name: 'cost_type', label: 'Cost type', control_type: 'select',
            pick_list: 'cost_types', optional: true, sticky: true,
            toggle_hint: 'Select cost type',
            toggle_field: { name: 'cost_type', label: 'Cost type (custom value)', type: 'string',
                            control_type: 'text', optional: true,
                            toggle_hint: 'Use custom value',
                            hint: 'One of: real_cost, billed_cost, discounted_cost, ' \
                                  'amortized_cost, discounted_amortized_cost, ' \
                                  'invoiced_amortized_cost, on_demand_cost.' } },
          { name: 'filters', label: 'Filters', type: 'object', control_type: 'key_value',
            optional: true,
            hint: 'Map of dimension name to a LIST of values, e.g. ' \
                  '{"CloudProvider":["AWS"],"Service":["AmazonS3"]}. Sent to CloudZero as a ' \
                  'single JSON-encoded <b>filters</b> query parameter. A single string value is ' \
                  'accepted and wrapped in a list for you.' },
          { name: 'cursor', label: 'Cursor', type: 'string', control_type: 'text', optional: true,
            hint: 'Pagination cursor from a previous call (Next cursor). CloudZero returns it as ' \
                  'a full URL; paste it through unchanged. Valid for 24 hours. Leave blank for ' \
                  'the first page.' }
        ]
      end,

      execute: lambda do |_connection, input, _eis, _eos, _continue|
        params   = call(:build_cost_params, input)
        response = call(:fetch_cost_page, params, input['cursor'])
        rows     = call(:flatten_cost_rows, response, params)

        {
          'rows' => rows,
          'row_count' => rows.length,
          'data' => Array(response['data']),
          'group_count' => Array(response['data']).length,
          'next_cursor' => response.dig('pagination', 'next').presence,
          'previous_cursor' => response.dig('pagination', 'previous').presence,
          'total' => response.dig('pagination', 'total'),
          'has_more' => response.dig('pagination', 'next').present?
        }
      end,

      output_fields: lambda do |object_definitions|
        [
          { name: 'rows', label: 'Rows', type: 'array', of: 'object',
            properties: object_definitions['cost_row'] },
          { name: 'row_count', type: 'integer' },
          { name: 'data', label: 'Raw grouped data', type: 'array', of: 'object', properties: [
            { name: 'group', type: 'object' },
            { name: 'cost', type: 'array', of: 'object', properties: [
              { name: 'timestamp', type: 'string' },
              { name: 'value', type: 'number' }
            ] }
          ] },
          { name: 'group_count', type: 'integer' },
          { name: 'next_cursor', type: 'string',
            hint: 'Feed straight back into Cursor to fetch the next page.' },
          { name: 'previous_cursor', type: 'string' },
          { name: 'total', type: 'integer' },
          { name: 'has_more', type: 'boolean' }
        ]
      end,

      sample_output: lambda do |_connection, _input|
        {
          'rows' => [
            { 'CloudProvider' => 'AWS',
              'group' => { 'CloudProvider' => 'AWS' },
              'group_json' => '{"CloudProvider":"AWS"}',
              'cost_type' => 'real_cost',
              'granularity' => 'daily',
              'timestamp' => '2024-09-16T00:00:00Z',
              'value' => 1234.56 }
          ],
          'row_count' => 1,
          'data' => [
            { 'group' => { 'CloudProvider' => 'AWS' },
              'cost' => [{ 'timestamp' => '2024-09-16T00:00:00Z', 'value' => 1234.56 }] }
          ],
          'group_count' => 1,
          'next_cursor' => 'https://api.cloudzero.com/v2/billing/costs?cursor=Y3Vyc29yOnBhZ2UtMg',
          'previous_cursor' => nil,
          'total' => 24_512,
          'has_more' => true
        }
      end

      # TIER A: no retry_on_* here on purpose. A 429 from /v2/billing/costs is the
      # 60-per-DAY quota, so a retry cannot succeed and each attempt spends more of
      # it; a 400 from a bad date/granularity combination must fail fast for the same
      # reason. The catch-all matcher in fetch_cost_page would pre-empt the retry
      # layer anyway - see the header comment.
    },

    get_all_costs: {
      title: 'Get all costs',
      subtitle: 'Follow CloudZero pagination cursors and aggregate every page',
      description: "Get <span class='provider'>all costs</span> in <span class='provider'>CloudZero</span>",
      help: {
        body: 'Walks the pagination cursors and returns the rows of every page it fetched. ' \
              'Each page is one request against the hard 60-request-per-day cost quota, so ' \
              '<b>Max pages</b> (default 5) is a deliberate circuit breaker - raise it only when ' \
              'you know the pull is worth the quota. Long pulls checkpoint and re-invoke ' \
              'themselves, so they survive the platform per-invocation time limit; each page is ' \
              'fetched exactly once across re-invocations. Because the platform allows only a ' \
              'limited number of re-invocations, <b>one run can fetch at most 18 pages</b> ' \
              '(3 pages per invocation across 6 invocations) and a higher Max pages is clamped ' \
              'to 18. If the cap is hit before the data runs ' \
              'out, <b>Truncated</b> is true and <b>Next cursor</b> holds the cursor to resume ' \
              'from (valid 24 hours) - run the action again with that cursor to continue.<br><br>' \
              'The job payload grows with <b>Max pages</b>: each page holds up to 10,000 records ' \
              'and fans out to one row per group per timestamp, so a large pull returns a large ' \
              'result. Prefer a coarser granularity over a bigger page budget.',
        learn_more_url: 'https://docs.cloudzero.com/reference/costs'
      },

      input_fields: lambda do |_object_definitions|
        # Same derived ceiling the execute lambda enforces, so the UI never advertises a
        # page count the action cannot actually reach. See methods.cost_page_budget.
        page_cap = call(:cost_page_budget)['max_pages']

        [
          { name: 'start_date', label: 'Start date', type: 'date_time', control_type: 'date',
            optional: false, sticky: true,
            hint: 'Required. "YYYY-MM-DD" or ISO8601, e.g. 2023-10-26T14:27:46+00:00.' },
          { name: 'end_date', label: 'End date', type: 'date_time', control_type: 'date',
            optional: true, sticky: true },
          { name: 'granularity', label: 'Granularity', control_type: 'select',
            pick_list: 'granularities', optional: true, sticky: true,
            toggle_hint: 'Select granularity',
            toggle_field: { name: 'granularity', label: 'Granularity (custom value)',
                            type: 'string', control_type: 'text', optional: true,
                            toggle_hint: 'Use custom value',
                            hint: 'One of: hourly, daily, weekly, monthly, yearly.' } },
          { name: 'group_by', label: 'Group by', type: 'array', of: 'string',
            control_type: 'multiselect', pick_list: 'dimensions', optional: true, sticky: true,
            hint: 'One or more dimension IDs from Get dimensions. Sent as repeatable ' \
                  'group_by params.' },
          { name: 'cost_type', label: 'Cost type', control_type: 'select',
            pick_list: 'cost_types', optional: true, sticky: true,
            toggle_hint: 'Select cost type',
            toggle_field: { name: 'cost_type', label: 'Cost type (custom value)', type: 'string',
                            control_type: 'text', optional: true,
                            toggle_hint: 'Use custom value',
                            hint: 'One of: real_cost, billed_cost, discounted_cost, ' \
                                  'amortized_cost, discounted_amortized_cost, ' \
                                  'invoiced_amortized_cost, on_demand_cost.' } },
          { name: 'filters', label: 'Filters', type: 'object', control_type: 'key_value',
            optional: true,
            hint: 'Map of dimension name to a LIST of values, e.g. ' \
                  '{"CloudProvider":["AWS"],"Service":["AmazonS3"]}. Sent as a single ' \
                  'JSON-encoded <b>filters</b> query parameter.' },
          { name: 'max_pages', label: "Max pages (up to #{page_cap})", type: 'integer',
            control_type: 'integer', optional: true, default: 5, sticky: true,
            hint: 'Safety cap on how many pages (= how many API requests) this action may ' \
                  'issue. CloudZero enforces a HARD limit of 60 cost requests per DAY for the ' \
                  'whole account, so an unbounded loop can exhaust a full day of quota in one ' \
                  "job. Default 5. Values above #{page_cap} are clamped to #{page_cap}, which " \
                  'is the most pages one run can fetch before the platform stops re-invoking ' \
                  'it. Each page holds up to 10,000 records. If the data outlasts the cap, ' \
                  '<b>Truncated</b> comes back true with a <b>Next cursor</b> to resume from.' },
          { name: 'cursor', label: 'Start from cursor', type: 'string', control_type: 'text',
            optional: true,
            hint: 'Optional: resume a truncated pull from a previously returned Next cursor.' }
        ]
      end,

      execute: lambda do |_connection, input, _eis, _eos, continue|
        continue ||= {}

        # Yield back to the platform every few pages so a large pull is never killed by the
        # per-invocation time limit (each page can take up to the API's 30s timeout). The
        # number of yields is finite, so the two numbers together decide how many pages a
        # single run can actually reach - see methods.cost_page_budget for the arithmetic.
        budget = call(:cost_page_budget)
        pages_per_invocation = budget['pages_per_invocation']
        reachable_pages = budget['max_pages']

        max_pages = (input['max_pages'] || 5).to_i
        max_pages = 5 if max_pages < 1
        # Clamp to the REACHABLE ceiling, not to the daily quota. Allowing more would let a
        # run spend 20+ of the 60/day cost quota and then die with "Max number of reinvokes
        # ... reached", returning nothing at all - the worst of both outcomes. Stopping at
        # the cap instead returns every page fetched so far with truncated = true.
        max_pages = reachable_pages if max_pages > reachable_pages

        state = {
          'rows' => Array(continue['rows']),
          'cursor' => continue['cursor'].presence || input['cursor'].presence,
          'pages_fetched' => (continue['pages_fetched'] || 0).to_i,
          'group_count' => (continue['group_count'] || 0).to_i,
          'total' => continue['total'],
          'started' => continue['started'].presence || now.utc.iso8601
        }

        params = call(:build_cost_params, input)
        pages_this_invocation = 0

        loop do
          break if state['pages_fetched'] >= max_pages
          # Nothing left to ask for: a cursor of nil after the first page means the end of data.
          break if state['pages_fetched'].positive? && state['cursor'].blank?

          response = call(:fetch_cost_page, params, state['cursor'])

          state['rows'] += call(:flatten_cost_rows, response, params)
          state['group_count'] += Array(response['data']).length
          state['pages_fetched'] += 1
          pages_this_invocation += 1

          page_total = response.dig('pagination', 'total')
          state['total'] = page_total unless page_total.nil?
          state['cursor'] = response.dig('pagination', 'next').presence

          # Persist progress so a re-invocation never re-fetches a page (and never re-spends
          # quota) for work already done.
          checkpoint!(continue: state)

          break if state['cursor'].blank?
          break if pages_this_invocation >= pages_per_invocation
        end

        # Because max_pages can never exceed `reachable_pages`, this re-invocation can never
        # be the one that overruns the platform's reinvoke ceiling: the pages_fetched test
        # falls false first. So the run always lands here with a real result, and
        # `truncated` (cursor still present after the cap) is what tells a caller
        # "valid but incomplete - resume from next_cursor" rather than "complete".
        if state['cursor'].present? && state['pages_fetched'] < max_pages
          reinvoke_after(seconds: 5, continue: state)
        else
          {
            'rows' => state['rows'],
            'row_count' => state['rows'].length,
            'group_count' => state['group_count'],
            'pages_fetched' => state['pages_fetched'],
            'total' => state['total'],
            'next_cursor' => state['cursor'],
            'truncated' => state['cursor'].present?,
            'max_pages' => max_pages
          }
        end
      end,

      output_fields: lambda do |object_definitions|
        [
          { name: 'rows', label: 'Rows', type: 'array', of: 'object',
            properties: object_definitions['cost_row'] },
          { name: 'row_count', type: 'integer' },
          { name: 'group_count', type: 'integer' },
          { name: 'pages_fetched', type: 'integer',
            hint: 'Number of API requests spent against the 60/day cost quota.' },
          { name: 'total', type: 'integer' },
          { name: 'next_cursor', type: 'string',
            hint: 'Present only when the pull stopped at Max pages. Valid 24 hours - feed ' \
                  'it back into <b>Start from cursor</b> to continue.' },
          { name: 'truncated', type: 'boolean',
            hint: 'True when Max pages stopped the pull before CloudZero ran out of data. ' \
                  'The rows returned are valid, just incomplete; false means the pull ' \
                  'reached the end of the data.' },
          { name: 'max_pages', type: 'integer',
            hint: 'The cap actually applied after clamping (never more than 18, the most ' \
                  'pages one run can fetch).' }
        ]
      end,

      sample_output: lambda do |_connection, _input|
        {
          'rows' => [
            { 'CloudProvider' => 'AWS', 'Service' => 'AmazonS3',
              'group' => { 'CloudProvider' => 'AWS', 'Service' => 'AmazonS3' },
              'group_json' => '{"CloudProvider":"AWS","Service":"AmazonS3"}',
              'cost_type' => 'real_cost', 'granularity' => 'daily',
              'timestamp' => '2024-09-16T00:00:00Z',
              'value' => 1234.56 },
            { 'CloudProvider' => 'AWS', 'Service' => 'AmazonS3',
              'group' => { 'CloudProvider' => 'AWS', 'Service' => 'AmazonS3' },
              'group_json' => '{"CloudProvider":"AWS","Service":"AmazonS3"}',
              'cost_type' => 'real_cost', 'granularity' => 'daily',
              'timestamp' => '2024-09-17T00:00:00Z',
              'value' => 1301.02 }
          ],
          'row_count' => 2,
          'group_count' => 1,
          'pages_fetched' => 2,
          'total' => 24_512,
          'next_cursor' => nil,
          'truncated' => false,
          'max_pages' => 5
        }
      end

      # TIER A: see get_costs. Every page spends quota, so nothing is replayed.
    },

    list_dimensions: {
      title: 'Get dimensions',
      subtitle: 'List the cost dimensions available for grouping and filtering',
      description: "Get <span class='provider'>dimensions</span> in <span class='provider'>CloudZero</span>",
      help: {
        body: 'Returns the dimensions that are valid in <b>Group by</b> and in the ' \
              '<b>filters</b> map. Use the <b>ID</b> of a dimension as the group_by value - that ' \
              'is also the key CloudZero uses in the <code>group</code> hash of a cost response. ' \
              'This endpoint is cheap, and the 60-request-per-day limit is documented for ' \
              '<b>/v2/billing/costs</b> only - nothing says dimensions shares that budget.',
        learn_more_url: 'https://docs.cloudzero.com/reference/dimensions'
      },

      input_fields: lambda do |_object_definitions|
        []
      end,

      execute: lambda do |_connection, _input, _eis, _eos, _continue|
        response = get('/v2/billing/dimensions')
                   .after_error_response(*call(:client_error_codes)) do |code, body, _headers, message|
                     call(:handle_error, code, body, message)
                   end

        dimensions = Array(response['data']).map { |dimension| call(:decorate_record, dimension) }

        {
          'dimensions' => dimensions,
          'count' => dimensions.length,
          'ids' => dimensions.map { |dimension| dimension['id'] }.compact,
          'names' => dimensions.map { |dimension| dimension['name'] }.compact
        }
      end,

      output_fields: lambda do |object_definitions|
        [
          { name: 'dimensions', label: 'Dimensions', type: 'array', of: 'object',
            properties: object_definitions['dimension'] },
          { name: 'count', type: 'integer' },
          { name: 'ids', label: 'Dimension IDs', type: 'array', of: 'string',
            hint: 'The values to use for group_by and as filters keys.' },
          { name: 'names', label: 'Dimension names', type: 'array', of: 'string',
            hint: 'Human-readable labels. Not necessarily the group_by value.' }
        ]
      end,

      sample_output: lambda do |_connection, _input|
        {
          'dimensions' => [
            { 'id' => 'CloudProvider', 'name' => 'Cloud Provider', 'type' => 'dimension',
              'raw_json' => '{"id":"CloudProvider","name":"Cloud Provider","type":"dimension"}' },
            { 'id' => 'Service', 'name' => 'Service', 'type' => 'dimension',
              'raw_json' => '{"id":"Service","name":"Service","type":"dimension"}' }
          ],
          'count' => 2,
          'ids' => %w[CloudProvider Service],
          'names' => ['Cloud Provider', 'Service']
        }
      end,

      # TIER B: cheap, idempotent, and not documented as being on the 60/day cost budget,
      # so a 429 here is most likely a short-term throttle worth retrying. Client errors
      # fail fast with a curated message instead.
      retry_on_response: [429, 500, 502, 503, 504],
      retry_on_request: ['GET'],
      max_retries: 3
    },

    #########################################################################
    # INSIGHTS AND BUDGETS (read-only)
    #
    # Deliberately read-only: this connector will not create, mutate or
    # dismiss an insight or a budget. Neither endpoint is documented as being on
    # the 60/day cost budget, so both are TIER B.
    #########################################################################

    list_insights: {
      title: 'List insights',
      subtitle: 'Fetch a page of CloudZero insights',
      description: "List <span class='provider'>insights</span> in <span class='provider'>CloudZero</span>",
      help: {
        body: 'Returns one page of insights from <b>GET /v2/insights</b>. Paging is ' \
              'page / page_size based. The 60-requests-per-day limit is documented for ' \
              '<b>/v2/billing/costs</b> only - this endpoint is not described as sharing ' \
              'that budget.'
      },

      input_fields: lambda do |_object_definitions|
        [
          { name: 'page', label: 'Page', type: 'integer', control_type: 'integer',
            optional: true, hint: 'Page number to fetch. Defaults to the API default.' },
          { name: 'page_size', label: 'Page size', type: 'integer', control_type: 'integer',
            optional: true, hint: 'Records per page. Defaults to the API default.' }
        ]
      end,

      execute: lambda do |_connection, input, _eis, _eos, _continue|
        params = {}
        params['page'] = input['page'] if input['page'].present?
        params['page_size'] = input['page_size'] if input['page_size'].present?

        response = get('/v2/insights')
                   .params(params)
                   .after_error_response(*call(:client_error_codes)) do |code, body, _headers, message|
                     call(:handle_error, code, body, message)
                   end

        {
          'insights' => Array(response['data']).map { |record| call(:decorate_record, record) },
          'pagination' => response['pagination'] || {}
        }
      end,

      output_fields: lambda do |object_definitions|
        [
          { name: 'insights', label: 'Insights', type: 'array', of: 'object',
            optional: true, properties: object_definitions['insight'] },
          { name: 'pagination', label: 'Pagination', type: 'object', optional: true,
            properties: object_definitions['pagination'] }
        ]
      end,

      sample_output: lambda do |_connection, _input|
        {
          'insights' => [
            { 'id' => 'b6f4a1d2-9c3e-4f10-8a5b-1e2d3c4b5a60',
              'name' => 'Rightsize idle RDS instances',
              'status' => 'new',
              'priority' => 'high',
              'estimated_monthly_savings' => 4820.75,
              'created_at' => '2024-09-10T18:22:11Z',
              'updated_at' => '2024-09-14T09:05:02Z' }
          ],
          'pagination' => { 'next' => nil, 'previous' => nil, 'total' => 3 }
        }
      end,

      retry_on_response: [429, 500, 502, 503, 504],
      retry_on_request: ['GET'],
      max_retries: 3
    },

    get_insight: {
      title: 'Get insight',
      subtitle: 'Fetch a single CloudZero insight by ID',
      description: "Get <span class='provider'>insight</span> in <span class='provider'>CloudZero</span>",
      help: {
        body: 'Fetches one insight from <b>GET /v2/insights/{insight_id}</b>.'
      },

      input_fields: lambda do |_object_definitions|
        [
          { name: 'insight_id', label: 'Insight ID', type: 'string', control_type: 'text',
            optional: false, hint: 'CloudZero identifier of the insight to fetch.' }
        ]
      end,

      execute: lambda do |_connection, input, _eis, _eos, _continue|
        insight_id = call(:path_segment, input['insight_id'], 'Insight ID')

        response = get("/v2/insights/#{insight_id}")
                   .after_error_response(*call(:client_error_codes)) do |code, body, _headers, message|
                     call(:handle_error, code, body, message)
                   end

        call(:decorate_record, call(:unwrap_single_record, response))
      end,

      output_fields: lambda do |object_definitions|
        object_definitions['insight']
      end,

      sample_output: lambda do |_connection, _input|
        {
          'id' => 'b6f4a1d2-9c3e-4f10-8a5b-1e2d3c4b5a60',
          'name' => 'Rightsize idle RDS instances',
          'description' => 'Three db.r6g.2xlarge instances averaged under 5% CPU for 30 days.',
          'status' => 'new',
          'priority' => 'high',
          'estimated_monthly_savings' => 4820.75,
          'created_at' => '2024-09-10T18:22:11Z',
          'updated_at' => '2024-09-14T09:05:02Z'
        }
      end,

      retry_on_response: [429, 500, 502, 503, 504],
      retry_on_request: ['GET'],
      max_retries: 3
    },

    list_budgets: {
      title: 'List budgets',
      subtitle: 'Fetch a page of CloudZero budgets',
      description: "List <span class='provider'>budgets</span> in <span class='provider'>CloudZero</span>",
      help: {
        body: 'Returns one page of budgets from <b>GET /v2/budgets</b>. Paging is ' \
              'page / page_size based.'
      },

      input_fields: lambda do |_object_definitions|
        [
          { name: 'page', label: 'Page', type: 'integer', control_type: 'integer',
            optional: true, hint: 'Page number to fetch. Defaults to the API default.' },
          { name: 'page_size', label: 'Page size', type: 'integer', control_type: 'integer',
            optional: true, hint: 'Records per page. Defaults to the API default.' }
        ]
      end,

      execute: lambda do |_connection, input, _eis, _eos, _continue|
        params = {}
        params['page'] = input['page'] if input['page'].present?
        params['page_size'] = input['page_size'] if input['page_size'].present?

        response = get('/v2/budgets')
                   .params(params)
                   .after_error_response(*call(:client_error_codes)) do |code, body, _headers, message|
                     call(:handle_error, code, body, message)
                   end

        {
          'budgets' => Array(response['data']).map { |record| call(:decorate_record, record) },
          'pagination' => response['pagination'] || {}
        }
      end,

      output_fields: lambda do |object_definitions|
        [
          { name: 'budgets', label: 'Budgets', type: 'array', of: 'object',
            optional: true, properties: object_definitions['budget'] },
          { name: 'pagination', label: 'Pagination', type: 'object', optional: true,
            properties: object_definitions['pagination'] }
        ]
      end,

      sample_output: lambda do |_connection, _input|
        {
          'budgets' => [
            { 'id' => '2f9c8b7a-6d5e-4c3b-9a81-70f6e5d4c3b2',
              'name' => 'Platform engineering - monthly',
              'granularity' => 'monthly',
              'amount' => 50_000,
              'currency' => 'USD',
              'actual_spend' => 47_310.22,
              'forecasted_spend' => 51_880.9,
              'start_date' => '2024-09-01',
              'end_date' => '2024-09-30',
              'created_at' => '2024-01-15T10:00:00Z',
              'updated_at' => '2024-09-15T04:12:07Z' }
          ],
          'pagination' => { 'next' => nil, 'previous' => nil, 'total' => 3 }
        }
      end,

      retry_on_response: [429, 500, 502, 503, 504],
      retry_on_request: ['GET'],
      max_retries: 3
    },

    get_budget: {
      title: 'Get budget',
      subtitle: 'Fetch a single CloudZero budget by ID',
      description: "Get <span class='provider'>budget</span> in <span class='provider'>CloudZero</span>",
      help: {
        body: 'Fetches one budget from <b>GET /v2/budgets/{budget_id}</b>.'
      },

      input_fields: lambda do |_object_definitions|
        [
          { name: 'budget_id', label: 'Budget ID', type: 'string', control_type: 'text',
            optional: false, hint: 'CloudZero identifier of the budget to fetch.' }
        ]
      end,

      execute: lambda do |_connection, input, _eis, _eos, _continue|
        budget_id = call(:path_segment, input['budget_id'], 'Budget ID')

        response = get("/v2/budgets/#{budget_id}")
                   .after_error_response(*call(:client_error_codes)) do |code, body, _headers, message|
                     call(:handle_error, code, body, message)
                   end

        call(:decorate_record, call(:unwrap_single_record, response))
      end,

      output_fields: lambda do |object_definitions|
        object_definitions['budget']
      end,

      sample_output: lambda do |_connection, _input|
        {
          'id' => '2f9c8b7a-6d5e-4c3b-9a81-70f6e5d4c3b2',
          'name' => 'Platform engineering - monthly',
          'granularity' => 'monthly',
          'amount' => 50_000,
          'currency' => 'USD',
          'actual_spend' => 47_310.22,
          'forecasted_spend' => 51_880.9,
          'start_date' => '2024-09-01',
          'end_date' => '2024-09-30',
          'created_at' => '2024-01-15T10:00:00Z',
          'updated_at' => '2024-09-15T04:12:07Z'
        }
      end,

      retry_on_response: [429, 500, 502, 503, 504],
      retry_on_request: ['GET'],
      max_retries: 3
    },

    #########################################################################
    # ANYCOST INGESTION (write)
    #
    # TIER A. A billing drop is destructive in one mode and additive in the
    # other, and CloudZero exposes no idempotency key, so a replay either wipes
    # a month twice or double-counts it. Nothing here is ever retried.
    #########################################################################

    send_anycost_billing_drop: {
      title: 'Send AnyCost billing drop',
      subtitle: 'Push CBF rows into a CloudZero AnyCost Stream connection',
      description: "Send an <span class='provider'>AnyCost billing drop</span> to " \
                   "<span class='provider'>CloudZero</span>",
      help: {
        body: '<b>This action appends to - or overwrites - a whole month of cost data.</b> ' \
              'The default <b>operation = sum</b> adds the rows in this job on top of what ' \
              'CloudZero already holds for the month, so re-running the same job ' \
              'double-counts. Choosing <b>operation = replace_hourly</b> instead makes ' \
              'CloudZero discard every row it currently holds for that month and keep only ' \
              'the rows in this job. There is no undo and no dry-run mode - point this at a ' \
              'throwaway AnyCost connection first and keep it there until you have watched ' \
              'the recipe do exactly what you expect.<br><br>' \
              'CBF column keys are slash-namespaced (<code>cost/cost</code>, ' \
              '<code>time/usage_start</code>, ...) and every value is sent as a string. ' \
              'The six columns that appear in CloudZero\'s published CBF documentation are ' \
              'named inputs; any additional CBF column you map is passed through verbatim.',
        learn_more_text: 'AnyCost Stream is a beta, rep-gated CloudZero feature - ' \
                         'your connection must be enabled for it first.'
      },

      input_fields: lambda do |object_definitions|
        [
          {
            name: 'connection_id',
            label: 'AnyCost connection ID',
            optional: false,
            hint: 'The CloudZero AnyCost Stream connection to write into. ' \
                  'Found on the connection in the CloudZero UI.'
          },
          {
            name: 'month',
            label: 'Billing month',
            optional: false,
            hint: 'Month this drop covers, formatted <b>YYYY-MM</b> (for example ' \
                  '<code>2024-09</code>). Not a date - <code>2024-09-01</code> is ' \
                  'rejected. Every row in <b>CBF rows</b> must fall inside this month.'
          },
          {
            name: 'operation',
            label: 'Operation',
            control_type: 'select',
            pick_list: 'anycost_operations',
            # `sum` is the default ON PURPOSE. A destructive default is a footgun: a
            # recipe author who never touches this field, or who passes a blank value
            # from a datapill, would otherwise delete every row CloudZero holds for the
            # month. Additive is recoverable-ish (you can see the double-count and fix
            # it); a wiped month of cost history is not. replace_hourly is opt-in.
            default: 'sum',
            optional: false,
            sticky: true,
            # The blunt hint. Recipe authors must not learn this by destroying
            # a month of their own cost history.
            hint: '<b>READ THIS BEFORE YOU RUN THE RECIPE.</b><br>' \
                  '<b>sum</b> (the default, and what a blank value falls back to) ' \
                  '<b>APPENDS</b> the rows in this job to what is already stored. Safe ' \
                  'for incremental loads, but re-sending the same rows double-counts ' \
                  'them.<br>' \
                  '<b>replace_hourly is opt-in and DELETES everything CloudZero already ' \
                  'has for this month</b>, replacing it with the rows in this job. Send ' \
                  '10 rows and the month now contains exactly those 10 rows - the rest of ' \
                  "that month's cost history is gone. Choose it only when this job " \
                  'carries the complete month.<br>' \
                  'Neither operation can be undone and there is no dry run.'
          },
          {
            # Named `data` to match the request body key and the committed fixture at
            # fixtures/actions/send_anycost_billing_drop/input.json.
            name: 'data',
            label: 'CBF rows',
            type: 'array',
            of: 'object',
            optional: false,
            # extends_schema lets a recipe author add CBF columns beyond the six
            # documented ones at design time; normalize_cbf_row passes any extra
            # slash-namespaced key through verbatim, so dynamically built rows
            # work too.
            extends_schema: true,
            properties: object_definitions['cbf_row'],
            hint: 'One entry per Common Bill Format line item. Cost values are coerced ' \
                  'to strings for you; keys keep their slash namespace exactly as given.'
          }
        ]
      end,

      execute: lambda do |_connection, input, _eis, _eos, _continue|
        connection_id = call(:path_segment, input['connection_id'], 'AnyCost connection ID')

        month = input['month'].to_s.strip
        unless month =~ /\A\d{4}-(0[1-9]|1[0-2])\z/
          error("Billing month must be formatted 'YYYY-MM' (for example '2024-09'); " \
                "got '#{month}'.")
        end

        # Blank falls back to the ADDITIVE mode, matching the field default. Defaulting a
        # blank to replace_hourly would let an unset field (or an empty datapill) silently
        # delete a month of the customer's cost history - destructive-by-default is a
        # footgun, so the destructive mode must always be an explicit choice.
        operation = input['operation'].presence || 'sum'
        unless %w[replace_hourly sum].include?(operation)
          error("Unsupported operation '#{operation}'. Use 'sum' (appends; the default) " \
                "or 'replace_hourly' (replaces every existing row for #{month}).")
        end

        rows = Array.wrap(input['data']).map { |row| call(:normalize_cbf_row, row) }
        if rows.blank?
          error("CBF rows is empty, so there is nothing to send. In particular, an empty " \
                "'replace_hourly' drop would wipe all existing cost data for #{month}, so " \
                'this action refuses to send it.')
        end

        payload = {
          'month' => month,
          'operation' => operation,
          'data' => rows
        }

        result = post("/v2/connections/billing/anycost/#{connection_id}/billing_drops")
                 .payload(payload)
                 .after_error_response(/.*/) do |code, body, _headers, message|
                   call(:handle_error, code, body, message)
                 end
                 .after_response do |code, body, _headers|
                   { 'http_status' => code, 'response' => body.is_a?(Hash) ? body : {} }
                 end

        {
          'connection_id' => connection_id,
          'month' => month,
          'operation' => operation,
          'rows_sent' => rows.length,
          'replaced_existing_data' => operation == 'replace_hourly'
        }.merge(call(:force_write_result, result))
      end,

      output_fields: lambda do |_object_definitions|
        [
          { name: 'connection_id', label: 'AnyCost connection ID' },
          { name: 'month', label: 'Billing month' },
          { name: 'operation' },
          { name: 'rows_sent', type: 'integer' },
          {
            name: 'replaced_existing_data',
            type: 'boolean',
            hint: 'True when this job overwrote the month rather than appending to it.'
          },
          { name: 'http_status', type: 'integer' },
          { name: 'response', type: 'object',
            hint: 'CloudZero\'s response body, passed through unchanged. These properties ' \
                  'are modelled from the published documentation, not from an observed ' \
                  'response, so treat <b>HTTP status</b> as the reliable signal.',
            properties: [
              { name: 'month' },
              { name: 'operation' },
              { name: 'record_count', type: 'integer' },
              { name: 'status' },
              { name: 'message' }
            ] }
        ]
      end,

      # The sample deliberately shows the SAFE additive mode. A sample is the
      # first thing a recipe author reads, and showcasing replace_hourly here
      # would advertise the destructive path as the normal one.
      sample_output: lambda do |_connection, _input|
        {
          'connection_id' => 'cz-anycost-1234',
          'month' => '2024-09',
          'operation' => 'sum',
          'rows_sent' => 2,
          'replaced_existing_data' => false,
          'http_status' => 201,
          'response' => { 'month' => '2024-09', 'operation' => 'sum',
                          'record_count' => 2, 'status' => 'accepted' }
        }
      end

      # TIER A: no retry_on_*. A replayed billing drop either wipes a month twice or
      # double-counts it (`sum`), and there is no idempotency key to deduplicate with.
    },

    #########################################################################
    # TELEMETRY (write)
    #
    # Unit-metric and allocation telemetry: the denominator side of unit
    # economics. POSTs are TIER A (appends are non-idempotent); the two genuine
    # DELETEs are TIER B, because "delete X" converges on the same terminal
    # state however many times it runs.
    #
    # NOTE: the request BODY envelope is NOT documented - only the endpoint paths
    # are. All four calls send { "records": [ ... ] }, which is this connector's
    # inference, and the response shape is likewise unknown (which is why every
    # response is passed through as an untyped `response` object). If CloudZero
    # turns out to want a different envelope, the change is confined to the
    # .payload('records' => records) lines below.
    #########################################################################

    send_unit_metric_telemetry: {
      title: 'Send unit metric telemetry',
      subtitle: 'Push unit-metric telemetry records into a CloudZero stream',
      description: "Send <span class='provider'>unit metric telemetry</span> to " \
                   "<span class='provider'>CloudZero</span>",
      help: 'Appends telemetry records to the named stream. Records are additive: ' \
            're-running this job with the same records sends them again. The stream is ' \
            'created on first write if it does not exist yet.<br><br>' \
            '<b>Inferred, not documented:</b> CloudZero documents the endpoint path but ' \
            'not its request envelope or its response body. This action sends ' \
            '<code>{"records": [ ... ]}</code> and hands back whatever CloudZero returns ' \
            'under <b>Response</b> untouched, so treat <b>HTTP status</b> - not any ' \
            'accepted/record count - as the signal that the write landed.',

      input_fields: lambda do |object_definitions|
        [
          {
            name: 'stream_name',
            label: 'Stream name',
            optional: false,
            hint: 'Telemetry stream to write into, e.g. <code>active-users</code>. ' \
                  'Created on first write.'
          },
          {
            name: 'records',
            label: 'Telemetry records',
            type: 'array',
            of: 'object',
            optional: false,
            extends_schema: true,
            properties: object_definitions['telemetry_record'],
            hint: 'One entry per telemetry data point.'
          }
        ]
      end,

      execute: lambda do |_connection, input, _eis, _eos, _continue|
        stream_name = call(:path_segment, input['stream_name'], 'Stream name')
        records = Array.wrap(input['records']).map { |record| call(:normalize_telemetry_record, record) }
        error('Telemetry records is empty - nothing to send.') if records.blank?

        result = post("/v1/telemetry/#{stream_name}/records")
                 .payload('records' => records)
                 .after_error_response(/.*/) do |code, body, _headers, message|
                   call(:handle_error, code, body, message)
                 end
                 .after_response do |code, body, _headers|
                   { 'http_status' => code, 'response' => body.is_a?(Hash) ? body : {} }
                 end

        {
          'stream_name' => stream_name,
          'records_sent' => records.length
        }.merge(call(:force_write_result, result))
      end,

      output_fields: lambda do |_object_definitions|
        [
          { name: 'stream_name' },
          { name: 'records_sent', type: 'integer',
            hint: 'How many records this job SENT. CloudZero does not document an ' \
                  'accepted-count in the response, so this is not a confirmation count.' },
          { name: 'http_status', type: 'integer' },
          { name: 'response', type: 'object', properties: [{ name: 'message' }],
            hint: 'Whatever CloudZero returned, passed through unchanged. The response ' \
                  'shape is not documented, so the sample is illustrative only.' }
        ]
      end,

      sample_output: lambda do |_connection, _input|
        {
          'stream_name' => 'active-users',
          'records_sent' => 24,
          'http_status' => 200,
          'response' => { 'message' => 'Records accepted' }
        }
      end

      # TIER A: telemetry POSTs append. A replay double-counts the unit metric, which
      # silently skews every unit-cost calculation built on the stream.
    },

    delete_unit_metric_telemetry: {
      title: 'Delete unit metric telemetry records',
      subtitle: 'Remove telemetry records from a CloudZero stream',
      description: "Delete <span class='provider'>unit metric telemetry</span> records " \
                   "from <span class='provider'>CloudZero</span>",
      help: 'Deletes the supplied records from the stream. The stream itself survives - ' \
            'use <b>Delete telemetry stream</b> to remove the stream as well.<br><br>' \
            '<b>Inferred, not documented:</b> CloudZero documents the endpoint path but ' \
            'not its request envelope or its response body. This action sends ' \
            '<code>{"records": [ ... ]}</code> and passes the response through as-is, so ' \
            'no deleted-count is available - judge the outcome by <b>HTTP status</b>.',

      input_fields: lambda do |object_definitions|
        [
          {
            name: 'stream_name',
            label: 'Stream name',
            optional: false,
            hint: 'Telemetry stream to delete records from.'
          },
          {
            name: 'records',
            label: 'Telemetry records to delete',
            type: 'array',
            of: 'object',
            optional: false,
            extends_schema: true,
            properties: object_definitions['telemetry_record'],
            hint: 'Identify the records to remove using the same shape you sent them in.'
          }
        ]
      end,

      execute: lambda do |_connection, input, _eis, _eos, _continue|
        stream_name = call(:path_segment, input['stream_name'], 'Stream name')
        records = Array.wrap(input['records']).map { |record| call(:normalize_telemetry_record, record) }
        if records.blank?
          error('Telemetry records to delete is empty - refusing to send an ' \
                'unqualified delete.')
        end

        result = delete("/v1/telemetry/#{stream_name}/records")
                 .payload('records' => records)
                 .after_error_response(*call(:client_error_codes)) do |code, body, _headers, message|
                   call(:handle_error, code, body, message)
                 end
                 .after_response do |code, body, _headers|
                   { 'http_status' => code, 'response' => body.is_a?(Hash) ? body : {} }
                 end

        {
          'stream_name' => stream_name,
          'records_submitted' => records.length
        }.merge(call(:force_write_result, result))
      end,

      output_fields: lambda do |_object_definitions|
        [
          { name: 'stream_name' },
          { name: 'records_submitted', type: 'integer',
            hint: 'How many records this job SUBMITTED for deletion. CloudZero does not ' \
                  'document a deleted-count in the response, so this is not a ' \
                  'confirmation count.' },
          { name: 'http_status', type: 'integer' },
          { name: 'response', type: 'object', properties: [{ name: 'message' }],
            hint: 'Whatever CloudZero returned, passed through unchanged. The response ' \
                  'shape is not documented, so the sample is illustrative only.' }
        ]
      end,

      sample_output: lambda do |_connection, _input|
        {
          'stream_name' => 'active-users',
          'records_submitted' => 3,
          'http_status' => 200,
          'response' => { 'message' => 'Records deleted' }
        }
      end,

      # TIER B: 'DELETE' is safe to replay - deleting the same records twice lands on
      # the same terminal state and cannot duplicate data. The only cost of a replay is
      # deleting records that arrived between attempts, which is the same race the
      # first call already has.
      retry_on_response: [429, 500, 502, 503, 504],
      retry_on_request: %w[GET DELETE],
      max_retries: 3
    },

    delete_telemetry_stream: {
      title: 'Delete telemetry stream',
      subtitle: 'Delete an entire CloudZero telemetry stream',
      description: "Delete a <span class='provider'>telemetry stream</span> in " \
                   "<span class='provider'>CloudZero</span>",
      help: '<b>Destructive and not reversible.</b> Removes the stream and every record ' \
            'in it. Any unit metric or allocation built on this stream stops resolving.',

      input_fields: lambda do |_object_definitions|
        [
          {
            name: 'stream_name',
            label: 'Stream name',
            optional: false,
            hint: '<b>The whole stream and all of its records are deleted.</b> ' \
                  'Double-check the name - there is no undo.'
          }
        ]
      end,

      execute: lambda do |_connection, input, _eis, _eos, _continue|
        stream_name = call(:path_segment, input['stream_name'], 'Stream name')

        result = delete("/v1/telemetry/#{stream_name}")
                 .after_error_response(*call(:client_error_codes)) do |code, body, _headers, message|
                   call(:handle_error, code, body, message)
                 end
                 .after_response do |code, body, _headers|
                   { 'http_status' => code, 'response' => body.is_a?(Hash) ? body : {} }
                 end

        { 'stream_name' => stream_name, 'deleted' => true }.merge(call(:force_write_result, result))
      end,

      output_fields: lambda do |_object_definitions|
        [
          { name: 'stream_name' },
          { name: 'deleted', type: 'boolean',
            hint: 'True when the request came back without an error - CloudZero does not ' \
                  'document a confirmation body to check.' },
          { name: 'http_status', type: 'integer' },
          { name: 'response', type: 'object', properties: [{ name: 'message' }],
            hint: 'Whatever CloudZero returned, passed through unchanged. The response ' \
                  'shape is not documented, so the sample is illustrative only.' }
        ]
      end,

      sample_output: lambda do |_connection, _input|
        {
          'stream_name' => 'active-users',
          'deleted' => true,
          'http_status' => 200,
          'response' => { 'message' => 'Stream deleted' }
        }
      end,

      # TIER B: idempotent by nature - the stream is either gone or already gone.
      retry_on_response: [429, 500, 502, 503, 504],
      retry_on_request: %w[GET DELETE],
      max_retries: 3
    },

    send_allocation_telemetry: {
      title: 'Send allocation telemetry',
      subtitle: 'Push allocation telemetry into a CloudZero stream (sum or replace)',
      description: "Send <span class='provider'>allocation telemetry</span> to " \
                   "<span class='provider'>CloudZero</span>",
      help: 'Writes allocation telemetry to the named stream. The <b>Operation</b> input ' \
            'picks the endpoint: <b>sum</b> adds these records to what is already ' \
            'stored, <b>replace</b> overwrites the matching stored records with these ' \
            'ones.<br><br>' \
            '<b>Inferred, not documented:</b> CloudZero documents the endpoint paths but ' \
            'not their request envelope or response body. This action sends ' \
            '<code>{"records": [ ... ]}</code> and passes the response through as-is, so ' \
            'judge the outcome by <b>HTTP status</b> rather than by any count in it.',

      input_fields: lambda do |object_definitions|
        [
          {
            name: 'stream_name',
            label: 'Stream name',
            optional: false,
            hint: 'Allocation telemetry stream to write into.'
          },
          {
            name: 'operation',
            label: 'Operation',
            control_type: 'select',
            pick_list: 'allocation_operations',
            default: 'sum',
            optional: false,
            sticky: true,
            hint: '<b>sum</b> adds these records on top of what is already stored, so ' \
                  're-running the same job double-counts. <b>replace</b> overwrites the ' \
                  'stored allocation records these rows match - anything it replaces is ' \
                  'not recoverable.'
          },
          {
            name: 'records',
            label: 'Allocation telemetry records',
            type: 'array',
            of: 'object',
            optional: false,
            extends_schema: true,
            properties: object_definitions['telemetry_record'],
            hint: 'One entry per allocation telemetry data point.'
          }
        ]
      end,

      execute: lambda do |_connection, input, _eis, _eos, _continue|
        stream_name = call(:path_segment, input['stream_name'], 'Stream name')

        operation = input['operation'].presence || 'sum'
        unless %w[sum replace].include?(operation)
          error("Unsupported operation '#{operation}'. Use 'sum' (append) or " \
                "'replace' (overwrite matching stored records).")
        end

        records = Array.wrap(input['records']).map { |record| call(:normalize_telemetry_record, record) }
        error('Allocation telemetry records is empty - nothing to send.') if records.blank?

        result = post("/v1/telemetry/allocation/#{stream_name}/#{operation}")
                 .payload('records' => records)
                 .after_error_response(/.*/) do |code, body, _headers, message|
                   call(:handle_error, code, body, message)
                 end
                 .after_response do |code, body, _headers|
                   { 'http_status' => code, 'response' => body.is_a?(Hash) ? body : {} }
                 end

        {
          'stream_name' => stream_name,
          'operation' => operation,
          'records_sent' => records.length
        }.merge(call(:force_write_result, result))
      end,

      output_fields: lambda do |_object_definitions|
        [
          { name: 'stream_name' },
          { name: 'operation' },
          { name: 'records_sent', type: 'integer',
            hint: 'How many records this job SENT, not a count CloudZero acknowledged.' },
          { name: 'http_status', type: 'integer' },
          { name: 'response', type: 'object', properties: [{ name: 'message' }],
            hint: 'Whatever CloudZero returned, passed through unchanged. The response ' \
                  'shape is not documented, so the sample is illustrative only.' }
        ]
      end,

      sample_output: lambda do |_connection, _input|
        {
          'stream_name' => 'team-allocation',
          'operation' => 'sum',
          'records_sent' => 12,
          'http_status' => 200,
          'response' => { 'message' => 'Records accepted' }
        }
      end

      # TIER A: 'sum' is flatly non-idempotent and 'replace' is chosen at runtime, so
      # this POST is never replayed.
    },

    delete_allocation_telemetry: {
      title: 'Delete allocation telemetry',
      subtitle: 'Remove allocation telemetry records from a CloudZero stream',
      description: "Delete <span class='provider'>allocation telemetry</span> records " \
                   "from <span class='provider'>CloudZero</span>",
      help: 'Deletes the supplied allocation telemetry records. CloudZero exposes this ' \
            'as a <b>POST</b> to <code>/delete</code>, not an HTTP DELETE - which is why ' \
            'this action does not auto-retry (see the retry notes at the top of the ' \
            'connector source).<br><br>' \
            '<b>Inferred, not documented:</b> the request envelope ' \
            '<code>{"records": [ ... ]}</code> and the response body are this ' \
            "connector's assumption, so there is no deleted-count to check - judge the " \
            'outcome by <b>HTTP status</b>.',

      input_fields: lambda do |object_definitions|
        [
          {
            name: 'stream_name',
            label: 'Stream name',
            optional: false,
            hint: 'Allocation telemetry stream to delete records from.'
          },
          {
            name: 'records',
            label: 'Allocation telemetry records to delete',
            type: 'array',
            of: 'object',
            optional: false,
            extends_schema: true,
            properties: object_definitions['telemetry_record'],
            hint: 'Identify the records to remove using the same shape you sent them in.'
          }
        ]
      end,

      execute: lambda do |_connection, input, _eis, _eos, _continue|
        stream_name = call(:path_segment, input['stream_name'], 'Stream name')
        records = Array.wrap(input['records']).map { |record| call(:normalize_telemetry_record, record) }
        if records.blank?
          error('Allocation telemetry records to delete is empty - refusing to send an ' \
                'unqualified delete.')
        end

        result = post("/v1/telemetry/allocation/#{stream_name}/delete")
                 .payload('records' => records)
                 .after_error_response(/.*/) do |code, body, _headers, message|
                   call(:handle_error, code, body, message)
                 end
                 .after_response do |code, body, _headers|
                   { 'http_status' => code, 'response' => body.is_a?(Hash) ? body : {} }
                 end

        {
          'stream_name' => stream_name,
          'records_submitted' => records.length
        }.merge(call(:force_write_result, result))
      end,

      output_fields: lambda do |_object_definitions|
        [
          { name: 'stream_name' },
          { name: 'records_submitted', type: 'integer',
            hint: 'How many records this job SUBMITTED for deletion. CloudZero does not ' \
                  'document a deleted-count in the response, so this is not a ' \
                  'confirmation count.' },
          { name: 'http_status', type: 'integer' },
          { name: 'response', type: 'object', properties: [{ name: 'message' }],
            hint: 'Whatever CloudZero returned, passed through unchanged. The response ' \
                  'shape is not documented, so the sample is illustrative only.' }
        ]
      end,

      sample_output: lambda do |_connection, _input|
        {
          'stream_name' => 'team-allocation',
          'records_submitted' => 4,
          'http_status' => 200,
          'response' => { 'message' => 'Records deleted' }
        }
      end

      # TIER A: dispatched as a POST, so it is treated like every other POST here and
      # never replayed, even though "delete" reads as idempotent.
    }
  },

  # ---------------------------------------------------------------------------
  # TRIGGERS
  #
  # CloudZero exposes NO outbound webhooks (alerts are Slack/email only), so
  # every trigger here polls the REST API. Both polls are TIER A: errors get a
  # curated message and the next poll cycle is the retry.
  # ---------------------------------------------------------------------------
  triggers: {

    new_or_updated_insight: {
      title: 'New or updated insight',
      subtitle: 'Triggers when a CloudZero insight is created or updated',
      description: "New or updated <span class='provider'>insight</span> in " \
                   "<span class='provider'>CloudZero</span>",
      help: {
        body: 'Polls <b>GET /v2/insights</b> and emits insights whose update ' \
              'timestamp is newer than the last one seen. ' \
              '<b>Assumption:</b> only <code>page</code> and <code>page_size</code> ' \
              'appear in CloudZero\'s published spec for this endpoint - there is no ' \
              'documented way to sort or filter by <code>updated_at</code> - so this ' \
              'trigger walks pages and filters client-side. Each poll fetches at ' \
              'most <i>Max pages per poll</i> pages and resumes from where it ' \
              'stopped on the next poll.'
      },

      input_fields: lambda do |_object_definitions|
        [
          { name: 'since', label: 'When first started, this recipe should pick up events from',
            type: 'string', control_type: 'date_time', optional: true, sticky: true,
            hint: 'Insights updated at or before this time are ignored. Leave blank ' \
                  'to emit every insight the API returns on the first sweep ' \
                  '(deduplication still prevents repeats).' },
          { name: 'page_size', label: 'Page size', type: 'integer', control_type: 'integer',
            optional: true, default: 100, sticky: true,
            hint: 'Records requested per page. Defaults to 100.' },
          { name: 'max_pages_per_poll', label: 'Max pages per poll', type: 'integer',
            control_type: 'integer', optional: true, default: 5, sticky: true,
            hint: 'Safety cap on pages fetched in a single poll. The next poll ' \
                  'resumes from the page after the last one fetched.' }
        ]
      end,

      poll: lambda do |_connection, input, closure|
        call(:poll_collection, '/v2/insights', input, closure)
      end,

      dedup: lambda do |record|
        "#{record['id']}@#{record['updated_at'] || record['modified_at'] || record['created_at']}"
      end,

      output_fields: lambda do |object_definitions|
        object_definitions['insight']
      end,

      sample_output: lambda do |_connection, _input|
        {
          'id' => 'b6f4a1d2-9c3e-4f10-8a5b-1e2d3c4b5a60',
          'name' => 'Rightsize idle RDS instances',
          'status' => 'new',
          'priority' => 'high',
          'estimated_monthly_savings' => 4820.75,
          'created_at' => '2024-09-10T18:22:11Z',
          'updated_at' => '2024-09-14T09:05:02Z'
        }
      end
    },

    new_or_updated_budget: {
      title: 'New or updated budget',
      subtitle: 'Triggers when a CloudZero budget is created or updated',
      description: "New or updated <span class='provider'>budget</span> in " \
                   "<span class='provider'>CloudZero</span>",
      help: {
        body: 'Polls <b>GET /v2/budgets</b> and emits budgets whose update ' \
              'timestamp is newer than the last one seen. ' \
              '<b>Assumption:</b> only <code>page</code> and <code>page_size</code> ' \
              'appear in CloudZero\'s published spec for this endpoint - there is no ' \
              'documented way to sort or filter by <code>updated_at</code> - so this ' \
              'trigger walks pages and filters client-side.'
      },

      input_fields: lambda do |_object_definitions|
        [
          { name: 'since', label: 'When first started, this recipe should pick up events from',
            type: 'string', control_type: 'date_time', optional: true, sticky: true,
            hint: 'Budgets updated at or before this time are ignored. Leave blank ' \
                  'to emit every budget the API returns on the first sweep.' },
          { name: 'page_size', label: 'Page size', type: 'integer', control_type: 'integer',
            optional: true, default: 100, sticky: true,
            hint: 'Records requested per page. Defaults to 100.' },
          { name: 'max_pages_per_poll', label: 'Max pages per poll', type: 'integer',
            control_type: 'integer', optional: true, default: 5, sticky: true,
            hint: 'Safety cap on pages fetched in a single poll. The next poll ' \
                  'resumes from the page after the last one fetched.' }
        ]
      end,

      poll: lambda do |_connection, input, closure|
        call(:poll_collection, '/v2/budgets', input, closure)
      end,

      dedup: lambda do |record|
        "#{record['id']}@#{record['updated_at'] || record['modified_at'] || record['created_at']}"
      end,

      output_fields: lambda do |object_definitions|
        object_definitions['budget']
      end,

      sample_output: lambda do |_connection, _input|
        {
          'id' => '2f9c8b7a-6d5e-4c3b-9a81-70f6e5d4c3b2',
          'name' => 'Platform engineering - monthly',
          'granularity' => 'monthly',
          'amount' => 50_000,
          'currency' => 'USD',
          'actual_spend' => 47_310.22,
          'forecasted_spend' => 51_880.9,
          'created_at' => '2024-01-15T10:00:00Z',
          'updated_at' => '2024-09-15T04:12:07Z'
        }
      end
    }
  },

  # ---------------------------------------------------------------------------
  # SHARED METHODS
  # ---------------------------------------------------------------------------
  methods: {

    #########################################################################
    # ERRORS AND SHARED PRIMITIVES
    #########################################################################

    # The HTTP status codes that get a curated message AND must not be retried.
    # Splatted into .after_error_response at every TIER B call site:
    #
    #   .after_error_response(*call(:client_error_codes)) do |code, body, _h, message|
    #     call(:handle_error, code, body, message)
    #   end
    #
    # 429 and 5xx are deliberately ABSENT so they fall through to the platform
    # retry layer instead of being consumed here. See the header comment for why
    # a matched error can never be retried.
    client_error_codes: lambda do
      [400, 401, 402, 403, 404, 405, 406, 409, 410, 412, 413, 415, 422, 423]
    end,

    # Turn a CloudZero error response into a single, actionable error() for the recipe
    # builder. Intended use from any action/trigger:
    #
    #   get('/v2/billing/costs')
    #     .params(params)
    #     .after_error_response(/.*/) do |code, body, _headers, message|
    #       call(:handle_error, code, body, message, '/v2/billing/costs')
    #     end
    #
    # `body` may arrive as a parsed Hash or as a raw String; both are handled.
    #
    # `path` is OPTIONAL and only affects the 429 branch: the daily cost budget is
    # documented for /v2/billing/costs alone, so only a caller that names that path gets
    # the "60 per day" story. Trigger polls, metadata reads and telemetry writes leave it
    # nil and get a generic throttle message instead of one that contradicts itself.
    handle_error: lambda do |code, body, message = nil, path = nil|
      status = code.to_i

      parsed =
        if body.is_a?(Hash)
          body
        elsif body.is_a?(String) && body.present?
          begin
            parse_json(body)
          rescue StandardError
            nil
          end
        end
      parsed = nil unless parsed.is_a?(Hash)

      detail = nil
      if parsed
        detail = parsed['message'] || parsed['error'] || parsed['detail'] ||
                 parsed['Message'] || parsed['errors'] || parsed['error_description']
      end
      detail = detail.map { |e| e.is_a?(Hash) ? e.to_json : e.to_s }.join('; ') if detail.is_a?(Array)
      detail = detail.to_json if detail.is_a?(Hash)
      detail = body.to_s if detail.blank? && body.is_a?(String)
      detail = message.to_s if detail.blank?
      detail = detail.to_s.strip.gsub(/\s+/, ' ')
      detail = detail[0, 800] if detail.length > 800
      detail = 'no details returned by CloudZero' if detail.blank?

      case status
      when 429
        # SPECIAL CASE, and only for the Cost API: its documented budget is per DAY, not
        # per minute, so a generic "back off and retry" message is actively misleading
        # there. Everywhere else (trigger polls on /v2/insights and /v2/budgets, the
        # telemetry writes) that story would be flatly wrong, so it is not told.
        if path.to_s.include?('/billing/costs')
          error('CloudZero rate limit reached (HTTP 429) on the Cost API. ' \
                'GET /v2/billing/costs is documented as capped at a HARD LIMIT OF 60 ' \
                'REQUESTS PER DAY for your entire CloudZero organization (30 second ' \
                'timeout per request), and that daily budget is shared by every recipe, ' \
                'every user, and every automatic retry. Retrying in a few minutes will ' \
                'not help - the quota resets daily. Instead: widen the date range and use ' \
                'a coarser granularity so one call returns more data, run cost queries on ' \
                'a slow schedule (hourly at most), and cache or store the results rather ' \
                'than re-querying. That daily cap is documented for the cost endpoint ' \
                'only - /v2/billing/dimensions, /v2/insights and /v2/budgets are not ' \
                "described as sharing it. CloudZero said: #{detail}")
        else
          error('CloudZero rate limit reached (HTTP 429). Slow this recipe down - a ' \
                'longer trigger interval, smaller batches, fewer jobs in parallel - and ' \
                'try again. A separate and much stricter budget is documented for the ' \
                'Cost API (GET /v2/billing/costs: 60 requests per DAY for the whole ' \
                'organization), so if this recipe also queries costs, check that too. ' \
                "CloudZero said: #{detail}")
        end
      when 401, 403
        error("CloudZero rejected the credentials (HTTP #{status}). Check that the " \
              'CloudZero API key in this connection is active (console: Settings ' \
              '-> API Keys) and that it has access to the requested organization. ' \
              'The key must be pasted on its own - CloudZero expects the raw key in ' \
              'the Authorization header with no "Bearer " prefix. CloudZero said: ' \
              "#{detail}")
      when 404
        error('CloudZero returned 404 Not Found. The path or record ID does not exist ' \
              'for this organization - verify the insight/budget/connection ID and, ' \
              'if you set a custom API host on the connection, verify that host too. ' \
              "CloudZero said: #{detail}")
      when 400, 422
        error("CloudZero rejected the request (HTTP #{status}). Common causes: dates " \
              'not in YYYY-MM-DD or ISO 8601 form; an invalid granularity (use ' \
              'hourly, daily, weekly, monthly or yearly); a group_by value that is ' \
              'not a dimension ID returned by /v2/billing/dimensions; or filters passed ' \
              'as bracket parameters instead of a single JSON object such as ' \
              '{"CloudProvider":["AWS"]}. CloudZero said: ' \
              "#{detail}")
      when 408, 504
        error("CloudZero timed out (HTTP #{status}). Cost queries are cut off at 30 " \
              'seconds - narrow the date range, reduce the number of group_by ' \
              'dimensions, or use a coarser granularity, then try again. Remember ' \
              "each attempt spends part of the 60/day cost budget. CloudZero said: #{detail}")
      when 500..599
        error("CloudZero server error (HTTP #{status}). This is usually transient - " \
              "retry shortly, and contact CloudZero support if it persists. CloudZero said: #{detail}")
      else
        error("CloudZero API error (HTTP #{status}): #{detail}")
      end
    end,

    # Normalize a Date, Time/DateTime or String into the format the CloudZero API
    # accepts for start_date / end_date.
    #   call(:format_date, value)        => 'YYYY-MM-DD'            (default)
    #   call(:format_date, value, true)  => ISO 8601 with offset, e.g.
    #                                       '2024-09-01T13:00:00+00:00'
    # Pass with_time = true for hourly granularity, telemetry/CBF timestamps, and
    # anywhere a value is compared as a point in time (the polling watermarks), where
    # a date-only value would silently collapse to midnight.
    format_date: lambda do |value, with_time = false|
      date_format = '%Y-%m-%d'
      time_format = '%Y-%m-%dT%H:%M:%S%:z'

      if value.blank?
        nil
      elsif value.is_a?(String)
        raw = value.strip
        if raw =~ /\A\d{4}-\d{2}-\d{2}\z/
          with_time ? "#{raw}T00:00:00+00:00" : raw
        else
          begin
            parsed = Time.parse(raw)
            with_time ? parsed.strftime(time_format) : parsed.strftime(date_format)
          rescue StandardError
            error("'#{value}' is not a valid date or timestamp. Use YYYY-MM-DD (for " \
                  'example 2024-09-01) or a full ISO 8601 timestamp (for example ' \
                  '2024-09-01T14:27:46+00:00).')
          end
        end
      elsif value.respond_to?(:strftime)
        if with_time
          # Date has no #hour; treat a bare Date as UTC midnight rather than shifting
          # it into the worker's local zone via #to_time.
          value.respond_to?(:hour) ? value.strftime(time_format) : value.strftime('%Y-%m-%dT00:00:00+00:00')
        else
          value.strftime(date_format)
        end
      else
        error("Cannot use #{value.class} as a date. Provide a date, a datetime, " \
              'a YYYY-MM-DD string, or an ISO 8601 timestamp string.')
      end
    end,

    # Validate a value that is interpolated straight into a URL path. The SDK sandbox
    # has no URL-escaping helper for path segments, so a '/' would silently rewrite the
    # request path - reject it instead.
    path_segment: lambda do |value, label|
      segment = value.to_s.strip
      error("#{label} is required.") if segment.blank?
      error("#{label} cannot contain '/': #{segment}") if segment.include?('/')
      segment
    end,

    # Percent-encode a query-string value byte by byte (RFC 3986 unreserved set).
    # Needed only where a param is written into the query string by hand instead of
    # going through .params - see fetch_cost_page.
    query_escape: lambda do |value|
      value.to_s.each_byte.map do |byte|
        character = byte.chr
        character =~ /[A-Za-z0-9\-_.~]/ ? character : format('%%%02X', byte)
      end.join
    end,

    # Turn the request object returned by a write call into a plain
    # { 'http_status' =>, 'response' => } hash.
    #
    # Reading a key is what actually SENDS the request: the SDK's request object is a lazy
    # delegator that performs the call only when something reads from it (the same trap the
    # `test` lambda documents). It also cannot be handed to Hash#merge while unforced --
    # Hash#merge needs an implicit #to_hash, which an unforced delegator does not answer, so
    # `some_hash.merge(request)` raises TypeError. Read from the SDK gem 1.3.19 source and
    # exercised by this connector's specs.
    force_write_result: lambda do |request|
      {
        'http_status' => request['http_status'],
        'response' => request['response'] || {}
      }
    end,

    # Unwrap a single-resource response body. Some CloudZero single-resource endpoints wrap
    # the object in `data`, others return it bare, so both shapes have to be accepted.
    #
    # The bare path needs care. The SDK's request object is a SimpleDelegator, and Delegator
    # does NOT forward `is_a?` -- it answers `is_a?(Hash)` => false even AFTER the request has
    # been forced. Handing the delegator straight to decorate_record therefore fell through
    # that helper's `record.is_a?(Hash)` guard and returned the record undecorated, silently
    # dropping the `raw_json` passthrough pill that output_fields promises. Calling `to_hash`
    # both forces the request and materialises a real Hash, so the type test behaves.
    unwrap_single_record: lambda do |response|
      body = response.to_hash
      body['data'].is_a?(Hash) ? body['data'] : body
    end,

    # Attach the JSON passthrough pills that the object definitions promise, so a key
    # CloudZero returns but this connector does not model is still reachable in a
    # recipe. Never overwrites a key the API actually returned.
    decorate_record: lambda do |record|
      if record.is_a?(Hash)
        decorated = record.dup
        decorated['raw_json'] = record.to_json unless record.key?('raw_json')
        if record['filters'].present? && !record.key?('filters_json')
          decorated['filters_json'] = record['filters'].to_json
        end
        decorated
      else
        record
      end
    end,

    #########################################################################
    # COST ANALYTICS HELPERS
    #########################################################################

    # Build the query params for GET /v2/billing/costs from action input.
    # Nil/blank params are omitted entirely so CloudZero never sees an empty value.
    build_cost_params: lambda do |input|
      input ||= {}
      error('start_date is required') if input['start_date'].blank?

      granularity = input['granularity'].presence&.to_s&.strip
      # Hourly granularity needs the hour to survive; a date-only value would collapse
      # the range to midnight boundaries and silently change the result.
      with_time = granularity == 'hourly'

      params = {}
      params['start_date'] = call(:format_date, input['start_date'], with_time)
      params['end_date']   = call(:format_date, input['end_date'], with_time) if input['end_date'].present?
      params['granularity'] = granularity if granularity.present?
      params['cost_type']   = input['cost_type'].to_s.strip if input['cost_type'].present?

      # group_by is a REPEATABLE query param. It is kept here as an Array and turned into
      # group_by=A&group_by=B by fetch_cost_page (see the comment there) - the params
      # serializer would otherwise emit group_by[]=A, which CloudZero does not accept.
      groups = input['group_by']
      groups = groups.to_s.split(',') if groups.is_a?(String)
      groups = Array(groups).map { |group| group.to_s.strip }.reject(&:blank?).uniq
      params['group_by'] = groups if groups.present?

      # *** filters is ONE JSON-encoded query param, NOT bracket params. ***
      #   correct:  filters={"CloudProvider":["AWS"]}
      #   WRONG:    filters[CloudProvider]=AWS
      # Keys are dimension names, values are ARRAYS of strings.
      filters = input['filters']
      filters = parse_json(filters) if filters.is_a?(String) && filters.present?
      if filters.is_a?(Hash) && filters.present?
        normalized = {}
        filters.each do |dimension, values|
          list = values.is_a?(Array) ? values : [values]
          list = list.map { |value| value.to_s.strip }.reject(&:blank?)
          normalized[dimension.to_s] = list if list.present?
        end
        params['filters'] = normalized.to_json if normalized.present?
      end

      params.reject { |_key, value| value.nil? || (value.respond_to?(:empty?) && value.empty?) }
    end,

    # The page budget for get_all_costs, DERIVED rather than guessed.
    #
    # A long pull yields back to the platform every `pages_per_invocation` pages through
    # reinvoke_after. The number of those yields is capped: the SDK gem's
    # dsl/reinvoke_after.rb sets MAX_REINVOKES = 5, so an action gets the initial
    # invocation plus 5 reinvocations, i.e. 6 invocations in total. Therefore
    #
    #   reachable pages = pages_per_invocation * (1 + MAX_REINVOKES) = 3 * (1 + 5) = 18
    #
    # Anything advertised beyond that is a trap: the action spends the extra cost-API
    # quota, then dies with "Max number of reinvokes ... reached" and returns nothing.
    # The advertised cap must therefore equal this reachable cap.
    #
    # NOTE: this is the gem's ceiling. The ceiling enforced by the hosted Workato
    # platform is not documented here and may differ; if the platform allows more, this
    # cap is merely conservative - the safe direction for an endpoint with a 60/day quota.
    cost_page_budget: lambda do
      pages_per_invocation = 3
      max_reinvokes = 5 # MAX_REINVOKES in the SDK gem's dsl/reinvoke_after.rb
      {
        'pages_per_invocation' => pages_per_invocation,
        'max_pages' => pages_per_invocation * (1 + max_reinvokes)
      }
    end,

    # Fetch exactly ONE page of /v2/billing/costs. Every call to this method spends one of
    # the 60 cost requests CloudZero allows per DAY.
    fetch_cost_page: lambda do |params, cursor|
      params = (params || {}).dup
      cursor = cursor.to_s.strip

      if cursor.present? && cursor.start_with?('http')
        # CloudZero returns pagination.next as an ABSOLUTE URL that already carries every
        # query param, including the cursor - re-send it verbatim and add nothing.
        # The 4th argument tells handle_error this failure came from the Cost API, so a 429
        # gets the 60-per-DAY explanation instead of the generic throttle message.
        get(cursor).after_error_response(/.*/) do |code, body, _headers, message|
          call(:handle_error, code, body, message, '/v2/billing/costs')
        end
      else
        groups = Array(params.delete('group_by')).map { |group| group.to_s.strip }.reject(&:blank?)
        params['cursor'] = cursor if cursor.present?

        url = '/v2/billing/costs'
        # group_by must reach the API as REPEATED params (group_by=A&group_by=B). The SDK
        # params serializer bracket-encodes an Array as group_by[]=A, which CloudZero
        # rejects, so the repeats are written into the query string here instead.
        #
        # Read from workato-connector-sdk 1.3.19 (Request#build_url) and covered by this
        # connector's specs: a query string already present on the URL is preserved
        # verbatim and the .params hash is appended to it with '&', so repeated keys
        # survive and the scalars still get proper encoding from the serializer.
        if groups.present?
          repeats = groups.map { |group| "group_by=#{call(:query_escape, group)}" }
          url = "#{url}?#{repeats.join('&')}"
        end

        get(url).params(params)
                .after_error_response(/.*/) do |code, body, _headers, message|
                  # TIER A: everything is handled here and nothing is retried. A 429 is
                  # the documented 60-per-DAY quota, which a retry cannot beat and every
                  # attempt erodes; a 400 from a bad date/granularity combination must
                  # fail fast for the same reason. The path is passed so handle_error
                  # tells the cost-specific 429 story.
                  call(:handle_error, code, body, message, '/v2/billing/costs')
                end
      end
    end,

    # Flatten { data: [ { group: {...}, cost: [ {timestamp, value} ] } ] } into one row per
    # (group, timestamp) pair, so recipes can iterate a simple list. Each row carries the
    # group dimensions at the top level, the original group hash, its JSON form, the
    # cost_type/granularity the page was queried with, the timestamp, and the value.
    #
    # `params` is the query-param hash from build_cost_params; it is the only place the
    # cost_type / granularity of a row can come from, since the response does not echo them.
    flatten_cost_rows: lambda do |response, params|
      context = params || {}

      Array((response || {})['data']).flat_map do |entry|
        entry ||= {}
        group = entry['group'].is_a?(Hash) ? entry['group'] : {}
        dimensions = group.each_with_object({}) do |(key, value), memo|
          memo[key.to_s] = value
        end

        # The explicit keys win over any same-named dimension, so the row shape is stable
        # even if a dimension is literally called "value".
        context_columns = {
          'group' => group,
          'group_json' => group.to_json,
          'cost_type' => context['cost_type'],
          'granularity' => context['granularity']
        }

        points = entry['cost']
        points = [] if points.nil?
        points = [points] unless points.is_a?(Array)

        if points.empty?
          [dimensions.merge(context_columns).merge('timestamp' => nil, 'value' => nil)]
        else
          points.map do |point|
            point ||= {}
            dimensions.merge(context_columns).merge(
              'timestamp' => point['timestamp'],
              'value' => point['value']&.to_f
            )
          end
        end
      end
    end,

    #########################################################################
    # WRITE HELPERS
    #########################################################################

    # Normalize one Common Bill Format row for a billing drop.
    #
    #   * Keys stay slash-namespaced exactly as given. Anything already
    #     slash-namespaced - including CBF columns CloudZero adds later - is
    #     passed through verbatim; only underscore/dot spellings of the six
    #     documented columns are rewritten to their canonical slash form.
    #   * Every cost column is emitted as a STRING decimal ('12', '0.45'), because
    #     CBF is documented as an all-strings format (numeric JSON for cost/cost
    #     and cost/discounted_cost is not what the docs and the official adaptor
    #     example send). BigDecimal#to_s would otherwise produce scientific
    #     notation like '0.12e2'.
    #   * Blank values are dropped rather than sent as null.
    normalize_cbf_row: lambda do |row|
      error("Each CBF row must be an object; got #{row.class}: #{row.inspect}") unless row.is_a?(Hash)

      canonical = {
        'lineitem_type' => 'lineitem/type',
        'lineitem.type' => 'lineitem/type',
        'resource_service' => 'resource/service',
        'resource.service' => 'resource/service',
        'resource_id' => 'resource/id',
        'resource.id' => 'resource/id',
        'time_usage_start' => 'time/usage_start',
        'time.usage_start' => 'time/usage_start',
        'cost_cost' => 'cost/cost',
        'cost.cost' => 'cost/cost',
        'cost_discounted_cost' => 'cost/discounted_cost',
        'cost.discounted_cost' => 'cost/discounted_cost'
      }

      # `additional_columns` is a DESIGN-TIME input helper (a list of {name, value}),
      # not a CBF column. Fold it into the row first so extra columns get exactly the
      # same cost/time normalization as the six named ones.
      merged = {}
      row.each do |raw_key, raw_value|
        merged[raw_key.to_s] = raw_value unless raw_key.to_s == 'additional_columns'
      end
      Array.wrap(row['additional_columns']).each do |extra|
        next unless extra.is_a?(Hash)

        name = extra['name'].to_s.strip
        merged[name] = extra['value'] unless name.empty?
      end

      normalized = {}

      merged.each do |raw_key, raw_value|
        key = raw_key.to_s.strip
        next if key.empty?

        key = canonical[key] || key

        next if raw_value.nil?
        next if raw_value.is_a?(String) && raw_value.strip.empty?

        normalized[key] =
          if key.start_with?('cost/')
            # String decimals only. Convert numerics through to_d so
            # Float/Integer/BigDecimal all render in plain notation.
            decimal = raw_value.is_a?(String) ? raw_value.strip : raw_value.to_d.to_s('F')
            unless decimal =~ /\A-?\d+(\.\d+)?\z/
              error("CBF column '#{key}' must be a decimal number, got " \
                    "#{raw_value.inspect}. CloudZero expects it as a string decimal " \
                    "such as '12' or '0.45'.")
            end
            # Trim trailing zeros so '12.0' is sent as '12'.
            decimal.sub(/(\.\d*?)0+\z/, '\1').sub(/\.\z/, '')
          elsif key.start_with?('time/')
            # Keep an explicit ISO8601 timestamp exactly as given - hourly
            # drops depend on the hour component surviving. Anything else
            # (Date/Time objects, loose strings) goes through the shared
            # formatter, which must return a full timestamp here.
            value = raw_value.is_a?(String) ? raw_value.strip : raw_value
            value.is_a?(String) && value =~ /\d{4}-\d{2}-\d{2}T\d{2}/ ? value : call(:format_date, value, true)
          else
            raw_value.is_a?(String) ? raw_value.strip : raw_value
          end
      end

      %w[lineitem/type time/usage_start cost/cost].each do |required|
        error("CBF row is missing required column '#{required}'. Row: #{row.inspect}") if normalized[required].blank?
      end

      # resource/service is intentionally NOT required: Discount rows legitimately omit it.
      line_item_types = %w[Usage CommittedUsePurchase Discount]
      unless line_item_types.include?(normalized['lineitem/type'].to_s)
        error("CBF column 'lineitem/type' must be one of " \
              "#{line_item_types.join(', ')}; got '#{normalized['lineitem/type']}'.")
      end

      normalized
    end,

    # Normalize one telemetry record for any of the /v1/telemetry endpoints.
    #
    # `filter_entries` and `additional_properties` are DESIGN-TIME input helpers from
    # object_definitions['telemetry_record'], not wire keys: they exist so a recipe
    # author can build a dimension filter and arbitrary extra keys in the UI. They are
    # folded into the request shape here ({ "filter": { name => [values] } } and
    # top-level name => value) and never sent under their own names. `id` and `raw_json`
    # are response-only and are dropped.
    normalize_telemetry_record: lambda do |record|
      error("Each telemetry record must be an object; got #{record.class}: #{record.inspect}") unless record.is_a?(Hash)

      design_time_only = %w[filter_entries additional_properties raw_json id]

      normalized = {}
      record.each do |raw_key, raw_value|
        key = raw_key.to_s.strip
        next if key.empty?
        next if design_time_only.include?(key)
        next if raw_value.nil?
        next if raw_value.is_a?(String) && raw_value.strip.empty?

        normalized[key] = raw_value.is_a?(String) ? raw_value.strip : raw_value
      end

      filter = {}
      Array.wrap(record['filter_entries']).each do |entry|
        next unless entry.is_a?(Hash)

        name = entry['name'].to_s.strip
        next if name.empty?

        values = Array.wrap(entry['values']).map { |value| value.to_s.strip }.reject(&:blank?)
        filter[name] = values if values.present?
      end
      normalized['filter'] = filter if filter.present?

      Array.wrap(record['additional_properties']).each do |entry|
        next unless entry.is_a?(Hash)

        name = entry['name'].to_s.strip
        next if name.empty? || entry['value'].nil?

        normalized[name] = entry['value']
      end

      error('A telemetry record cannot be empty.') if normalized.blank?
      normalized
    end,

    #########################################################################
    # POLLING HELPER
    #########################################################################

    # Shared body of both polling triggers.
    #
    # ASSUMPTION (explicit, and never tested against a live API): neither GET /v2/insights
    # nor GET /v2/budgets is documented as supporting an `updated_at` sort or filter
    # parameter - CloudZero's published spec lists only `page` and `page_size` for them.
    # Consequences, which this implementation is built around:
    #   1. We cannot ask the API for "records changed since X", so we page through the
    #      collection and compare each record's timestamp against the high-water mark
    #      carried in the closure (client-side filter).
    #   2. Because the ordering of the collection is also undocumented, we must NOT stop
    #      early on the first "old" record - a newer one could sit on a later page. So a
    #      full sweep means walking every page.
    #   3. A full sweep is therefore chunked: at most `max_pages_per_poll` pages per poll,
    #      with the next page number carried in the closure and can_poll_more set so
    #      Workato continues the sweep immediately.
    #   4. The high-water mark is only advanced when a sweep COMPLETES. Advancing it
    #      mid-sweep would hide records that live on pages we have not visited yet. Dedup
    #      (id + updated_at) absorbs the overlap that this conservative watermark causes.
    # If CloudZero later documents an updated_at filter/sort, replace the page walk with a
    # server-side filter and stop-on-first-old-record.
    #
    # End of collection is detected by a short/empty page, because the `pagination` shape
    # for these two endpoints is not documented. If pagination.next/total turn out to be
    # populated, that check is the one line to replace.
    poll_collection: lambda do |path, input, closure|
      input ||= {}
      closure = {} unless closure.is_a?(Hash)

      page_size = (input['page_size'] || 100).to_i
      page_size = 100 if page_size <= 0
      max_pages = (input['max_pages_per_poll'] || 5).to_i
      max_pages = 1 if max_pages < 1

      watermark = closure['last_updated_at'].presence || input['since'].presence
      cutoff = call(:parse_watermark, watermark)

      page = (closure['page'] || 1).to_i
      page = 1 if page < 1

      events = []

      # A sweep can span several polls (point 3), but the watermark may only advance when
      # the sweep COMPLETES (point 4). Those two facts together mean the newest timestamp
      # seen so far has to survive BETWEEN polls, so it is carried in the closure. Keeping
      # it in a local only meant chunk 1's newest record was thrown away when a later chunk
      # closed the sweep: `last_updated_at` then fell back to the caller's original `since`
      # forever, and every sweep re-emitted the whole collection.
      #
      # Note this seeds `newest` ONLY. `cutoff` stays on the sweep's starting watermark, so
      # the client-side filter still cannot hide records on pages not yet visited.
      carried = call(:parse_watermark, closure['sweep_newest'])
      newest = if carried.present? && (cutoff.blank? || carried > cutoff)
                 carried
               else
                 cutoff
               end

      pages_fetched = 0
      sweep_incomplete = false

      while pages_fetched < max_pages
        response = get(path)
                   .params('page' => page, 'page_size' => page_size)
                   .after_error_response(/.*/) do |code, body, _headers, message|
                     call(:handle_error, code, body, message)
                   end

        records = Array(response['data'])
        pages_fetched += 1

        records.each do |record|
          next unless record.is_a?(Hash)

          stamp = record['updated_at'] || record['modified_at'] || record['created_at']
          stamp_time = call(:parse_watermark, stamp)

          # Records with an unparseable/absent timestamp are still emitted - dedup on id
          # keeps them from repeating. Skipping them silently would be worse than one
          # extra event.
          next if cutoff.present? && stamp_time.present? && stamp_time <= cutoff

          newest = stamp_time if stamp_time.present? && (newest.blank? || stamp_time > newest)
          events << call(:decorate_record, record)
        end

        if records.length < page_size
          page = 1
          sweep_incomplete = false
          break
        end

        page += 1
        sweep_incomplete = true
      end

      next_closure = {
        'page' => page,
        'last_updated_at' => if sweep_incomplete || newest.blank?
                               watermark
                             else
                               newest.utc.iso8601
                             end
      }

      # Hand the in-progress sweep's newest timestamp to the next chunk. Once the sweep
      # closes it has been promoted into `last_updated_at` above, so it is dropped rather
      # than left behind to contaminate the next sweep.
      next_closure['sweep_newest'] = newest.utc.iso8601 if sweep_incomplete && newest.present?

      {
        events: events,
        next_poll: next_closure,
        can_poll_more: sweep_incomplete
      }
    end,

    # Parse a timestamp used as a polling high-water mark into a Time for comparison.
    # `with_time = true` is essential: a date-only watermark would collapse to midnight
    # and re-emit a whole day of records on every poll. Unparseable input degrades to nil
    # ("no cutoff"), so the trigger over-emits and dedup cleans up, rather than failing
    # the recipe.
    parse_watermark: lambda do |value|
      if value.blank?
        nil
      else
        begin
          call(:format_date, value, true).to_time
        rescue StandardError
          nil
        end
      end
    end
  },

  # ---------------------------------------------------------------------------
  # OBJECT DEFINITIONS
  #
  # NOTE ON TOLERANCE (applies to every definition below)
  # These schemas were derived from an OpenAPI document and from the mock
  # responses in spec/fixtures, NOT from live traffic. So: every field is
  # `optional: true`, timestamps are typed as `string` with a date_time control
  # (a string never fails to coerce, unlike `type: 'date_time'` on an unexpected
  # format), money is only typed `number` where the contract shows a numeric
  # JSON value, and each object carries a JSON passthrough field (populated by
  # decorate_record) so data we did not model is still reachable in a recipe.
  # Missing keys arrive as nil; unexpected keys are ignored by the recipe rather
  # than breaking it.
  # ---------------------------------------------------------------------------
  object_definitions: {

    # Shared pagination block. The exact keys returned by /v2/insights and
    # /v2/budgets are not described in CloudZero's published spec (and nothing here
    # was observed on the wire); on /v2/billing/costs the spec shows `next` and
    # `previous` as full URLs.
    pagination: {
      fields: lambda do |_connection, _config_fields, _object_definitions|
        [
          { name: 'next', label: 'Next', type: 'string', optional: true },
          { name: 'previous', label: 'Previous', type: 'string', optional: true },
          { name: 'total', label: 'Total', type: 'integer', optional: true },
          { name: 'page', label: 'Page', type: 'integer', optional: true },
          { name: 'page_size', label: 'Page size', type: 'integer', optional: true }
        ]
      end
    },

    cost_row: {
      # One flattened row from GET /v2/billing/costs, whose raw response is
      #   { "data": [ { "group": {"<dim>": "<val>"},
      #                 "cost": [ { "timestamp": "...", "value": 1.23 } ] } ] }
      # i.e. one row per (group, timestamp) pair.
      #
      # Dimension columns are built DYNAMICALLY from GET /v2/billing/dimensions,
      # which is cheap and is not documented as counting against the 60 requests/day
      # budget on /v2/billing/costs. If that call fails we degrade to the static
      # fields only - `group` / `group_json` still expose every dimension, so a
      # dimensions outage never breaks a recipe.
      fields: lambda do |_connection, _config_fields, _object_definitions|
        reserved = %w[timestamp value cost_type granularity group group_json]

        dimension_columns = begin
          response = get('/v2/billing/dimensions')
          Array(response['data']).map do |dimension|
            next unless dimension.is_a?(Hash)

            # The dimension ID is the key CloudZero uses in a cost response `group`
            # hash and the value group_by expects - NOT the display name. This follows
            # the documented examples, which the hand-written fixtures in
            # spec/fixtures/vcr_cassettes mirror (id 'CloudProvider' <-> name
            # 'Cloud Provider', group key 'CloudProvider'); those fixtures were built
            # from the docs, not recorded from a live API. Keep this in step with the
            # `dimensions` pick list.
            key = dimension['id'].presence || dimension['name']
            next if key.blank?

            { name: key.to_s, label: (dimension['name'].presence || key).to_s,
              type: 'string', optional: true, hint: 'Group-by dimension value.' }
          end.compact.reject { |field| reserved.include?(field[:name]) }.uniq { |field| field[:name] }
        rescue StandardError
          []
        end

        group_field = { name: 'group', label: 'Group', type: 'object', optional: true,
                        hint: 'Raw dimension hash exactly as returned by the API.' }
        group_field[:properties] = dimension_columns if dimension_columns.present?

        [
          { name: 'timestamp', label: 'Timestamp', type: 'string', control_type: 'date_time',
            optional: true,
            hint: 'Start of the bucket, at the requested granularity. Results are ' \
                  'sorted by usage date ascending.' },
          { name: 'value', label: 'Cost value', type: 'number', control_type: 'number',
            optional: true, hint: 'Cost for this group in this bucket.' },
          { name: 'cost_type', label: 'Cost type', type: 'string', optional: true,
            hint: 'Cost type the row was queried with.' },
          { name: 'granularity', label: 'Granularity', type: 'string', optional: true,
            hint: 'Granularity the row was queried with.' },
          group_field,
          { name: 'group_json', label: 'Group (JSON)', type: 'string', optional: true,
            hint: 'The dimension hash serialised to JSON. Use this to reach ' \
                  'dimensions that were not enumerated as columns.' }
        ] + dimension_columns
      end
    },

    cbf_row: {
      # Common Bill Format row for
      # POST /v2/connections/billing/anycost/{connection_id}/billing_drops.
      # Field names are the literal slash-namespaced API keys so a row can be
      # sent through verbatim with no rename step. ALL CBF values are STRINGS.
      # Only these six columns appear in CloudZero's published CBF documentation;
      # anything else the user needs goes through `additional_columns`, which
      # normalize_cbf_row folds into the row as `name => value` pairs.
      # AnyCost Stream is a beta / rep-gated CloudZero feature.
      fields: lambda do |_connection, _config_fields, _object_definitions|
        [
          { name: 'lineitem/type', label: 'Line item type', type: 'string',
            control_type: 'select', optional: true,
            pick_list: [
              %w[Usage Usage],
              ['Committed use purchase', 'CommittedUsePurchase'],
              %w[Discount Discount]
            ],
            toggle_hint: 'Select line item type',
            toggle_field: {
              name: 'lineitem/type', label: 'Line item type', type: 'string',
              control_type: 'text', optional: true,
              toggle_hint: 'Use custom value',
              hint: 'One of Usage, CommittedUsePurchase or Discount.'
            },
            hint: 'One of Usage, CommittedUsePurchase or Discount.' },
          { name: 'resource/service', label: 'Service', type: 'string',
            control_type: 'text', optional: true,
            hint: 'Service the charge belongs to, e.g. AmazonS3. Optional - Discount ' \
                  'rows legitimately omit it.' },
          { name: 'resource/id', label: 'Resource ID', type: 'string',
            control_type: 'text', optional: true,
            hint: 'Identifier of the billed resource.' },
          { name: 'time/usage_start', label: 'Usage start', type: 'string',
            control_type: 'date_time', optional: true,
            hint: 'ISO8601 timestamp, e.g. 2024-09-16T13:00:00Z. Must fall inside ' \
                  'the month of the billing drop.' },
          { name: 'cost/cost', label: 'Cost', type: 'string', control_type: 'text',
            optional: true, hint: 'Decimal sent as a STRING, e.g. "12" or "12.34".' },
          { name: 'cost/discounted_cost', label: 'Discounted cost', type: 'string',
            control_type: 'text', optional: true,
            hint: 'Decimal sent as a STRING, e.g. "10.50".' },
          { name: 'additional_columns', label: 'Additional CBF columns', type: 'array',
            of: 'object', optional: true,
            hint: 'Extra CBF columns passed through verbatim. Use the exact ' \
                  'slash-namespaced column name and a string value.',
            properties: [
              { name: 'name', label: 'Column name', type: 'string', control_type: 'text',
                optional: true, hint: 'e.g. resource/account_id' },
              { name: 'value', label: 'Column value', type: 'string', control_type: 'text',
                optional: true, hint: 'Always a string in CBF.' }
            ] }
        ]
      end
    },

    dimension: {
      # GET /v2/billing/dimensions -> { "data": [ { id, name, type } ] }
      fields: lambda do |_connection, _config_fields, _object_definitions|
        [
          { name: 'id', label: 'ID', type: 'string', optional: true,
            hint: 'Use this value as a group_by entry and as a filters key. It is also ' \
                  'the key CloudZero uses in a cost response `group` hash.' },
          { name: 'name', label: 'Name', type: 'string', optional: true,
            hint: 'Human-readable label, which may differ from the ID.' },
          { name: 'type', label: 'Type', type: 'string', optional: true },
          { name: 'raw_json', label: 'Raw record (JSON)', type: 'string', optional: true,
            hint: 'Whole record serialised to JSON, for keys not modelled here.' }
        ]
      end
    },

    insight: {
      # GET /v2/insights and /v2/insights/{insight_id}.
      # Only `id` and `name` are documented for certain; the remaining pills are
      # best-effort readings of the OpenAPI document plus spec/fixtures, and are all
      # optional, so a missing key is simply nil rather than a recipe failure.
      fields: lambda do |_connection, _config_fields, _object_definitions|
        [
          { name: 'id', label: 'Insight ID', type: 'string', optional: true },
          { name: 'name', label: 'Name', type: 'string', optional: true },
          { name: 'description', label: 'Description', type: 'string', optional: true },
          { name: 'status', label: 'Status', type: 'string', optional: true },
          { name: 'category', label: 'Category', type: 'string', optional: true },
          { name: 'priority', label: 'Priority', type: 'string', optional: true },
          { name: 'effort', label: 'Effort', type: 'string', optional: true },
          { name: 'estimated_monthly_savings', label: 'Estimated monthly savings',
            type: 'number', control_type: 'number', optional: true },
          { name: 'estimated_savings', label: 'Estimated savings', type: 'number',
            control_type: 'number', optional: true },
          { name: 'currency', label: 'Currency', type: 'string', optional: true },
          { name: 'assignee', label: 'Assignee', type: 'string', optional: true },
          { name: 'created_by', label: 'Created by', type: 'string', optional: true },
          { name: 'created_at', label: 'Created at', type: 'string',
            control_type: 'date_time', optional: true },
          { name: 'updated_at', label: 'Updated at', type: 'string',
            control_type: 'date_time', optional: true,
            hint: 'Used as the polling high-water mark and part of the dedup key.' },
          { name: 'closed_at', label: 'Closed at', type: 'string',
            control_type: 'date_time', optional: true },
          { name: 'url', label: 'URL', type: 'string', control_type: 'url', optional: true },
          { name: 'tags', label: 'Tags', type: 'array', of: 'string', optional: true },
          { name: 'raw_json', label: 'Raw record (JSON)', type: 'string', optional: true,
            hint: 'Whole record serialised to JSON, for keys not modelled here.' }
        ]
      end
    },

    budget: {
      # GET /v2/budgets and /v2/budgets/{budget_id}.
      # Same caveat as `insight`: only id / name are documented for certain, everything
      # else is an optional best-effort pill.
      fields: lambda do |_connection, _config_fields, _object_definitions|
        [
          { name: 'id', label: 'Budget ID', type: 'string', optional: true },
          { name: 'name', label: 'Name', type: 'string', optional: true },
          { name: 'description', label: 'Description', type: 'string', optional: true },
          { name: 'status', label: 'Status', type: 'string', optional: true },
          { name: 'amount', label: 'Amount', type: 'number', control_type: 'number',
            optional: true },
          { name: 'actual_spend', label: 'Actual spend', type: 'number',
            control_type: 'number', optional: true },
          { name: 'forecasted_spend', label: 'Forecasted spend', type: 'number',
            control_type: 'number', optional: true },
          { name: 'currency', label: 'Currency', type: 'string', optional: true },
          { name: 'granularity', label: 'Granularity', type: 'string', optional: true,
            hint: 'Budget period granularity, e.g. monthly.' },
          { name: 'start_date', label: 'Start date', type: 'string',
            control_type: 'date', optional: true },
          { name: 'end_date', label: 'End date', type: 'string',
            control_type: 'date', optional: true },
          { name: 'cost_type', label: 'Cost type', type: 'string', optional: true },
          { name: 'owner', label: 'Owner', type: 'string', optional: true },
          { name: 'created_by', label: 'Created by', type: 'string', optional: true },
          { name: 'created_at', label: 'Created at', type: 'string',
            control_type: 'date_time', optional: true },
          { name: 'updated_at', label: 'Updated at', type: 'string',
            control_type: 'date_time', optional: true,
            hint: 'Used as the polling high-water mark and part of the dedup key.' },
          { name: 'thresholds', label: 'Thresholds', type: 'array', of: 'object',
            optional: true,
            properties: [
              { name: 'name', label: 'Name', type: 'string', optional: true },
              { name: 'percentage', label: 'Percentage', type: 'number',
                control_type: 'number', optional: true },
              { name: 'amount', label: 'Amount', type: 'number',
                control_type: 'number', optional: true },
              { name: 'type', label: 'Type', type: 'string', optional: true }
            ] },
          { name: 'filters_json', label: 'Filters (JSON)', type: 'string', optional: true,
            hint: 'Any dimension filters attached to the budget, serialised to JSON.' },
          { name: 'raw_json', label: 'Raw record (JSON)', type: 'string', optional: true,
            hint: 'Whole record serialised to JSON, for keys not modelled here.' }
        ]
      end
    },

    telemetry_record: {
      # Unit-metric telemetry record for POST /v1/telemetry/{stream_name}/records
      # and the /v1/telemetry/allocation/{stream_name}/{sum|replace|delete} calls.
      #
      # ASSUMPTION: the record BODY shape is not documented - only the endpoint paths
      # are. Field names below use CloudZero's hyphenated telemetry style
      # and every field is optional, so the schema tolerates both a different key set
      # and missing keys.
      #
      # `filter_entries` and `additional_properties` are DESIGN-TIME helpers, not wire
      # keys: normalize_telemetry_record folds them into { "filter": { name => [...] } }
      # and into top-level name => value pairs respectively. `id` and `raw_json` are
      # response-only and are stripped from any request payload.
      fields: lambda do |_connection, _config_fields, _object_definitions|
        [
          { name: 'id', label: 'Record ID', type: 'string', optional: true,
            hint: 'Present on responses only; ignored on requests.' },
          { name: 'telemetry-stream', label: 'Telemetry stream', type: 'string',
            control_type: 'text', optional: true,
            hint: 'Stream name. Usually taken from the URL path instead.' },
          { name: 'timestamp', label: 'Timestamp', type: 'string',
            control_type: 'date_time', optional: true,
            hint: 'ISO8601 start of the telemetry bucket, e.g. 2024-09-16T13:00:00Z.' },
          { name: 'granularity', label: 'Granularity', type: 'string',
            control_type: 'select', pick_list: 'granularities', optional: true,
            toggle_hint: 'Select granularity',
            toggle_field: {
              name: 'granularity', label: 'Granularity', type: 'string',
              control_type: 'text', optional: true, toggle_hint: 'Use custom value',
              hint: 'If the telemetry API expects a different spelling (for example ' \
                    'HOURLY), enter it here.'
            } },
          { name: 'element-name', label: 'Element name', type: 'string',
            control_type: 'text', optional: true,
            hint: 'The unit the metric is measured per, e.g. a customer or tenant.' },
          { name: 'value', label: 'Value', type: 'string', control_type: 'text',
            optional: true, hint: 'Decimal sent as a STRING, e.g. "12" or "3.5".' },
          { name: 'unit', label: 'Unit', type: 'string', control_type: 'text',
            optional: true },
          { name: 'filter_entries', label: 'Filters', type: 'array', of: 'object',
            optional: true,
            hint: 'Dimension filters scoping this record. Folded into the request ' \
                  'body as { "filter": { "&lt;name&gt;": [ "&lt;value&gt;", ... ] } }.',
            properties: [
              { name: 'name', label: 'Dimension', type: 'string', control_type: 'text',
                optional: true, hint: 'Dimension name, e.g. a custom dimension.' },
              { name: 'values', label: 'Values', type: 'array', of: 'string',
                optional: true }
            ] },
          { name: 'additional_properties', label: 'Additional properties', type: 'array',
            of: 'object', optional: true,
            hint: 'Any other key the telemetry API accepts, passed through verbatim.',
            properties: [
              { name: 'name', label: 'Key', type: 'string', control_type: 'text',
                optional: true },
              { name: 'value', label: 'Value', type: 'string', control_type: 'text',
                optional: true }
            ] },
          { name: 'raw_json', label: 'Raw record (JSON)', type: 'string', optional: true,
            hint: 'Whole record serialised to JSON, for keys not modelled here.' }
        ]
      end
    }
  },

  # ---------------------------------------------------------------------------
  # PICK LISTS
  # ---------------------------------------------------------------------------
  pick_lists: {

    # STATIC. Values are the exact lowercase strings the API accepts.
    granularities: lambda do |_connection|
      [
        %w[Hourly hourly],
        %w[Daily daily],
        %w[Weekly weekly],
        %w[Monthly monthly],
        %w[Yearly yearly]
      ]
    end,

    # STATIC. The seven cost_type values listed for /v2/billing/costs in CloudZero's
    # published spec.
    cost_types: lambda do |_connection|
      [
        ['Real cost', 'real_cost'],
        ['Billed cost', 'billed_cost'],
        ['Discounted cost', 'discounted_cost'],
        ['Amortized cost', 'amortized_cost'],
        ['Discounted amortized cost', 'discounted_amortized_cost'],
        ['Invoiced amortized cost', 'invoiced_amortized_cost'],
        ['On-demand cost', 'on_demand_cost']
      ]
    end,

    # STATIC. AnyCost billing drop operations. `sum` appends to the target month and is
    # the connector's default; `replace_hourly` OVERWRITES all existing data for that
    # month and is therefore opt-in only.
    anycost_operations: lambda do |_connection|
      [
        ['Sum - appends to existing data for the month (default)', 'sum'],
        ['Replace hourly - DELETES all existing data for the month', 'replace_hourly']
      ]
    end,

    # STATIC. Telemetry allocation operations, matching
    # POST /v1/telemetry/allocation/{stream_name}/{sum|replace}.
    allocation_operations: lambda do |_connection|
      [
        ['Sum (add to existing allocation)', 'sum'],
        ['Replace (overwrite existing allocation)', 'replace']
      ]
    end,

    # DYNAMIC, from GET /v2/billing/dimensions - a cheap endpoint that is not documented
    # as counting against the 60 requests/day budget on /v2/billing/costs.
    #
    # The dimension ID is the VALUE: it is the key that appears in the `group` hash of a
    # costs response, the value group_by expects, and the key expected inside the
    # JSON-encoded `filters` object. The name is only a display label and can differ
    # (fixtures show id 'CloudProvider' with name 'Cloud Provider'). Keep this in step
    # with the dynamic column builder in object_definitions['cost_row'].
    dimensions: lambda do |_connection|
      response = get('/v2/billing/dimensions')
                 .after_error_response(/.*/) do |code, body, _headers, message|
                   call(:handle_error, code, body, message)
                 end

      Array(response['data']).map do |dimension|
        next unless dimension.is_a?(Hash)

        value = dimension['id'].presence || dimension['name']
        next if value.blank?

        label = dimension['name'].presence || value
        label = "#{label} (#{value})" if label.to_s != value.to_s
        [label.to_s, value.to_s]
      end.compact.uniq(&:last)
    end
  }
}
