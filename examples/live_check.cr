# Checks this shard against the real API. Needs BTM_API_KEY. Exits 1 on any failure.
#   crystal run examples/live_check.cr
require "../src/best_tempmail"

key = ENV["BTM_API_KEY"]?.presence || abort("BTM_API_KEY is not set; refusing to run a live check that would test nothing.")
c = BestTempmail::Client.new(api_key: key)
fails = 0
check = ->(name : String, f : -> String) do
  begin
    d = f.call
    puts "PASS  #{name}#{d.empty? ? "" : "  (#{d})"}"
  rescue ex
    fails += 1
    puts "FAIL  #{name}: #{ex.message}"
  end
end

check.call("usage", ->{ "plan #{c.get_usage["plan"]?}" })
check.call("key not printable", ->{ raise "leaked" if c.to_s.includes?(key); "" })
a = c.create_inbox.address
check.call("create inbox", ->{ a })
check.call("domains", ->{ raise "empty" if c.get_domains.empty?; "" })
check.call("every filter accepted", ->{ c.list_messages(a, from: "a", to: "+x", has_code: true, order: "oldest", attachment_type: "pdf", limit: 5); "" })
check.call("filtered wait times out", ->{
  begin
    c.wait_for_message(a, 3.seconds, subject: "never")
    raise "no timeout"
  rescue BestTempmail::NoMessageError
    ""
  end
})
check.call("unfiltered wait honours 60s", ->{
  t = Time.monotonic
  begin
    c.wait_for_message(a, 60.seconds)
  rescue BestTempmail::NoMessageError
  end
  s = (Time.monotonic - t).total_seconds
  raise "gave up early" if s < 59
  "waited #{s.round(1)}s"
})
check.call("delete", ->{ c.delete_inbox(a); "" })
check.call("delete again", ->{ c.delete_inbox(a); "" })
puts fails > 0 ? "\n#{fails} FAILED" : "\nALL PASSED"
exit(fails > 0 ? 1 : 0)
