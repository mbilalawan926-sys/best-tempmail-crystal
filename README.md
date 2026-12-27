# best-tempmail for Crystal

Disposable email inboxes for automated tests. Create a throwaway address, wait for the
email, and get the verification code or the link to click. Standard library only.

```yaml
# shard.yml
development_dependencies:
  best_tempmail:
    github: mbilalawan926-sys/best-tempmail-crystal
    version: ~> 1.0
```

```crystal
require "best_tempmail"

client = BestTempmail::Client.new(api_key: ENV["BTM_API_KEY"]?)

client.with_inbox do |inbox|            # deleted afterwards, even if the block raises
  sign_up(inbox.address)
  code = client.wait_for_code(inbox.address, 60.seconds, subject: "verify")
end
```

Get a key at [best-tempmail.com/api](https://best-tempmail.com/api). Without one the free
tier applies.

## What the wait does right

- It looks at mail that **already arrived** before long-polling, so a fast email is never missed.
- With a filter it polls the listing instead, because the long poll cannot filter.
- The timeout is yours: it keeps waiting across as many 55-second polls as it takes.
- `wait_for_code` raises `ExtractionError` if the mail held no code, rather than returning "".

## Search

```crystal
client.list_messages(address, from: "github", subject: "verify", to: "+signup", body: "click",
  exclude_from: "newsletter", attachment_type: "pdf", has_code: true, order: "oldest", limit: 50)
```

An unknown option raises at once, so a typo cannot widen a search.

## Everything else

`create_inboxes`, `get_inbox`, `delete_inbox` (safe twice), `get_domains`, `get_message`,
`get_otp`, `get_links`, `download_attachment`, `wait_for_otp`, `wait_for_action_url`,
`get_usage`, and `BestTempmail.verify_webhook(secret, timestamp, signature, raw_body)`.
Errors: `ApiError` (`status`, `request_id`, `retry_after`, `not_found?`...),
`NoMessageError`, `ExtractionError`, `InvalidSignatureError`. The client never prints its key.

## Development

```bash
python3 spec/mock_server.py 8765 &
crystal spec
BTM_API_KEY=... crystal run examples/live_check.cr
```

MIT licensed.
