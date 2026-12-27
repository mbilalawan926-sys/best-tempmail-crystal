require "spec"
require "../src/best_tempmail"

# Needs spec/mock_server.py running: python3 spec/mock_server.py 8765 &
MOCK = ENV["BTM_MOCK_URL"]? || "http://127.0.0.1:8765"
ADDR = "nepu+signup@linsal.site"
KEY  = "test-key-0000"

def reset(routes)
  HTTP::Client.post("#{MOCK}/__mock/reset", body: {routes: routes}.to_json)
end

def requests : Array(JSON::Any)
  JSON.parse(HTTP::Client.get("#{MOCK}/__mock/requests").body).as_a
end

def waited
  requests.count { |r| r["path"].as_s.ends_with?("/wait") }
end

def route(m, suffix, *responses)
  {method: m, path_suffix: suffix, responses: responses.to_a}
end

def summary
  {id: "m1", from: "Shop <no@shop.com>", subject: "Your code", date: "2026-12-27T10:00:00.000Z", has_attachments: false, to: ADDR}
end

def listing(msgs)
  {status: 200, json: {messages: msgs, has_more: false, scanned: msgs.size, scan_limit_reached: false}}
end

def client
  BestTempmail::Client.new(api_key: KEY, base_url: "#{MOCK}/v1")
end

EMPTY = [] of NamedTuple(id: String)

