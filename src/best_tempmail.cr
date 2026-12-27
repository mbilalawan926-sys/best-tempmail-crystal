require "http/client"
require "json"
require "uri"
require "openssl/hmac"
require "base64"
require "crypto/subtle"

# Disposable email inboxes for automated tests. Standard library only.
#
# ```
# client = BestTempmail::Client.new(api_key: ENV["BTM_API_KEY"]?)
# client.with_inbox do |inbox|
#   sign_up(inbox.address)
#   code = client.wait_for_code(inbox.address, timeout: 60.seconds, subject: "verify")
# end
# ```
module BestTempmail
  VERSION          = "1.0.0"
  DEFAULT_BASE_URL = "https://api.best-tempmail.com/v1"
  MAX_SERVER_WAIT  = 50
  POLL_INTERVAL    = 2.seconds
  DEFAULT_BACKOFF  =  5 # seconds, when a 429 inside a wait gives no Retry-After
  MAX_BACKOFF      = 30 # a longer Retry-After is a real limit: raise it

  FILTERS = %w(from subject q to body exclude_from exclude_subject attachment_name attachment_type
    has_attachments has_code has_link since until)
  PAGING = %w(limit offset order)
  BOOLS  = %w(has_attachments has_code has_link)

  class Error < Exception; end

  # The server answered outside the 2xx range.
  class ApiError < Error
    getter status : Int32
    getter server_message : String
    getter request_id : String?
    getter upgrade : String?
    getter retry_after : Int32?

    def initialize(@status, @server_message, @request_id, @upgrade, @retry_after)
      s = "best-tempmail: #{@status}"
      s += ": #{@server_message}" unless @server_message.empty?
      s += " (retry after #{@retry_after}s)" if @retry_after
      s += " (see #{@upgrade})" if @upgrade
      s += " [request #{@request_id}]" if @request_id
      super(s)
    end

    def not_found?
      @status == 404
    end

    def rate_limited?
      @status == 429
    end

    def payment_required?
      @status == 402
    end

    def unauthorized?
      @status == 401
    end
  end

  # A wait expired with nothing matching.
  class NoMessageError < Error; end

  # The mail arrived but held no code (or no clear link).
  class ExtractionError < Error
    getter message_id : String
    getter confidence : String

    def initialize(text, @message_id, @confidence)
      super(text)
    end
  end

  class InvalidSignatureError < Error; end

  # A message summary from a listing.
  struct MessageSummary
    getter raw : JSON::Any

    def initialize(@raw); end

    def id : String
      @raw["id"]?.try(&.as_s?) || ""
    end

    def from : String
      @raw["from"]?.try(&.as_s?) || ""
    end

    def subject : String
      @raw["subject"]?.try(&.as_s?) || ""
    end

    def to : String
      @raw["to"]?.try(&.as_s?) || ""
    end

    def date : String?
      @raw["date"]?.try(&.as_s?)
    end

    def has_attachments? : Bool
      @raw["has_attachments"]?.try(&.as_bool?) || false
    end
  end

  struct Inbox
    getter raw : JSON::Any

    def initialize(@raw); end

    def address : String
      @raw["address"]?.try(&.as_s?) || ""
    end

    # "2026-11-17 14:03:38" is UTC.
    def expires_at : Time?
      @raw["expires_at"]?.try(&.as_s?).try { |s| Time.parse_utc(s, "%F %T") rescue nil }
    end

    def to_s(io)
      io << "Inbox(" << address << ")"
    end
  end

  class Client
    getter base_url : String
    @api_key : String?
    @request_timeout : Time::Span

    def initialize(api_key : String? = nil, base_url : String = DEFAULT_BASE_URL, @request_timeout : Time::Span = 90.seconds)
      @api_key = api_key.presence
      @base_url = base_url.rstrip('/')
    end

    # Never contains the key: spec output and CI logs are not private.
    def to_s(io)
      io << "BestTempmail::Client(" << @base_url << ", key=" << (@api_key ? "set" : "none") << ")"
    end

    def inspect(io)
      to_s(io)
    end

    def self.esc(value : String) : String
      String.build do |s|
        value.each_byte do |b|
          c = b.chr
          if c.ascii_alphanumeric? || c == '-' || c == '.' || c == '_' || c == '~'
            s << c
          else
            s << '%' << b.to_s(16, upcase: true).rjust(2, '0')
          end
        end
      end
    end

    # The plain HTTP layer.
    def request(method : String, path : String, query = [] of {String, String}, body : JSON::Any | Hash(String, JSON::Any) | Nil = nil) : HTTP::Client::Response
      url = @base_url + path
      url += "?" + query.map { |k, v| "#{Client.esc(k)}=#{Client.esc(v)}" }.join("&") unless query.empty?
      uri = URI.parse(url)
      headers = HTTP::Headers{"Accept" => "application/json", "User-Agent" => "best-tempmail-crystal/#{VERSION}"}
      headers["x-api-key"] = @api_key.not_nil! if @api_key
      payload = nil
      if body
        headers["Content-Type"] = "application/json"
        payload = body.to_json
      end
      res = begin
        HTTP::Client.new(uri) do |c|
          c.connect_timeout = 15.seconds
          c.read_timeout = @request_timeout
          c.exec(method, uri.request_target, headers, payload)
        end
      rescue ex : IO::Error | Socket::Error
        raise Error.new("best-tempmail: #{method} #{path}: #{ex.message}")
      end
      raise api_error(res) unless res.success?
      res
    end

    private def call(method, path, query = [] of {String, String}, body = nil) : JSON::Any
      res = request(method, path, query, body)
      return JSON::Any.new({} of String => JSON::Any) if res.body.strip.empty?
      JSON.parse(res.body)
    rescue ex : JSON::ParseException
      raise Error.new("best-tempmail: #{method} #{path} returned something that is not JSON")
    end

    private def api_error(res) : ApiError
      raw = res.body[0, 65536]? || ""
      p = (JSON.parse(raw) rescue nil)
      p = nil unless p && p.as_h?
      str = ->(k : String) { p.try(&.[k]?).try(&.as_s?).presence }
      msg = str.call("error") || str.call("message")
      unless msg
        msg = raw.strip
        msg = msg[0, 200] + "..." if msg.size > 200
      end
      ra = res.headers["Retry-After"]?.try(&.to_i?)
      ApiError.new(res.status_code, msg, str.call("request_id") || res.headers["X-Request-ID"]?, str.call("upgrade"), ra)
    end

    # ------------------------------------------------------------ inboxes

    def create_inbox(username : String? = nil, domain : String? = nil, lifetime_minutes : Int32? = nil) : Inbox
      body = {} of String => JSON::Any
      body["username"] = JSON::Any.new(username) if username.presence
      body["domain"] = JSON::Any.new(domain) if domain.presence
      body["lifetime_minutes"] = JSON::Any.new(lifetime_minutes.to_i64) if lifetime_minutes
      inbox = Inbox.new(call("POST", "/inboxes", body: body.empty? ? nil : body))
      raise Error.new("best-tempmail: inbox created but the response carried no address") if inbox.address.empty?
      inbox
    end

    def create_inboxes(count : Int32, domain : String? = nil) : JSON::Any
      raise ArgumentError.new("count must be between 1 and 50") unless 1 <= count <= 50
      body = {"count" => JSON::Any.new(count.to_i64)}
      body["domain"] = JSON::Any.new(domain) if domain
      call("POST", "/inboxes/bulk", body: body)
    end

    def get_inbox(address : String) : JSON::Any
      call("GET", "/inboxes/#{Client.esc(address)}")
    end

    # Deleting an inbox that is already gone is not an error.
    def delete_inbox(address : String) : Nil
      call("DELETE", "/inboxes/#{Client.esc(address)}")
    rescue ex : ApiError
      raise ex unless ex.not_found?
    end

    # Creates an inbox, yields it, and always deletes it afterwards. A failure
    # to tidy up never hides the block's own result.
    def with_inbox(username : String? = nil, domain : String? = nil)
      inbox = create_inbox(username, domain)
      begin
        yield inbox
      ensure
        begin
          delete_inbox(inbox.address)
        rescue
        end
      end
    end

    def get_domains : Array(String)
      call("GET", "/domains")["domains"]?.try(&.as_a?).try(&.compact_map(&.as_s?)) || [] of String
    end

    # ----------------------------------------------------------- messages

    private def build_query(opts, allowed) : Array({String, String})
      unknown = opts.keys.map(&.to_s) - allowed
      raise ArgumentError.new("unknown option(s): #{unknown.join(", ")}") unless unknown.empty?
      q = [] of {String, String}
      allowed.each do |k|
        next unless opts.has_key?(k)
        v = opts[k]
        next if v.nil?
        s = case v
            when Bool then v ? "true" : "false"
            when Time then v.to_utc.to_s("%FT%TZ")
            else           v.to_s
            end
        next if s.empty?
        if BOOLS.includes?(k) && !v.is_a?(Bool)
          raise ArgumentError.new("#{k} must be true or false")
        end
        case k
        when "limit"  then raise ArgumentError.new("limit must be between 1 and 200") unless (n = s.to_i?) && 1 <= n <= 200
        when "offset" then raise ArgumentError.new("offset must be between 0 and 5000") unless (n = s.to_i?) && 0 <= n <= 5000
        when "order"  then raise ArgumentError.new("order must be newest or oldest") unless {"newest", "oldest"}.includes?(s)
        end
        raise ArgumentError.new("#{k} is longer than 200 characters") if s.size > 200
        q << {k, s}
      end
      q
    end

    # Filters: from subject q to body exclude_from exclude_subject
    # attachment_name attachment_type has_attachments has_code has_link since
    # until. Paging: limit offset order.
    def list_messages(address : String, **opts) : JSON::Any
      opts_h = opts.to_h.transform_keys(&.to_s)
      call("GET", "/inboxes/#{Client.esc(address)}/messages", build_query(opts_h, PAGING + FILTERS))
    end

    def get_message(address : String, id : String) : JSON::Any
      call("GET", "/inboxes/#{Client.esc(address)}/messages/#{Client.esc(id)}")["message"]
    end

    def get_otp(address : String, id : String) : JSON::Any
      call("GET", "/inboxes/#{Client.esc(address)}/messages/#{Client.esc(id)}/otp")
    end

    def get_links(address : String, id : String) : JSON::Any
      call("GET", "/inboxes/#{Client.esc(address)}/messages/#{Client.esc(id)}/links")
    end

    def download_attachment(address : String, id : String, index : Int32) : Bytes
      raise ArgumentError.new("attachment index must not be negative") if index < 0
      request("GET", "/inboxes/#{Client.esc(address)}/messages/#{Client.esc(id)}/attachments/#{index}").body.to_slice
    end

    # -------------------------------------------------------------- waits

    # Looks at mail that ALREADY arrived before waiting: the long poll signals
    # mail arriving and cannot see a message that landed before the call.
    # With a filter it polls the listing, because the long poll cannot filter.
    # The timeout is the caller's, across as many requests as it takes.
    def wait_for_message(address : String, timeout : Time::Span = 60.seconds, **filters) : MessageSummary
      q = build_query(filters.to_h.transform_keys(&.to_s), FILTERS)
      filtered = !q.empty?
      q << {"limit", "1"}
      path = "/inboxes/#{Client.esc(address)}"
      start = Time.monotonic
      deadline = start + timeout

      first = busy_retry(deadline) { call("GET", "#{path}/messages", q) }
      list = first.try(&.["messages"]?.try(&.as_a?)) || [] of JSON::Any
      return MessageSummary.new(list.first) unless list.empty?

      while (left = deadline - Time.monotonic) > Time::Span.zero
        if filtered
          sleep(left < POLL_INTERVAL ? left : POLL_INTERVAL)
          page = busy_retry(deadline) { call("GET", "#{path}/messages", q) }
          list = page.try(&.["messages"]?.try(&.as_a?)) || [] of JSON::Any
          return MessageSummary.new(list.first) unless list.empty?
        else
          secs = left.total_seconds.ceil.to_i.clamp(1, MAX_SERVER_WAIT)
          w = busy_retry(deadline) { call("GET", "#{path}/wait", [{"timeout", secs.to_s}]) }
          next unless w
          if !(w["timed_out"]?.try(&.as_bool?) || false) && (m = w["message"]?) && m.as_h?
            return MessageSummary.new(m)
          end
        end
      end
      raise NoMessageError.new("best-tempmail: no matching message arrived at #{address} within #{(Time.monotonic - start).total_seconds.round(1)}s")
    end

    # A short 429 inside a wait (for example too many waits open on one key)
    # means "try again in a moment", not "give up". Longer limits still raise.
    # Returns nil after pausing when the server said it is busy.
    private def busy_retry(deadline : Time::Span, &) : JSON::Any?
      yield
    rescue e : ApiError
      pause = e.retry_after || DEFAULT_BACKOFF
      raise e unless e.status == 429 && pause <= MAX_BACKOFF
      left = deadline - Time.monotonic
      sleep(left < pause.seconds ? left : pause.seconds) if left > Time::Span.zero
      nil
    end

    def wait_for_otp(address : String, timeout : Time::Span = 60.seconds, **filters) : JSON::Any
      get_otp(address, wait_for_message(address, timeout, **filters).id)
    end

    # Raises ExtractionError rather than returning an empty code.
    def wait_for_code(address : String, timeout : Time::Span = 60.seconds, **filters) : String
      r = wait_for_otp(address, timeout, **filters)
      code = r["code"]?.try(&.as_s?)
      return code if code && !code.empty?
      mid = r["message_id"]?.try(&.as_s?) || ""
      raise ExtractionError.new("best-tempmail: message #{mid} arrived but no verification code could be extracted from it",
        mid, r["confidence"]?.try(&.as_s?) || "")
    end

    def wait_for_action_url(address : String, timeout : Time::Span = 60.seconds, **filters) : String
      l = get_links(address, wait_for_message(address, timeout, **filters).id)
      url = l["action_url"]?.try(&.as_s?)
      return url if url && !url.empty?
      mid = l["message_id"]?.try(&.as_s?) || ""
      raise ExtractionError.new("best-tempmail: message #{mid} arrived but no clear call-to-action link was found in it",
        mid, l["confidence"]?.try(&.as_s?) || "")
    end

    def get_usage : JSON::Any
      call("GET", "/usage")
    end

    def get_health : JSON::Any
      call("GET", "/health")
    end
  end

  # Verifies a webhook delivery. body MUST be the raw bytes as received.
  # A zero tolerance skips the replay check (tests only).
  def self.verify_webhook(secret : String, timestamp : String, signature : String, body : String, tolerance : Time::Span = 5.minutes) : JSON::Any
    raise ArgumentError.new("a signing secret is required") if secret.empty?
    raise InvalidSignatureError.new("best-tempmail: missing timestamp or signature") if timestamp.empty? || signature.empty?
    provided = (i = signature.index(',')) ? signature[(i + 1)..] : signature
    expected = Base64.strict_encode(OpenSSL::HMAC.digest(:sha256, secret, "#{timestamp}.#{body}"))
    unless expected.bytesize == provided.strip.bytesize && Crypto::Subtle.constant_time_compare(expected, provided.strip)
      raise InvalidSignatureError.new("best-tempmail: webhook signature does not match")
    end
    if tolerance > Time::Span.zero
      ts = timestamp.to_i64? || raise InvalidSignatureError.new("best-tempmail: timestamp is not a unix time")
      raise InvalidSignatureError.new("best-tempmail: timestamp outside the tolerance") if (Time.utc.to_unix - ts).abs > tolerance.total_seconds
    end
    JSON.parse(body)
  end
end