describe BestTempmail::Client do
  it "create_inbox sends no body when nothing is set, only set fields otherwise" do
    reset([route("POST", "/inboxes", {status: 201, json: {address: "a@b.site"}})])
    client.create_inbox.address.should eq "a@b.site"
    client.create_inbox(domain: "linsal.site", lifetime_minutes: 60)
    r = requests
    r[0]["body"].as_s.should eq ""
    JSON.parse(r[1]["body"].as_s).should eq JSON.parse(%({"domain":"linsal.site","lifetime_minutes":60}))
  end

  it "plus-addressed address survives the path" do
    reset([route("GET", "", {status: 200, json: {address: ADDR}})])
    client.get_inbox(ADDR)
    requests[0]["raw_path"].should eq "/v1/inboxes/nepu%2Bsignup%40linsal.site"
  end

  it "delete: 404 is success, 500 is not" do
    reset([route("DELETE", "", {status: 404, json: {error: "gone"}})])
    client.delete_inbox(ADDR)
    reset([route("DELETE", "", {status: 500, json: {error: "boom"}})])
    expect_raises(BestTempmail::ApiError) { client.delete_inbox(ADDR) }
  end

  it "with_inbox deletes even when the block raises" do
    reset([route("POST", "/inboxes", {status: 201, json: {address: ADDR}}), route("DELETE", "", {status: 200, json: {success: true}})])
    expect_raises(Exception, "test failed") { client.with_inbox { raise "test failed" } }
    requests.last["method"].should eq "DELETE"
  end

  it "list sends every filter and nothing else" do
    reset([route("GET", "/messages", listing(EMPTY))])
    client.list_messages(ADDR, limit: 20, offset: 40, order: "oldest", from: "github", subject: "verify", q: "confirm",
      to: "+signup", body: "click", exclude_from: "news", exclude_subject: "welcome", attachment_name: "invoice",
      attachment_type: "pdf", has_attachments: false, has_code: true, has_link: false,
      since: "2026-12-27T10:00:00Z", until: "2026-12-28T00:00:00Z")
    requests[0]["query"].should eq JSON.parse({limit: "20", offset: "40", order: "oldest", from: "github", subject: "verify",
                                               q: "confirm", to: "+signup", body: "click", exclude_from: "news", exclude_subject: "welcome",
                                               attachment_name: "invoice", attachment_type: "pdf", has_attachments: "false", has_code: "true",
                                               has_link: "false", since: "2026-12-27T10:00:00Z", until: "2026-12-28T00:00:00Z"}.to_json)
    expect_raises(ArgumentError, /frmo/) { client.list_messages(ADDR, frmo: "typo") }
    expect_raises(ArgumentError, /limit/) { client.list_messages(ADDR, limit: 0) }
  end

  it "get_message reads the nested message and attachment shape" do
    reset([route("GET", "/m1", {status: 200, json: {success: true, message: {id: "m1", text: "hi",
                                                                             attachments: [{index: 0, filename: "a.pdf", mime: "application/pdf", size: 1234, downloadable: false, requires_plan: "pro"}]}}})])
    m = client.get_message(ADDR, "m1")
    m["text"].as_s.should eq "hi"
    m["attachments"][0]["mime"].as_s.should eq "application/pdf"
  end

  refuse = ->(msgs : Array(NamedTuple(id: String, from: String, subject: String, date: String, has_attachments: Bool, to: String)) | Array(NamedTuple(id: String))) do
    reset([route("GET", "/wait", {status: 500, text: "this mock refuses the long poll"}),
           route("GET", "/otp", {status: 200, json: {message_id: "m1", code: "482913", confidence: "high"}}),
           route("GET", "/messages", listing(msgs))])
  end

  it "guard: the mock really refuses the long poll" do
    refuse.call(EMPTY)
    expect_raises(BestTempmail::ApiError) { client.wait_for_message(ADDR, 1.seconds) }
  end

  it "wait_for_message finds mail that had already arrived" do
    refuse.call([summary])
    client.wait_for_message(ADDR, 5.seconds).id.should eq "m1"
    waited.should eq 0
  end

  it "wait_for_code finds mail that had already arrived" do
    refuse.call([summary])
    client.wait_for_code(ADDR, 5.seconds).should eq "482913"
    waited.should eq 0
  end

  it "unfiltered wait long-polls when the inbox is empty" do
    reset([route("GET", "/wait", {status: 200, json: {message: summary}}), route("GET", "/messages", listing(EMPTY))])
    client.wait_for_message(ADDR, 5.seconds).id.should eq "m1"
    requests.find! { |r| r["path"].as_s.ends_with?("/wait") }["query"]["timeout"].as_s.should eq "5"
  end

  it "filtered wait never long-polls" do
    reset([route("GET", "/wait", {status: 500, text: "no"}), route("GET", "/messages", listing(EMPTY), listing([summary]))])
    client.wait_for_message(ADDR, 10.seconds, subject: "code", has_code: true).id.should eq "m1"
    last = requests.last
    last["query"]["subject"].as_s.should eq "code"
    last["query"]["has_code"].as_s.should eq "true"
    last["query"]["limit"].as_s.should eq "1"
    waited.should eq 0
  end

  it "honours the timeout across several long polls" do
    reset([route("GET", "/wait", {status: 200, json: {message: nil, timed_out: true}}), route("GET", "/messages", listing(EMPTY))])
    t = Time.monotonic
    expect_raises(BestTempmail::NoMessageError) { client.wait_for_message(ADDR, 2.5.seconds) }
    (Time.monotonic - t).should be >= 2.4.seconds
    waited.should be > 1
  end

  it "pauses and keeps waiting on a short 429, raises a long one" do
    reset([route("GET", "/wait",
      {status: 429, json: {error: "Too many concurrent wait requests."}, headers: {"Retry-After" => "1"}},
      {status: 200, json: {message: summary}}),
           route("GET", "/messages", listing(EMPTY))])
    t = Time.monotonic
    client.wait_for_message(ADDR, 10.seconds).id.should eq "m1"
    (Time.monotonic - t).should be >= 0.9.seconds
    waited.should eq 2
    reset([route("GET", "/wait", {status: 429, json: {error: "Daily limit reached."}, headers: {"Retry-After" => "3600"}}),
           route("GET", "/messages", listing(EMPTY))])
    t = Time.monotonic
    ex = expect_raises(BestTempmail::ApiError) { client.wait_for_message(ADDR, 10.seconds) }
    ex.status.should eq 429
    (Time.monotonic - t).should be < 2.seconds
  end

  it "wait_for_code raises when no code could be extracted" do
    reset([route("GET", "/otp", {status: 200, json: {message_id: "m1", code: nil, confidence: "none"}}),
           route("GET", "/messages", listing([summary]))])
    ex = expect_raises(BestTempmail::ExtractionError) { client.wait_for_code(ADDR, 2.seconds) }
    ex.message_id.should eq "m1"
  end

  it "API error carries status, message, request id and retry-after" do
    reset([route("GET", "/usage", {status: 429, json: {error: "Slow down.", request_id: "req_1"}, headers: {"Retry-After" => "30"}})])
    ex = expect_raises(BestTempmail::ApiError) { client.get_usage }
    ex.rate_limited?.should be_true
    ex.retry_after.should eq 30
    ex.request_id.should eq "req_1"
    ex.message.not_nil!.should contain "429: Slow down."
    reset([route("GET", "/health", {status: 502, text: "<html>Bad Gateway</html>", headers: {"X-Request-ID" => "edge-9"}})])
    ex = expect_raises(BestTempmail::ApiError) { client.get_health }
    ex.message.not_nil!.should contain "Bad Gateway"
    ex.request_id.should eq "edge-9"
  end

  it "sends the key, keyless sends none, the key is never printable" do
    reset([route("GET", "/usage", {status: 200, json: {plan: "free"}})])
    client.get_usage
    BestTempmail::Client.new(base_url: "#{MOCK}/v1").get_usage
    r = requests
    r[0]["headers"]["x-api-key"].as_s.should eq KEY
    r[1]["headers"]["x-api-key"]?.should be_nil
    r[0]["headers"]["user-agent"].as_s.should start_with "best-tempmail-crystal/"
    client.to_s.should_not contain KEY
    client.inspect.should_not contain KEY
  end

  it "verifies webhook signatures" do
    body = %({"event":"message.received","timestamp":1766829600,"address":"a@b.site","message":{"id":"m1","subject":"Hi"}})
    sig = "v1,EQb7/NtzC0YwoxYyuSJqowVb4/YJYDvErWCVykNThJM="
    BestTempmail.verify_webhook("whsec_test", "1766829600", sig, body, Time::Span.zero)["message"]["subject"].as_s.should eq "Hi"
    expect_raises(BestTempmail::InvalidSignatureError) { BestTempmail.verify_webhook("whsec_test", "1766829600", sig, body.sub("Hi", "Ho"), Time::Span.zero) }
    expect_raises(BestTempmail::InvalidSignatureError) { BestTempmail.verify_webhook("whsec_test", "1766829600", sig, body) }
    expect_raises(BestTempmail::InvalidSignatureError) { BestTempmail.verify_webhook("other", "1766829600", sig, body, Time::Span.zero) }
  end
end
