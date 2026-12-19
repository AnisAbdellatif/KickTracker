# kick_tracker

A website that tracks the stats of a chosen set of Kick channels over time:
viewers, airtime, hours watched, followers, chat activity, subs and Kicks,
and the figures derived from them. The model is sites like Streams Charts,
limited to channels we pick: a handful at first, able to grow to hundreds or
low thousands.

The one thing that decides whether this is any good: **history only exists
from the moment we start recording it.** Kick serves the present, never the
past, and webhook events we miss are gone for good. The collector has to run
continuously and without gaps from day one; the website is the easy part.

---

## 1. Authorization

- **Public stats of any channel need no permission from the channel owner.**
  We register one app with Kick and use an **app access token**
  (OAuth client-credentials grant, `id.kick.com`). Only we are involved.
- The same app token can **subscribe to webhook events for any channel** by
  passing `broadcaster_user_id` (the docs: app tokens "have full permission";
  a user token needs the `events:subscribe` scope and only covers its own
  channel).
- A **user access token** (authorization code + PKCE, the owner logs in and
  approves scopes) is only needed to act for someone (send chat, moderate,
  edit the channel) or to read private data. Nothing in this project needs it
  unless we later add private metrics.

## 2. Where the data comes from

Four sources, each used for what only it does well. The full reference of
what is known about each (fields, quirks, what production has received)
is [KICK.md](KICK.md); this section is the part the design rests on.

### 2.1 Official public API: polling

`https://api.kick.com/public/v1`, documented, app token.

- `GET /users/livestreams` (replaces the deprecated `/public/v1/livestreams`):
  `viewer_count`, `started_at`, `title` (`stream_title` in kicksdk's parsed shape),
  category, `language_code` (`language`), tags, mature flag, thumbnail,
  broadcaster `profile_picture`. Up to **100 channels per request**
  (`user_id` repeated; `Viewers` batches at 50). No `channel_id` (comes from v2).
  For category rankings later: `GET /public/v2/livestreams` (cursor-paginated,
  no sort).
- `GET /channels`: slug, broadcaster id, title, category, `stream` (is_live,
  viewer_count, start time, language, tags), description, banner, and
  **subscriber counts** (`active_subscribers_count`,
  `active_gifted_subscribers_count`, `canceled_subscribers_count`). Up to
  **50 per request**, by id or by slug (not mixed). **No follower count.**
- Back off on 429.

Observed in the recordings (2026-09-24, `sim/recordings/`):

- **`viewer_count` changes about once a minute** (median 61s between
  changes, shortest 46s, over 40 polls at 15s). Polling every 15s saw each
  value about four times, so viewers are polled **every 60s** (§3.1): peaks
  and averages can't be finer than Kick's own refresh anyway.
- **Subscriber counts are filled for a channel that hasn't authorized us**
  (real non-zero values with the app token). `stream.key` and `stream.url`
  are empty strings.
- **An unknown slug fails the whole request** with 400 `Invalid request`, not
  an empty result. Slugs are checked one at a time when a channel is added;
  batched calls use broadcaster ids.
- **Offline** `/livestreams` answers 200 `{"data": [], "message": "OK"}`.
- **No rate-limit headers** in any response; the limits stay unknown.
- App tokens last **60 days** (`expires_in` 5 184 000).
- The API lags the real end of a stream by a few seconds: live 3s after
  `ended_at`, empty 19s after.

### 2.2 Official webhooks: events

`POST /public/v1/events/subscriptions` with the app token and
`broadcaster_user_id`, one subscription per channel per event type.

| Event | Gives | Used for |
|---|---|---|
| `livestream.status.updated` | `is_live`, title, `started_at`, `ended_at` | Stream start and end, within seconds |
| `livestream.metadata.updated` | title, language, category | Title and category changes |
| `channel.followed` | each new follow | Exact gross follows (no totals, no unfollows) |
| `channel.subscription.new` | subscriber, duration, expiry | New subs |
| `channel.subscription.renewal` | subscriber, duration, expiry | Resubs, months subbed |
| `channel.subscription.gifts` | gifter (may be anonymous), giftees | Gifted subs |
| `kicks.gifted` | sender, amount, gift type and tier | Kicks |
| `moderation.banned` | bans and timeouts | Not tracked; must be tolerated |
| `channel.reward.redemption.updated` | channel-point redemptions | Not tracked; must be tolerated |
| `chat.message.sent` | every chat message | Not used for now, see §2.4 |

These ten are every event type Kick documents. Captured so far:
`livestream.status.updated`, `livestream.metadata.updated` and
`channel.followed`. The rest are still to record (§16); the simulator
produces all of them, the unrecorded ones from Kick's documented field
lists rather than from a recording.

- Limits: 10 000 subscriptions per event type per app; `chat.message.sent`
  is capped at 1 000 for apps Kick hasn't verified.
- No viewer-count event and **no raid or host event**.
- Requires a **public HTTPS endpoint**, **signature verification** against
  Kick's public key, and **idempotent handling** (the same event can arrive
  twice; key on Kick's message id). The endpoint is the **ingress** (§8), not
  the app.
- Delivery headers: `Kick-Event-Message-Id` (ULID), `Kick-Event-Subscription-Id`,
  `Kick-Event-Signature` (base64), `Kick-Event-Message-Timestamp` (RFC 3339),
  `Kick-Event-Type`, `Kick-Event-Version`. The signature covers
  `message_id.timestamp.raw_body`, signed with Kick's private key.
- "If an app's webhook continually fails to process an event for over a day,
  Kick automatically unsubscribes the app from that event." Retries are
  implied but not documented (§16).
- **Webhooks we miss are lost.** Stream state and metadata can be recovered
  by polling (§2.1); subs, gifts, Kicks and follows cannot. Ingress downtime
  is recorded as a coverage gap (§12).
- Local development needs a tunnel (cloudflared or ngrok) so Kick can reach
  the ingress.

Observed in the recordings (2026-09-24):

- **All 9 event types were accepted with the app token** for a channel that
  hasn't authorized us (`livestream.*`, `channel.followed`,
  `channel.subscription.*`, `kicks.gifted`, `moderation.banned`,
  `channel.reward.redemption.updated`). Deliveries seen so far: follows,
  status, metadata; subs, gifts and Kicks not observed yet.
- **Start and end are the same event type**, `livestream.status.updated`:
  start has `is_live: true, ended_at: null`, end has `is_live: false` and
  `ended_at`. Both carry the same `started_at`, and it is **string-identical
  to `/livestreams`' `started_at`** (`YYYY-MM-DDTHH:MM:SSZ`, second
  precision). Stream length = `ended_at − started_at`.
- The `title` in status events is the title **at that moment** (the end event
  had the changed title), so status events are not a source of title changes.
- **`livestream.metadata.updated` is a full snapshot** (title, language,
  `has_mature_content`, category), sent whenever any of them changes; which
  field changed is found by comparing with the previous snapshot. The
  category appears **twice**, as `category` and `Category`, with the same
  value; we read the lowercase one.
- **`livestream.metadata.updated` and `channel.followed` carry no timestamp**
  in the body; when it happened comes from `Kick-Event-Message-Timestamp`
  (`...Z`, second precision).
- **Delivery is fast**: 0.2–0.9s after Kick's timestamp; the end event arrived
  5s after `ended_at`. Every delivery's signature verified.

### 2.3 Private v2 API: follower totals only

`https://kick.com/api/v2/channels/<slug>`, Kick's own frontend API (the one
KickPlus uses). The only source of the **total follower count**
(`followers_count`).

- Tested with a plain `curl` from a home machine: **200**, with a
  `followers_count` for a test channel matching what Streams Charts showed.
- Undocumented, can change, and Cloudflare is often stricter with datacenter
  IPs: **test from the VPS before relying on it**.
- Light use only: one channel per request, every 15 min while live and once a
  day offline (§3).
- Read `followers_count`, `id` (`kick_channel_id`), and `chatroom.id` (the only
  source of the ids chat needs), and discard the rest. The response also
  carries a `playback_url` with a signed token; it is never stored or logged.
- Isolated in its own module so it can be replaced. Failures are gaps, never
  zeros; `channel.followed` keeps counting gross follows meanwhile.
- Observed (2026-09-24): 200 with `followers_count` from a home machine; the
  datacenter test is still open. The response repeats the channel id under
  `chatroom.chatable_id`. `followers_count` came as a **number in one
  recording and a string in another**: parse both.

### 2.3b Other undocumented website endpoints (probed)

The community list fb-sean/kick-website-endpoints documents Kick's website
API. Same status as v2: undocumented, can change, a grey area under Kick's
terms; used only isolated and optional, failures are gaps. `mix
record.probe` requested each read-only candidate once for one live channel
(2026-09-24, from a home machine, no auth unless noted):

| Endpoint | Result | Use |
|---|---|---|
| `api.kick.com/channels/:id/followers-count` | 404 (by user id and by channel id) | Gone |
| `api.kick.com/private/v0/channels/:id/viewer-count` | 404 | Gone |
| `api.kick.com/private/v1/channels/{slug}` | **200** | **Possible v2 replacement for the follower total** (below) |
| `api.kick.com/private/v1/livestreams` | 200: all of Kick's live streams, sorted by viewers, 20 per page, cursor | Rankings; the official `/livestreams` (sorts by viewers, 100 per page) is preferred |
| `kick.com/current-viewers?ids[]=` | 200: `[{livestream_id, viewers, show_view_count}]` | Several streams' viewers in one call; not needed while the public API works |
| `kick.com/api/v2/channels/{slug}/leaderboards` | 200: top gifters all time (10), month (10), week (5) | **Partial gift history from before tracking**; a cross-check for our gift counts |
| `kick.com/api/v2/channels/{slug}/videos` | 200: the last ~27 days of streams (14 here) | **Airtime history from before tracking** (below) |
| `kick.com/api/v1/channels/{slug}` | 200 (51 KB): same past streams under `previous_livestreams`, `followersCount` equal to v2's | Alternative to the two above |
| `kick.com/api/v2/channels/{slug}/clips` | 200: clips with `view_count`, `likes_count`, cursor | A later clips feature |
| `kick.com/api/v2/channels/{slug}/livestream` | 200: live stream details, `viewers` | Not needed |
| `kick.com/api/v2/channels/{slug}/chatroom` | 200: chat settings (followers-only, slow mode…) | Maybe later, as context on chat activity |
| `kick.com/api/v2/channels/{slug}/subscribers/last` | 401 (needs a login) | Not usable |
| `…/videos/latest`, `private/v1/channels/{slug}/clips` | 404 | Gone |

What that means:

- **`private/v1/channels/{slug}` as a follower source.** It answers on
  `api.kick.com` without auth, so it may avoid v2's Cloudflare risk from a
  server. But its count was **0.06% higher than v2's** at almost the same
  moment (v1 and v2 agreed exactly), and it uses **opaque string ids**
  (`channel_…`, `user_…`), not Kick's numeric ids. So: a channel's follower
  history comes from **one source only**, never mixed. The probe from the
  VPS decides which (§16).
- **Past streams (`videos`)**: start time, `duration` in **milliseconds**,
  title, categories, VOD views, for about the last month. `viewer_count` is
  **0 for every finished stream**: no viewer history. When a channel is
  added, about a month of airtime and category history could be imported,
  marked as imported, never mixed with observed data. Not planned yet.
- **Leaderboards** are top lists, not every gift, so they can't become a
  full history; they're for display and checking.

### 2.4 The realtime chat feed: chat, raids and hosts (unofficial)

The feed kick.com's own chat uses, read through kicksdk (`Kicksdk.Realtime`;
KICK.md §6): Kick's **Centrifugo** server since 2026-10-13, Pusher before
(`ws-us2.pusher.com`, app key `32cbd69e4b950bf97679`, gone since).

- Ask where the chat is served (`POST
  web.kick.com/api/v1/realtime/channels/<channel id>/chat/connection`, or
  `…/connection` before the channel id is known), get a guest token for a
  client id we make up (`…/auth/connection`, 45 minutes, refreshed for the
  same id), open the websocket with `Origin: https://kick.com` (any other
  Origin is refused, 403), connect, subscribe. No account; works from a
  server.
- Feeds, as Kick's page joins them: `chatrooms.<chatroom id>.v2` (chat,
  moderation, hosts arriving), `chatrooms.<id>`, `chatroom_<id>`, and with
  the channel id `channel.<id>` (hosts leaving, live/offline) and
  `channel_<id>` (Kicks). `private-…` feeds need a user and are refused.
- Inside each publication is Kick's own event, unchanged from Pusher days:
  a name and its `data` as a JSON string.
- `App\Events\ChatMessageEvent` carries `sender.id` and `sender.username`;
  `type` `message` or `reply`, a reply carrying
  `metadata.original_message` (id, content) and `metadata.original_sender`
  (id, username), plus `thread_parent_id`. Message ids are UUIDs. Times end
  in `+00:00`.
- **The server's first frames can arrive in the same read as the upgrade
  response** (seen over Pusher): a client must process those bytes.
- Hosts (Kick's raids), seen in production and the sandbox's real-Kick mode
  (2026-09-26, 4 hosts, fixtures in
  `fixtures/pusher/20260926T203429Z-pusher__*.jsonl`):
  `App\Events\StreamHostEvent` in the receiving channel's
  `chatrooms.<id>.v2`, carrying `chatroom_id`, `host_username` (a username,
  not a slug or id), `number_viewers` and `optional_message` (free text,
  may be null); `App\Events\ChatMoveToSupportedChannelEvent` on the
  hosting channel's `channel.<id>`, carrying the hosted channel's `slug`
  and a `hosted` object (`slug`, `username`, `viewers_count`, picture,
  thumbnail, category) plus the whole hosting `channel` (with its playback
  URL and livestream). Both counts were the hosting channel's own viewers.
  Neither carries a time. Half a second apart for a host between two
  tracked channels.
- Chat stays here rather than on the chat webhook: a webhook is one HTTP
  request per message, heavy on busy channels, and capped at 1 000 channels
  for an unverified app. The webhook is the official fallback if the feed
  stops.
- Unofficial: Kick can change it at any time, as it did on 2026-10-13; the
  fix belongs in kicksdk. Everything else keeps collecting if it stops.

## 3. What we track

### 3.1 While a channel is live

| What | How | Cadence |
|---|---|---|
| Stream start and end | `livestream.status.updated`; Kick's own `started_at` / `ended_at` | Event |
| Viewers | `GET /livestreams`, batched | **Every 60s** (Kick refreshes about every 60s, §2.1) |
| Title changes | `livestream.metadata.updated` (+ compared on each poll) | Event |
| Category changes | `livestream.metadata.updated` (+ compared on each poll) | Event |
| Active chatters | unique senders per minute, per user (§12) | **Per minute** |
| Hosts and raids | chat feed events | Event |
| Followers (total) | v2 `followers_count` | **Every 15 min**, plus **at stream start and end** |
| Subscribers (active, gifted, cancelled) | `GET /channels` (the safety-net poll) | **Every 5 min** |
| Follows | `channel.followed` | Event |
| Subs, resubs, gifted subs | `channel.subscription.*` | Event |
| Kicks | `kicks.gifted` | Event |

### 3.2 While offline

| What | How | Cadence |
|---|---|---|
| Followers (total) | v2 `followers_count` | **Once a day** |
| Subscribers (active, gifted, cancelled) | `GET /channels` (the safety-net poll) | **Every 5 min** |
| Going live | `livestream.status.updated` | Event |
| Safety-net poll | `GET /channels`, batched, all channels | Every 5 min |
| Follows, subs, gifts, Kicks | webhooks | Event |

### 3.3 Stream identity

- **Start:** Kick's `started_at`. **End:** Kick's `ended_at`, or the last live
  reading if the event was missed (accurate to 60s).
- **Kick sends no livestream id**: neither `livestream.status.updated` nor
  `GET /livestreams` carries one. A stream is identified by
  **`(channel_id, started_at)`**, Kick's own start time, which both the
  webhook and the poll report. A brief disconnect Kick treats as the same
  stream keeps its `started_at` and stays one stream; a new `started_at`
  starts a new one. v2's livestream id may be stored as an extra, never
  relied on.
- **Confirmed on real data**: the start event, the end event and the API
  poll all reported the identical `started_at` string for the same stream.
- The 60s poll opens or closes streams whose webhooks were missed.
- The rules (`Metrics.Sessionizer`, pure, property-tested for arrival
  order): Kick's end event always wins, and a stream it closed never
  reopens (the API lists a stream for ~20s after it ends). Without it, a
  stream ends at its **latest live evidence**, which only ever moves later.
  A newer `started_at` closes the previous stream. A poll must miss the
  channel for **90s** after the last evidence before it counts as offline
  (the API lags; a start event can come before the API lists the stream).
  A stream closed from polling that is seen live again reopens.
- Only the collection writes streams and their changes: the shadow's
  backfill copies readings and chat into streams it finds, never a
  stream (§10.5).

### 3.4 Chat windows are chosen at read time

Unique chatters don't add up: someone who writes in minutes 1, 2 and 3 is
1+1+1 = 3 in per-minute counts but 1 over the three minutes. So chat is kept
at two levels of detail (§12.3):

- **per minute per chatter** (`chat_minute_users`, kept 90 days): any window
  inside a stream is one `COUNT(DISTINCT user_id)` over that stream's rows:
  active chatters per 5, 10, 15 minutes, or rolling (like KickPlus).
- **per stream per chatter** (`chat_stream_users`, kept): unique chatters per
  stream, day, month; returning vs new; overlap between channels; top
  chatters.

Windows inside a stream only read one stream's rows; everything over days or
months reads the per-stream table, 20–50× smaller. The 90-day limit on the
per-minute table loses no long-term statistic.

## 4. Metrics

### 4.1 Read directly

| Metric | Source |
|---|---|
| Live / offline, start and end time | webhook, poll as backup |
| Viewers | public API, every 60s |
| Title, category, language, tags | webhook + public API |
| Follower total | v2 |
| Subscriber totals (active, gifted, cancelled) | public API `/channels` |
| Follows | webhook |
| Subs, resubs, gifted subs, Kicks | webhooks |
| Chat messages (sender, time) | chat feed |
| Hosts and raids | chat feed |

### 4.2 Derived from raw facts

Kick provides none of these; each is computed from the raw tables (§12) and
can be recomputed if a formula changes.

| Metric | How |
|---|---|
| Airtime, number of streams, active days | stream start and end |
| Average viewers | mean of viewer samples while live |
| Peak viewers | highest sample (60s resolution, Kick's own refresh rate) |
| Hours watched | Σ viewers × min(Δt, 75s) |
| Viewer curve per stream | the raw samples |
| Viewers / hours watched / time per category | samples grouped by the category they carry |
| Title and category impact | viewer samples around change events |
| Follower gain (per stream, period) | follower totals at start and end; gross follows from webhook |
| Subscriber growth, gifted share, cancellations | subscriber samples over time |
| Active chatters (any window), messages, unique chatters | chat minutes |
| Engagement rate | chatters ÷ viewers |
| New vs returning chatters, overlap between channels | chat minutes across streams and channels |
| Subs, gifted subs, Kicks per stream, day, hour watched | support events |
| Top gifters and supporters | support events |
| Raid impact | viewer samples around raid events |
| Day-of-week analysis, lifetime totals, rankings | the above, grouped |

All of these cover only the period since we started tracking a channel.

### 4.3 With limits

- **Subscriber totals** come from `/channels` every 5 minutes (active,
  gifted, cancelled), so they're known at that resolution; who subscribed,
  and when exactly, comes only from the webhook events we received.
- **Revenue:** Kicks and subs have known prices, so money figures are
  possible, but only as labeled **estimates** (Kick's cut, regional pricing).

### 4.4 Not obtainable from Kick

- **Audience demographics** (country, gender, age, interests): Kick doesn't
  publish them. Only an estimation model could give these.
- **Personal facts** (real name, birthday, city, business email): not in any
  API. Manual entry only, if wanted at all.

## 5. Reference: how Streams Charts does it

From one channel's page on streamscharts.com (behind Cloudflare, so
read from screenshots):

- **Snapshot data:** live status, title, category, current viewers, followers
  (26K), partner badge, language.
- **Computed from their sampling:** 30-day airtime (119h 5m), average viewers
  (612; 619 lifetime), peak viewers (18K on 04 Oct 2025), hours watched per
  category (39 907 in Just Chatting, 94.7% of HW), per-stream averages and
  viewer sparklines, day-of-week breakdown, lifetime airtime (2 588h) and
  active days (588), follower gain per stream (best stream +348).
- **Multistreaming:** the Kick channel is matched to a YouTube channel and
  both are sampled; a manual or heuristic link.
- **Not from Kick:** the audience block (top country, gender, age range,
  with locked percentages) is modeled; the "About" block (real name, birthday, age,
  business email, socials) is crowd-sourced or entered by the streamer (it has
  an Edit button).
- **Not real data:** the "growth by week" chart is labeled
  "DEMO · SAMPLE DATA" and starts in 2020, before Kick existed (end of 2022).
  Hours watched / peak / follower gain showing 0 next to 612 average viewers
  and 119h airtime are locked free-tier values, not zeros.
- Their numbers never quite match other analytics sites because each only
  knows what its own sampling saw.

## 6. Scale and load

Estimates, not measurements: ~4h of streaming per channel per day, about 20%
of channels live at any moment, ~20 unique chatters per minute and ~300
unique chatters per stream on average, no chat text stored.

| | 10 channels | 100 channels | 1 000 channels |
|---|---|---|---|
| Viewer rows/day (60s) | ~2.5k | ~25k | ~250k |
| Chat minute × chatter rows/day (kept 90 days) | ~50k | ~500k | ~5M |
| Chat stream × chatter rows/day (kept) | ~3k | ~30k | ~300k |
| Stored after the first year, compressed | ~0.1 GB | ~1 GB | ~10 GB |
| Open chat websockets | 10 | 100 | 1 000 |
| Chat messages/s at peak | ~5–50 | ~50–500 | ~500–5 000 |
| Viewer polls (public API) | 1 req / min | 1 req / min | ~4 req / min |
| Safety-net polls | 1 req / 5 min | 2 req / 5 min | 20 req / 5 min |
| v2 follower requests | < 1 / min | ~1–2 / min | ~15 / min |
| Webhook subscriptions | ~80 | ~800 | ~8 000 (limit 10 000 per type) |

- Everything fits on one small server.
- Per-minute chatter rows are the largest table; the 90-day retention caps
  them. After that, growth is mostly viewer samples and per-stream chatters.
- If distinct counts ever get slow, mergeable counters (HyperLogLog, roaring
  bitmaps) or a ClickHouse copy of the raw tables (§12.1) are the next steps.
- v2 is one request per channel; spread over time, never in bursts.

## 7. Why Elixir / Phoenix

Compared against Go and Bun (Node-style):

| | Elixir / Phoenix | Go | Bun |
|---|---|---|---|
| One worker per channel | Supervised process, built in | Goroutine, supervision written by hand | Objects on one shared event loop |
| One channel fails | Only its process restarts | A panic kills the program unless every goroutine recovers | An uncaught error can stop every channel |
| One busy channel | Scheduler shares CPU fairly | Uses all cores | Blocks every channel |
| Many websockets | Excellent | Excellent | Good |
| CPU throughput | Moderate, enough here | Best | Good, one core by default |
| Live updates to the browser | LiveView + PubSub, nothing extra | Hand-written SSE/websockets + separate frontend | Collector and Next.js need a relay (LISTEN/NOTIFY, Redis) |
| More than one server | Built-in clustering (libcluster, Horde) | Shard the channel list by hand | Shard by hand |
| Background jobs | Oban (Postgres), mature | Hand-rolled | Hand-rolled or BullMQ + Redis |
| Queue consumption | Broadway, with an official RabbitMQ producer | Libraries, hand-wired | Libraries, hand-wired |
| Deployment | `mix release` | One static binary | Container, web on Node |
| Ramp-up | Steepest (OTP) | Moderate | Lowest |
| Codebases | 1 | 1–2 | 2 runtimes |

The problem (many long-lived connections, per-channel state, must never
silently stop, live dashboards) is what the BEAM was built for, and Phoenix
covers the website in the same project. The cost is learning OTP.

## 8. Architecture: ingress, queue, app

The outside world pushes, the queue holds, the app pulls.

```
                 INGRESS  (replaceable; redundancy lives here)
Kick ──webhook──▶ receiver(s) ──publish──▶ RabbitMQ
                  - verify signature         exchange kick.events
                  - wrap in envelope         queue    kick_tracker.events (quorum)
                  - spool to disk if the
                    queue is unreachable
                                                  │ consume
                 APP  (unchanged whatever the ingress is)
                                                  ▼
                  Broadway consumer ──▶ webhook_events (DB, permanent) ──▶ processing
                  - re-verify signature
                  - ack only after the DB commit
```

- The app's **only** view of pushed data is the queue. Who received the
  events, how many receivers there are and where they run is a deployment
  choice, changed without touching the app.
- The app needs **no public endpoint**: it connects out to RabbitMQ. Only the
  ingress faces the internet.
- Data the app fetches itself (polling, v2, the chat feed) does not go through the
  queue; there is nothing to buffer.
- `SubscriptionSync` registers the **ingress URL** with Kick. For the app it
  is a config value, nothing more.

### 8.1 The envelope (the contract)

Every ingress produces exactly this, as the message body (JSON). The full
definition, transport properties and versioning rules are in
[`contracts/envelope.md`](contracts/envelope.md), with a JSON schema.

```json
{
  "envelope_version": 1,
  "message_id": "01J…",        // Kick-Event-Message-Id (the dedup key)
  "subscription_id": "01J…",   // Kick-Event-Subscription-Id
  "event_type": "livestream.status.updated",   // Kick-Event-Type
  "event_version": "1",        // Kick-Event-Version
  "sent_at": "…",              // Kick-Event-Message-Timestamp, verbatim
  "signature": "…",            // Kick-Event-Signature
  "body": "<raw request body, byte for byte>",
  "received_at": "…",          // ingress clock, RFC 3339 UTC, microseconds
  "receiver": "vps-a/1"
}
```

`message_id`, `sent_at` and `body` are copied exactly, since together they
are the signed text (`message_id.sent_at.body`, RSA SHA-256 PKCS#1 v1.5).
A body that isn't valid UTF-8 travels as `body_base64` instead. The
envelope's own `envelope_version` is separate from Kick's `event_version`.

AMQP properties: `message_id` = Kick's message id, `type` = event type,
`delivery_mode` = persistent, routing key = event type.

The raw body and signature travel with it, so the app verifies again and
trusts neither the queue nor the ingress. Every ingress has a test
producing envelopes that validate against the schema.

### 8.2 What the app may assume, and nothing more

1. **At-least-once delivery.** Any event can arrive more than once; the app
   ignores repeats by `message_id`.
2. **No ordering.** "Offline" can arrive before the "online" it follows. The
   app uses the event's own timestamps and the stream's `started_at`, never arrival
   order.
3. **Ack after commit.** A message is acknowledged only once the app has
   saved it. A crash before that means redelivery.
4. **Short queue retention.** The queue is a buffer, not a record.
   `webhook_events` in the app's database is the permanent record, and every
   metric can be recomputed from it.

Any ingress and queue that honor these can replace the current ones. On the
app side only the Broadway producer and its config change.

### 8.3 RabbitMQ setup

- **Exchange** `kick.events`, type `topic`, durable. Routing key = event
  type (`livestream.status.updated`, `kicks.gifted`, …).
- **Queue** `kick_tracker.events`, **quorum queue** (replicated when the
  broker is clustered, durable on disk), bound with `#`. Other consumers
  (analytics, experiments) can later bind their own queues to the same
  exchange without affecting this one.
- **Dead letters:** exchange `kick.events.dlx` → queue `kick_tracker.events.dead`.
  A message goes there after the quorum queue's `x-delivery-limit` (e.g. 10)
  or when the app rejects it: undecodable, wrongly signed (after checking
  again with a freshly fetched key), or refused by the database for a
  reason in the message itself (a constraint, a value Postgres can't
  hold). A database that can't take writes for a while (connection lost,
  SQLSTATE classes 08, 53, 57 and 58, serialization failures and
  deadlocks, a read-only transaction during a failover, a lock timeout)
  is waited out with the messages unacknowledged, and a key fetch that
  doesn't finish in time requeues the message: neither sends a good event
  to the dead-letter queue. Dead letters are inspected and replayed by
  hand, never dropped silently.
- **Publisher confirms** on the receiver side: a receiver answers Kick 200
  only after RabbitMQ confirms the message, or after it is written to the
  local spool.
- **No built-in deduplication:** two receivers may publish the same event;
  the app's unique `message_id` makes it harmless.
- **Separate users:** receivers may only publish to `kick.events`; the app may
  only consume from `kick_tracker.events`.
- Management plugin on, reachable only over the private network.

### 8.4 Ingress: the self-hosted receiver

A small, separate Elixir app (Bandit + Plug + the `amqp` client), deployed on
its own and rarely changed:

1. Read the raw body and the `Kick-Event-*` headers.
2. Verify the signature with Kick's public key. Reject if invalid.
3. Build the envelope.
4. Publish with confirms. If RabbitMQ is unreachable or doesn't confirm in
   time, append to the **local spool** (SQLite on the receiver's own disk).
5. Answer 200.

A forwarder in the same app drains the spool into RabbitMQ when it is
reachable again. It needs only Kick's **public** key and publish-only
RabbitMQ credentials: no app secret, no database access.

**Built** (2026-09-24, `ingress/receiver`), with two details the plan
didn't have:

- Returns of unroutable messages are registered with the Erlang RabbitMQ
  client directly. Through the `amqp` library's `Basic.return/2` they are
  relayed by another process and arrive *after* the confirm, so an
  unroutable message looked delivered; directly, the return is always in
  the mailbox first (200 of 200 in a test).
- A failed signature refetches Kick's key once, at most once a minute, in
  case Kick rotated it, without letting bad requests hammer Kick's API.
  The fetch runs in the background and the key is read from memory, so a
  slow Kick API never holds up other deliveries; the failed one waits at
  most 3s for a different key.

Hardened after an audit (2026-09-24):

- **Bounded waits.** The confirm wait is `CONFIRM_TIMEOUT_MS` (5s by
  default; the Erlang client reads a bare number as *seconds*, so it is
  passed as milliseconds explicitly), and a delivery waits at most that
  plus 1s for the publisher before it is spooled. Requests whose caller
  already gave up are not published. While the broker blocks publishers (a
  memory or disk alarm) deliveries are spooled at once.
- **One connection.** Losing the connection or channel tears both down
  and schedules a single reconnect (exponential backoff with jitter);
  monitors of older connections are ignored. A test kills the connection
  repeatedly and counts the broker's connections by name.
- **Health never waits on RabbitMQ.** `/health` reads the connection state
  from memory. It answers 503 when RabbitMQ has been unreachable for more
  than `HEALTH_BROKER_GRACE_S` (30s) **and** the peer receiver
  (`PEER_HEALTH_URL`, polled in the background) says it can publish: Caddy
  (`lb_policy first`) then sends deliveries to the peer. If neither can
  reach RabbitMQ, both stay healthy and spool: refusing would turn a broker
  outage into lost webhooks. The spool has no hard cap; past
  `SPOOL_WARN_BYTES` `/health` reports `spool_over_limit`.
- **Headers checked.** `event_type`, `subscription_id` and `event_version`
  are not covered by Kick's signature (only `message_id`, `sent_at` and the
  body are), so the receiver checks every header against the envelope
  schema's limits and answers 400 to one that breaks them. A delivery whose
  signed `sent_at` is older than `MAX_EVENT_AGE_S` (3 days: Kick retries
  for about a day) is refused with 400, so an old captured delivery can't
  be replayed. The trust boundary is in `contracts/envelope.md`.

A live run (fake Kick → receiver → RabbitMQ, with RabbitMQ stopped
mid-way) delivered every event: the ones sent during the outage were
spooled, answered 200, and forwarded when the broker came back; every
envelope re-verified against the fake Kick's key. Deliveries arrived out
of order, as the contract (§8.2) warns.

Later ingress options (same envelope, same exchange or an equivalent queue):
a Cloudflare Worker, managed RabbitMQ (CloudAMQP: no app change at all), or
another queue with its own Broadway producer.

## 9. Tech stack

| Part | Choice | Why |
|---|---|---|
| Language / runtime | **Elixir** (1.18+) on **OTP 27+** | Supervised processes, fault isolation, fair scheduling, runs for months. |
| Web | **Phoenix + LiveView** | Same codebase as the collector; pages subscribe to live readings over PubSub. |
| Queue | **RabbitMQ** (quorum queues, publisher confirms, dead-lettering) | Mature, runs on the BEAM, official Broadway producer; managed options exist (CloudAMQP). |
| Queue consumer | **Broadway** + **broadway_rabbitmq** | Batching, acks, back-pressure, concurrency; the queue is a swappable producer. |
| Receiver | **Bandit + Plug + amqp**, **SQLite** spool (exqlite) | Tiny, separate, rarely redeployed. |
| Collector journal | **SQLite** (exqlite), one file per collector | Collection outlives the database: writes wait on local disk (§10.2). |
| Kick | **kicksdk** (sans-I/O, a Rust core as a precompiled NIF) | Builds every request to Kick, reads every answer, speaks the chat feed's protocol; one place to fix when Kick changes (decisions.md, "Kick through kicksdk"). |
| HTTP client | **Req** | Sends kicksdk's requests: public API, v2, token and chat endpoints. Retries and backoff built in. |
| Chat websocket | **Mint.WebSocket** inside our own GenServer, driving kicksdk's session | Maintained, the process owns the connection, reconnect logic is ours. |
| JSON | **Jason** (or OTP's `:json`) | Chat frames, API bodies, envelopes. |
| Database | **PostgreSQL + TimescaleDB**, one database | Hypertables, continuous aggregates, compression, retention, plain SQL. Self-hosted (see §12.1). |
| DB access | **Ecto + Postgrex** | Schemas, migrations; Timescale features via `execute` in migrations. |
| Background jobs | **Oban** | Subscription management, event processing retries, rollups, transfers; queues run on the leading collector. |
| Clustering | **DNSCluster**, Erlang distribution | Joins every app node (web and collectors, found by a shared DNS name, one cookie from the secrets) so PubSub carries live readings to the pages. |
| Charts | **Apache ECharts** through one LiveView hook, loaded only where needed | Bands, markers, linked zoom, heatmaps, sampling in one library (§13.7). |
| Styling | **Tailwind** (Phoenix default), logical properties, dark + light themes | RTL-ready, one set of tokens for UI and charts. |
| Admin auth | Session tokens on phx.gen.auth's model, PBKDF2 (OTP `:crypto`) + TOTP (RFC 6238), no public sign-up | Admins invite admins. |
| Caching | A small ETS cache (`KickTracker.Cache`) in `web`; HTTP caching of `/data/v1` JSON (ETag, `Cache-Control`) at Caddy / Cloudflare | History never changes; serve it once. |
| i18n | **Gettext**, English first | Translation-ready (Arabic, French later). |
| Observability | **Telemetry + Phoenix LiveDashboard**, **Oban Web**, RabbitMQ management UI, admin health page | Process counts, memory, per-channel health, queue depth, job failures. |
| Hosting | **Docker Compose** on a VPS + **Caddy** for HTTPS | Each role and the receiver are separate services. |

## 10. App process design

The app is one codebase started in one of two **roles**, chosen by `ROLE`
at boot. Each role is its own service, deployed on its own.

| Role | Runs | Redeployed |
|---|---|---|
| `collector` | The journal, the leader election and, on the leading node, the sources, channel processes, chat sockets, Broadway consumer and Oban queues | When tracking logic changes: the standby is updated and takes over, the old leader stays on the previous build (§10.1) |
| `web` | Public site, admin interface, `/data/v1` JSON, alert checks | Often |

The receiver is **not** a role of the app; it is the ingress (§8.4).

```
collector
KickTracker.Supervisor (one_for_one, 20 restarts / 60s)
├─ KickTracker.Repo
├─ Phoenix.PubSub                  (+ DNSCluster, shared with web)
├─ Oban                            queues start paused; run only on the leader
└─ Collector.Supervisor (one_for_one, 50 / 60s)
    ├─ Collector.Status            in-memory health, for the endpoint and heartbeat
    ├─ Collector.Journal           every write on local disk first (SQLite)
    ├─ Collector.Writer            journal -> Postgres, exactly once, with backoff
    ├─ Collector.Tracked           the tracked channels, cached (and kept in the journal)
    ├─ Collector.Slot              where Collection runs while this node leads
    ├─ Collector.Leader            the lease: collect or stand by
    ├─ Collector.Heartbeat         this node's row in collector_nodes, every 10s
    └─ Collector.StatusPlug        GET /healthz, /status on a loopback port
         Collector.Collection (while leading; restarted by the Leader with backoff)
         ├─ Tracking.Registry
         ├─ Collector.Tasks        Task.Supervisor for the sources' requests
         ├─ Kick.PublicKey, Kick.Token
         ├─ Tracking.ChannelsSupervisor
         │   └─ Tracking.ChannelSup          one per channel (rest_for_one; temporary)
         │       ├─ Tracking.ChannelServer   state, stream sessions, writes, broadcasts
         │       └─ Tracking.ChatSocket      chat feed connection for this chatroom
         ├─ Tracking.Manager       a ChannelSup per tracked channel, resynced every minute;
         │                         quarantines one that keeps crashing
         ├─ SourceRunner(Viewers), SourceRunner(Subscribers), SourceRunner(Followers)
         └─ Events.Consumer        Broadway pipeline on kick_tracker.events

web
KickTracker.Supervisor
├─ KickTracker.Repo
├─ Phoenix.PubSub
├─ Oban                            inserts jobs, runs none
├─ Kick.Token                      for the admin's lookups
├─ KickTracker.Cache               query cache for aggregates (ETS, TTL)
├─ Alerts.Ticker                   checks alerts every minute (§18.2)
└─ KickTrackerWeb.Endpoint         public site, /admin, /data/v1; read-only against
                                   collected data, writes admin tables (§13.8)
```

### 10.1 Collection that doesn't stop

History only exists from the moment we record it, so the collector is
built to keep collecting through deploys, crashes and outages of what it
depends on. The web role can restart freely.

- **Two collectors** run (`collector-a`, `collector-b`), each with its own
  journal volume. One **leads** and collects; the other **stands by**. The
  lease is a Postgres advisory lock held on the Leader's own connection,
  plus a `collector_lease` row with an **epoch** raised at every change of
  holder; `collector_terms` records each holder's term and why it ended.
- **A standby takes over** (it checks every second; rules in
  `Collector.Lease`, pure, on the database's clock):
  - at once when the leader released the lease on a clean stop (a deploy);
  - at once when the lock is free and the database did **not** restart
    since the leader's last heartbeat: the leader's session ended, it
    crashed or was killed (about a second);
  - when the leader holds the lock but has been silent for 6s (frozen, or
    cut off with a half-open connection that TCP could take hours to
    notice): the standby ends the leader's session, then takes over (about
    7s);
  - after a database restart, only if the leader hasn't taken its lock back
    within 10s.
  A collector restarting takes its own lease back at once.
- **The leader** heartbeats every second. Superseded, or finding the lock
  taken by another node, it stops collecting at once. The database merely
  unreachable, it keeps collecting into its journal.
- **Fencing**: every write carries the epoch it was made under; a write
  made by an older holder after a newer one started is dropped by the
  Writer, so a moment of overlap can't double chat counts.
- **Watchdog**: leading, if the viewers source hasn't completed a cycle in
  5 minutes, the collection tree is restarted. The tree giving up (too
  many crashes) is restarted with a backoff (1s to 60s); nothing in
  collection can take the node down.
- **Deploys** update only the standby, wait for it to be healthy, then
  switch collection to it (the leader restarts in place on its own build,
  and its clean stop hands over); the old leader stays on the previous
  build as the standby, so a rollback is switching back (§15.3). Oban queues run only on the leader, so jobs that write
  collected data run where collection runs.
- **Health**: each collector answers `/healthz` and `/status` on its own
  loopback port (the container healthcheck; the deploy script reads which
  one leads) and writes a `collector_nodes` row every 10s, which the health
  page and the alerts read from the web role (§18.2). The row carries the
  commit its image was built from (`BUILD_SHA`, passed by CI), so the
  health page shows which build collects and which one stands by as the
  rollback.

Scope: this protects collection on one VPS. For the VPS itself going,
there is the shadow collector on another machine (§10.5).

### 10.2 Writes go through a local journal

Every write the collector makes (samples, streams, changes, chat minutes,
coverage, usernames, processed marks, learnt channel ids and slugs) is an
**operation** (`Collector.Ops`) appended to a local SQLite journal
(`synchronous=FULL`) and applied to Postgres by the **Writer**:

- In batches, oldest first, one transaction per batch, which also moves
  this journal's high-water mark (`collector_journal_marks`): **exactly
  once**, even if the process dies between the commit and the journal
  delete. A batch with chat minutes first takes those channels' chat
  locks, with nothing else locked: the shadow's backfill copies a
  channel's minutes under the same lock (§10.5).
- The database away (refused, restarting, a lock timeout during a
  migration) is waited out with backoff up to 30s; nothing is lost, and a
  collector restarted meanwhile finds its journal where it left it.
- A write that can never apply is found by retrying the batch one write at
  a time and **set aside** (`buried`), so it can't block the others; the
  count shows on the health page and raises an alert.
- Operations name streams by their natural key `(channel, started_at)`,
  never by id, so they can be made without the database.
- On shutdown the Writer keeps writing for up to 15s after collection has
  stopped and the lease is released; what is left waits for the next start.

The journal also keeps snapshots: the tracked channels (`Collector.Tracked`
falls back on them) and each channel's stream state. A `ChannelServer`
starting within the same term (writes may still be in the journal), or
while the database can't be read, starts from its snapshot; otherwise the
database is the truth. So a collector can start, and collect, during a
database outage.

### 10.3 Sources

A **source** (`Collector.Source`, a behaviour) says what to ask Kick, how
to ask it and what the answer means; the `SourceRunner` does the rest the
same way for all of them: a steady cadence (a cycle that overruns is
followed at once, never overlapped), requests in tasks with the source's
concurrency and deadline, crashes isolated to the unit, **coverage
recorded by outcome** (for what was written; an answer whose meaning
couldn't be recorded is a gap), writes journaled, status reported. A
runner restarted keeps the previous one's cadence (when each cycle
started is kept in the journal), so restarts can't turn into a burst of
requests. Adding a data source is one module.

- **Viewers**: every **60s**, `GET /livestreams` for **every** tracked
  channel, 50 per request, 4 at a time, 40s deadline; each `ChannelServer`
  gets `{:reading, data, at}`, or `:offline` when a request that succeeded
  didn't list it. Polling all channels (not only the live ones) notices a
  missed start within a minute. At the end of each cycle, one aggregated
  broadcast for the home page (§13.5). Coverage source `api`, recorded by
  each `ChannelServer` for the reading it handled: a reading no process
  was there to handle (restarting, quarantined) is a gap.
- **Subscribers**: every **5 min**, `GET /channels` for subscriber totals
  and slug renames. Coverage source `subscribers`, only for the channels
  whose totals were in the answer. A rename onto a slug another tracked
  channel still holds here moves the slug: Kick answers by id, so the
  other one is stale and keeps a placeholder (`<old slug>~<id>`, logged as
  an error) until Kick reports its new slug.
- **Followers**: v2 `followers_count`, every 15 min per live channel, daily
  per offline channel, and on request (stream start and end, a channel
  just added, from anywhere through the `FollowerPoll` job); one request at
  a time, three per 15s cycle, so v2 never sees a burst. A channel whose
  readings keep failing (Cloudflare, a 404 after a rename) backs off: 10
  minutes after the first failure, doubling up to 6 hours, reset by a
  success; the failures are kept in the journal across restarts. Requests
  (stream start and end) are always served. Also learns the chatroom id.
  Coverage source `followers`.

If a request fails, nothing is written for it: a missing reading is a gap,
never "offline" and never zero. A 429 waits Kick's `retry-after`, capped at
10s. The app token is replaced ahead of expiry; a failed refresh keeps the
old one and retries every minute.

### 10.4 Processes

**Events.Consumer** (Broadway)
- Decodes the envelope and **re-verifies the signature**. Bad or undecodable
  messages are rejected to the dead-letter queue.
- In one transaction per batch: inserts into `webhook_events`
  (`ON CONFLICT (message_id) DO NOTHING`) and, for newly inserted rows,
  writes the facts that need no channel state: `follows` and
  `support_events`. RabbitMQ is its buffer: with the database away, a
  batch waits and retries holding its messages unacknowledged.
- Then acks. Only after the commit.
- Stream status and metadata events are handed to the channel's
  `ChannelServer` after the commit. If it is down or restarting, the event
  stays unprocessed in `webhook_events` (`processed_at` null); the
  `ChannelServer` picks up unprocessed events for its channel when it starts,
  and `ProcessEvents` hands over anything still waiting after 2 minutes.

**ChannelServer** (one per channel)
- Starts from the channel's row as it is then (`Collector.Tracked`), not
  as it was when the channel was first started, and reloads its streams
  (or its journal snapshot, §10.2); row changes (an id learnt, a rename)
  reach it as the changed fields only, so an older copy of the row can't
  undo them.
- Holds live/offline, the open stream, the current title and category, and
  this minute's chatters (`user_id -> messages`).
- Feeds status events and readings to the pure `Sessionizer`, which decides
  when a stream opens, closes or reopens (keyed on `(channel_id,
  started_at)`, rules in §3.3), and journals what it decides; asks the
  followers source for a reading at start and end.
- On a reading: a viewer sample carrying the current category.
- On a metadata event or a changed title/category in a reading: a stream
  change (not recorded when the stream already had that value). A
  metadata event arriving while no stream is open is held for the next
  stream only if it came at most 5 minutes before that stream's start;
  an older one is dropped (it described an earlier stream, or none). Held
  in memory (and in the journal snapshot); lost with a restart outside the
  lease term, which the poll repairs (first values from the next reading).
  A stream closed from polling that reopens continues its change log.
- When a stream becomes the open one, the chat minutes already written
  with no stream that fall inside it (a start learnt late) are given to
  it, and their chatters added to `chat_stream_users`.
- Every minute: the minute's chat to `chat_minutes` (counts),
  `chat_minute_users` and `chat_stream_users`, so a crash loses at most a
  minute of chat.
- An event whose handling raises is logged, reported and marked processed:
  one bad payload can't crash the channel in a loop; it stays in
  `webhook_events` to be replayed once fixed. Events handed over at start
  are counted in the journal: one that took the process down 3 starts in
  a row is set aside the same way.
- Broadcasts readings and events on `"channel:<id>"` for LiveView pages.

**ChatSocket** (one per channel)
- Connects to Kick's chat feed through kicksdk (§2.4): asks where the
  chat is served and for a guest token, opens the websocket, and drives a
  `Kicksdk.Realtime.Session` (which subscribes the chat's feeds, answers
  Kick's pings, refreshes the token and closes a quiet line). Reconnects
  if the upgrade doesn't complete within 15s. Waits until the chatroom id
  is known (from v2); a channel id learnt later connects again with the
  channel's feeds.
- Sends `{:chat, message}` (sender, id, time) to its `ChannelServer`, the
  two host events with their data as sent (stored raw in `channel_events`
  until a parser is written from real ones), and the names of other events
  it doesn't know. No message text is kept.
- Reconnects, never giving up, each time as a new client (new client id
  and guest token): after an ordinary drop with exponential backoff (1s
  up to 30s, with jitter), reset only after a connection stayed up for a
  minute; after a terminal close (Kick refusing this client as it was: a
  token, a limit, a ban) after kicksdk's long wait, 5 minutes rising to
  30 for terminal closes in a row, until the chat feed subscribes again
  (KICK.md §6.1). Kick asking to subscribe again (an unsubscribe coded
  2500-2999) keeps the connection; the session resubscribes. It records chat
  coverage when connected and disconnected: disconnected at once,
  connected through the `ChannelServer`, which journals each such mark in
  the same write as the chat counts it vouches for (the mark's time plus
  a minute), so counts that are lost (a crash, a journal write that
  fails) never stay covered. A chatroom id that changes
  moves it to the new chatroom.
- `rest_for_one`: if the `ChannelServer` restarts, the socket restarts with
  it (from the row as it is then); if only the socket crashes, the
  channel's state is untouched.

**Manager** and channel isolation
- Starts a `ChannelSup` per tracked channel (`:temporary`). One whose
  processes keep crashing gives up on its own, without spending the
  restarts of the supervisor all channels share; the Manager quarantines
  it (logged as an error, shown in the collector's status) and starts it
  again after 1 minute, doubling with each failure in a row up to an
  hour; 10 minutes of running starts the count over.

**Oban jobs** (on the leader; each with a time limit)
- `SubscriptionSync`: makes Kick's webhook subscriptions match the tracked
  channel list (the seven event types we read); subscribes new channels,
  removes dropped ones and duplicates, and **restores subscriptions Kick
  cancelled** after a long failure. Where deliveries go (the ingress URL)
  is set once in the Kick app's settings, not per subscription.
- `ProcessEvents`: hands over status/metadata events still unprocessed
  after a while.
- `FollowerPoll`: passes a reading request to the followers source.
- `Alerts` (its own queue), rollups, transfers, privacy and channel
  deletions, reprocessing. A channel deletion first deactivates it, stops
  its processes and waits for them, and writes out the journal; a write
  for it still on its way after the delete is dropped by the Writer.

**Adding or removing a channel** = insert or deactivate the row, start or stop
its `ChannelSup`, sync its webhook subscriptions. No redeploy.

### 10.5 The shadow collector

An independent collector on a second machine (the shadow machine, §15.2),
with **its own database**, collecting the same channels **all the time**:
viewers, subscriber and follower totals, chat. It shares nothing with the
primary side but a private network link, so it keeps collecting through
anything that stops the main VPS, and there is no takeover: it was
already running.

- **Mode**: the same image, `COLLECTOR_MODE=shadow`, one collector with
  its own lease (no standby: a deploy replaces it in place, and its few
  seconds down only matter during an outage of the main VPS). No webhook consumer and no
  subscription management (webhooks are the receivers', and a backup
  receiver on the same machine spools them, §15.2); no site; its own jobs
  only.
- **Channel list and removals** come from the primary's database every
  minute (`Workers.ShadowSync`, a read-only user). When it can't be read,
  the shadow keeps its last list, keeps collecting, and notifies after 5
  minutes (the primary's alerts may be down with it). Removal requests are
  carried out on the shadow's copy too.
- **Backfill**: every 5 minutes the primary side reads the shadow's
  database (`Workers.Backfill`, a read-only user) and, per channel and
  source over the last 7 days, fills the primary's holes from it
  (`Collector.BackfillPlan`, pure):
  - **Holes** are found in the primary's own coverage only (periods with
    `collector IS NULL`, each vouching for its end plus the source's pad:
    API and chat 60s, subscribers 300s, followers 900s). Periods imported
    from the shadow never close a hole, so a pass can't hide a hole from
    the next one, and `Coverage.mark` never extends an imported period.
  - **What may be filled** is a hole, inside the time the shadow vouched
    for (its own coverage, padded the same way), that has **settled**:
    before now minus a settle time (polls 120s, chat 240s), and before
    any collector may still write there: the oldest write waiting in the
    primary's journal (the leader's `Journal.pending`), and for every
    other collector heard from in the last day, its oldest pending write
    at its last heartbeat, or that heartbeat when its journal was empty.
    A journal its heartbeat couldn't ask holds everything back. When the
    leader's own journal can't be asked, chat waits and the polls fill
    closed holes only. A collector silent for a day is taken as gone, its
    journal lost (replayed after all, it would double chat copied
    meanwhile); one with no row can't be counted. Every positive-length
    piece is kept: no minimum.
  - **Streams are the collection's alone.** The backfill never inserts,
    ends, reopens or changes a stream, copies no title or category
    change, and writes nothing as `Collector.Ops` (whose reading and chat
    operations record the stream they name): each channel's process
    holds its streams' state in memory, and a second writer behind it
    can't be kept in step with it. A viewer reading is copied **only
    into a stream the primary already has** (the same `started_at`); one
    of a stream it lacks is left out, with no coverage, so it stays a
    hole, is looked at again on every pass of the 7 days, and is copied
    once the collection has recorded the stream (from Kick's events,
    replayed ones too, or by seeing it live). What waits is counted
    (`skipped` in the pass's summary and on the shadow's row) and logged
    when the number changes. So a mistake in the backfill can leave a
    hole, never a stream that isn't one or a channel live that isn't.
    The price, against copying the shadow's streams:
    - a stream the collection never learns of (it ran inside an outage,
      and neither its start nor its end event reached us) stays unknown,
      and its readings and chat minutes uncopied;
    - a stream's end, when Kick's end event didn't reach us, stays where
      the collection put it (its own last live reading, §3.3), also when
      copied readings show the stream live later: they count in its
      viewer figures, and its airtime doesn't grow. Only a channel
      process starting while the stream is still open takes the copied
      readings as its latest live evidence (it reads it from the
      stream's readings);
    - a title or category change during a hole is dated when the
      collection saw it (or exactly, by Kick's metadata event); copied
      readings keep the category the shadow read with them (one we lack
      is added to `categories` before the transaction, each in a
      statement of its own, in id order, so none is held while another
      is waited for; one we have is never rewritten).
  - **Readings** (viewers, subscribers, followers): each shadow reading
    whose key the primary lacks is copied, with a coverage period of its
    own (`from_at = to_at = observed_at`, `collector = 'shadow'`), when
    the time it vouches for has settled and the shadow vouched for it,
    unless imported periods already vouch for all of it. A reading
    already here without its period gets the period, not a second copy;
    inside a range the first backfill imported, a shadow reading within
    half a cadence of one of ours of the same stream is the same poll
    and isn't copied. Time the shadow saw the channel offline through
    (API: working polls, no stream of its own, whether the primary has
    it or not, and no reading of its own within a cadence before) is
    recorded in pieces of closed, settled holes, less what is already
    recorded; a piece shorter than a cadence waits unless it ends the
    hole. What a poll says of the cadence after it is its reading,
    copied or not: the cadence after a reading left out for want of its
    stream stays a hole with it, also past that stream's end (a stream
    the shadow ended on a poll ends at its last reading).
  - **Chat** goes by whole minutes inside a hole: a shadow minute the
    primary has no row for is copied, into the stream the shadow counts
    it in when the primary has that stream, with none when the shadow
    counts it in none, and it waits like a reading when the primary
    lacks that stream (chat never makes a stream). A minute with neither
    side's row is recorded as heard (no count row), and revisited on
    later passes in case the shadow's row arrives. A minute the primary
    has a row for is never copied, and recorded only when its count is
    the shadow's. **A minute is copied whole, where the primary has
    nothing of it, or not at all.** It takes the shadow's totals,
    without the per-user rows of chatters removed here, as a deletion
    leaves a minute of the primary's (§12.7), and its rows are inserted,
    never added to: with any of them there after all, the piece fails
    and is rolled back. The collection's own chat write recounts a
    minute from its chatters' rows, so the two never write one channel's
    minutes at once: a chat piece takes the lock `Privacy.delete` takes
    (an import takes it too), then the channel's chat lock, which the
    collection's writer holds while it writes a batch with a minute of
    that channel, and only then plans, so a deletion, a restore or a
    minute of our own committed meanwhile is in the plan. A minute whose
    chatters' rows on the shadow don't add up to its totals (fewer rows
    only where chatters were removed there, whom the totals still count)
    is not copied, stays a hole, and is logged. Chatters are read only
    for the minutes a piece can copy, and a piece copies at most 200 000
    chatters' rows (one minute at least), oldest first: the rest of a
    longer hole stays a hole for the passes after.
  - **Passes** run one at a time (an advisory lock, on a connection of
    its own: a pass that dies frees it) and read the shadow in one
    read-only snapshot, one query per table for each channel and source:
    one transaction on one connection (a pass asks for its isolation
    level first, and doesn't run at read committed), so a minute's
    totals and its chatters are of the same moment. A connection lost on
    the way is not replaced (a new one would read a later state): the
    read that finds it gone ends the pass, as does any read that fails
    or takes more than a minute (ten minutes for a pass in all), what
    was committed before it staying. Each channel and source is then
    applied in its own local transaction: plan again, insert on the
    natural keys (what the primary has always wins), record coverage,
    queue the rollups. It takes row locks only on what it inserts or
    adds to (a chatter's total in a stream, a user's name), and its
    foreign keys'
    key-share locks, which wait for no write the collection makes. While
    a chat piece runs, a batch of the collection's writer with a minute
    of that channel waits for it: about two seconds for a piece of the
    full 200 000 rows (measured: a second for 100 000). That size is
    what bounds the wait: a piece has no time limit of its own, and the
    pass's ten minutes are the only one, for its reads and its writes
    alike. The writer takes a batch's chat locks first, with nothing
    else locked, so the two can't wait for each other. A piece that
    fails is rolled back and logged as an error, and the others go on. A
    pass over unchanged input writes nothing.
  - **Rollups**: the job for what a channel and source copied is
    inserted **in that same transaction**, so it exists exactly when the
    rows do, whatever fails or dies afterwards (`Workers.Reprocess`,
    `"rollups"`). It names the channel (only its hours are rebuilt), the
    span of what was copied (for a viewer reading the outlier window
    either side, 151s, where a neighbour's flag or weight can change;
    for a follower reading 30 minutes either side; a chat minute itself:
    never a stream's start, at most the 7 days when one pass copies at
    both ends of them) and every stream a copied reading or minute is
    of, whose statistics are rebuilt whole (§12.6), one computation of a
    stream at a time, whatever starts it (these jobs, the five-minute
    and nightly rollups, an admin's reprocessing): of two at once, the
    one that read first could write its figures over the other's.
    Subscriber readings feed no rollup. The jobs run one at a time in a
    queue of their own, `backfill`: `Reprocess` as it was before these
    jobs named their channel rebuilds every channel for each of them,
    and a build that old doesn't run this queue, so after a rollback to
    one they wait, untouched, for a build that does. The job is tried up
    to 20 times, each wait about twice the last, over some twelve days.
    One left "executing" by a node that died would never run again
    (nothing else here rescues Oban's orphans): each run of the backfill
    makes such jobs of that queue available again once they are an hour
    past the two hours a `Reprocess` job may take.
  - The raw chat series shows 0 for a minute without a row only when
    coverage heard all of that minute, to the microsecond, and it is
    over, wherever the query starts or ends (§13.4).
  - **Known limits.** A native chat count that reaches our journal only
    after its minute was copied adds to the shadow's count. A copied
    minute's `chat_stream_users` rows leave out chatters removed here,
    while the minute's and the hour's totals keep the shadow's count. A
    copied minute's chatters can make a later stream's `new_chatters`
    stale until that stream is rebuilt. A minute copied with no stream
    stays so unless the collection's own attribution (§10.4) takes it.
    An archive export and import (§13.8) drops `coverage.collector`, so
    imported periods come back as the primary's. A minute recorded as
    heard and quiet, for which the shadow later shows a row of a stream
    we lack, reads as quiet until that stream is ours. A rollup job that
    fails all its attempts is Oban's to show; `mix kick_tracker.rebuild`
    over the range is the remedy. After a rollback to a build from
    before the `backfill` queue, the jobs in it wait, and what they are
    for keeps its old hours and stream statistics until a build that
    runs the queue leads again (the last two days are rebuilt nightly
    whatever the build). A channel's chat hole is copied at 200 000
    chatters' rows a pass, so a week of a large channel's chat takes
    hours of passes. A pass that reaches its ten minutes is ended
    whatever it is doing: the piece it was in is rolled back, and that
    one and the ones after it are the next pass's. A piece whose
    statements wait for another transaction's rows holds back the
    collection's writer for as long, when a batch has a minute of that
    channel (nothing is lost: the journal keeps it). The shadow's
    heartbeat is recorded as the pass's snapshot has it, at the pass's
    start: two passes in a row of more than five minutes each can raise
    the alert for a shadow not seen collecting while it is.
- **Health**: the backfill records the shadow's leader heartbeat, as of
  the pass's start, as the `collector_nodes` row `shadow`; an alert
  fires when it hasn't been seen collecting for 15 minutes (a shadow
  that can't be read shows this way), when three passes in a row had a
  source fail
  (`last_backfill.failed_passes` on that row), or when passes have been
  held back for a day by a journal they couldn't ask
  (`last_backfill.blocked_since`; a held-back pass leaves the failure
  count as it was). It has its own Kick app (token and rate limits of
  its own) and its own `HEARTBEAT_URL`.
- **Cost**: Kick sees two collectors: one more `/livestreams` request per
  50 channels a minute, one more chat connection per channel.
- It keeps 30 days (the primary backfills from the last 7) and isn't
  backed up.
- **Deploys**: with deploy-kit, like the main VPS, but never with its
  releases (`deploy/shadow.sh`): by hand at any time, or by the
  **follower** on the shadow machine (`deploy/shadow-follow.sh`, every 10
  minutes), which deploys a build once it has been live and healthy on the
  main VPS for `KT_SHADOW_SOAK` (6 hours by default; healthy: a leader, no
  open alert, the site and receivers answering). So the shadow runs the
  last build that proved itself, and a bad release on the main VPS isn't
  also on the shadow. The price: the backfill reads a database written by
  a build up to a soak older, so a column it reads there must exist a
  soak earlier (§15.3).

**Growing past one collecting node:** partition the channels between
collectors (a lease per partition), each with its own journal. Not needed
until well past a thousand channels.

## 11. Project layout

```
kick_tracker/
├─ app/                              # Phoenix app, roles collector + web
│  ├─ lib/
│  │  ├─ kick_tracker/
│  │  │  ├─ application.ex           # starts the tree for ROLE
│  │  │  ├─ repo.ex
│  │  │  ├─ kick/
│  │  │  │  ├─ endpoints.ex          # our Kick settings as kicksdk's endpoints
│  │  │  │  ├─ http.ex               # sends kicksdk's requests with Req
│  │  │  │  ├─ token.ex              # app token GenServer
│  │  │  │  ├─ api.ex                # public/v1 (incl. webhook subscriptions), batched, 429-aware
│  │  │  │  ├─ signature.ex          # verification (pure)
│  │  │  │  └─ v2.ex                 # v2 followers_count, isolated and replaceable
│  │  │  ├─ events/
│  │  │  │  ├─ consumer.ex           # Broadway pipeline
│  │  │  │  ├─ envelope.ex           # decode + validate (pure)
│  │  │  │  └─ handlers.ex           # event -> facts (pure where possible)
│  │  │  ├─ collector/               # leader, journal, writer, sources (§10.1-10.3)
│  │  │  │  └─ sources/              #   viewers, subscribers, followers
│  │  │  ├─ tracking/
│  │  │  │  ├─ manager.ex            # a ChannelSup per channel, quarantine
│  │  │  │  ├─ channel_sup.ex
│  │  │  │  ├─ channel_server.ex
│  │  │  │  └─ chat_socket.ex
│  │  │  ├─ metrics/                 # pure functions, heavily tested:
│  │  │  │  │                        #   hours_watched, avg/peak, follower_gain,
│  │  │  │  │                        #   chat windows, gap handling
│  │  │  │  └─ sessionizer.ex        # events + readings -> stream open/close (pure)
│  │  │  ├─ channels/                # Channel schema + context
│  │  │  ├─ stats/                   # schemas + queries for the raw tables (§12)
│  │  │  └─ workers/                 # Oban jobs
│  │  └─ kick_tracker_web/
│  │     ├─ live/
│  │     │  ├─ home_live.ex             # live now, leaderboards, notable moments
│  │     │  ├─ channel_live/            # overview, streams, chat, support, categories
│  │     │  ├─ stream_live.ex           # the stream page (§13.3)
│  │     │  ├─ compare_live.ex
│  │     │  ├─ category_live.ex
│  │     │  └─ admin/                   # channels, groups, health, dead letters,
│  │     │                              #   subscriptions, reprocess, corrections,
│  │     │                              #   annotations, privacy, settings, audit
│  │     ├─ controllers/data/           # /data/v1 JSON, our pages only (§13.5)
│  │     ├─ controllers/api/v1/         # the public read API, keyed (§13.10)
│  │     ├─ components/                 # stat cards, period picker, chart, tables
│  │     └─ admin_auth.ex               # admin sessions, on_mount
│  ├─ assets/js/
│  │  ├─ hooks/chart.js                 # the one ECharts hook
│  │  └─ charts/                        # chart kinds: timeseries, stream, bars,
│  │                                    #   share, heatmap, sparkline; theme tokens
│  ├─ priv/repo/migrations/          # incl. hypertables, continuous aggregates
│  ├─ test/
│  ├─ config/                        # runtime.exs: ROLE, KICK_*, DATABASE_URL, AMQP_URL
│  └─ Dockerfile                     # one image, both roles
├─ ingress/
│  ├─ receiver/                      # Elixir: Bandit + Plug + amqp + SQLite spool
│  │  └─ Dockerfile
│  └─ worker/                        # Cloudflare Worker: webhook failover (§15.2)
├─ sim/                              # the fake Kick (§17.2) + recorder (§17.1)
├─ fixtures/                         # recorded, anonymized Kick payloads
├─ contracts/
│  ├─ envelope.md                    # the envelope, the delivery guarantees (§8)
│  └─ envelope.schema.json
└─ deploy/                          # runbook: deploy/README.md
   ├─ compose.single.yml             # stage 1, one VPS
   ├─ compose.shadow.yml             # stage 2: the shadow machine's database
   ├─ shadow.sh, shadow-follow.sh    # stage 2: deploys of the shadow machine (§10.5)
   ├─ Caddyfile                      # the bundled Caddy (profile "caddy")
   ├─ caddy/sites.caddy              # the sites, also imported by a host's own Caddy
   ├─ db/                            # TimescaleDB + WAL-G
   ├─ backup/                        # base backups, scripted restore test
   ├─ ops/                           # host checks (disk, certificates)
   ├─ secrets/                       # sops + age encrypted env files
   └─ rabbitmq/                      # definitions: exchanges, queues, users, policies
```

`contracts/` is the only thing the app and the ingress share. The
sessionizer, metrics, envelope and signature code are pure modules so the
rules that can corrupt history are tested without processes, a queue or a
database.

## 12. Data model

**Principle: store raw facts, derive everything else.** Raw tables are
written once and never changed. Every metric is a query, view, continuous
aggregate or rebuildable cache over them, so a formula can change later and
the whole history is recomputed. Nothing important exists only in derived
form.

### 12.1 Database: PostgreSQL + TimescaleDB, one database

What it has to do: mostly append-only time series (~1M viewer rows and ~5M
chat rows a day at 1 000 channels), a trickle of events, a little mutable
state (channels, open streams, processed events, Oban jobs). Reads are
per-channel time ranges, period totals, **distinct counts** and
**cross-channel comparisons**, for a handful of site users.

| | Postgres + TimescaleDB | Plain Postgres | Postgres + ClickHouse |
|---|---|---|---|
| Time series | Hypertables, ~10× compression | Partitions, no compression | Column store, 10–30× |
| Rollups | Continuous aggregates | Our own Oban jobs | Materialized views |
| Distinct counts, overlap | Fine with the chat structure below | Same | Excellent at any scale |
| Transactions, unique keys | ✅ | ✅ | ClickHouse side ❌ (eventual dedup) |
| Oban | Same database | Same database | Postgres side |
| Elixir | Ecto, mature | Ecto | Ecto + `ecto_ch` |
| Hosting | Self-hosted or Timescale's cloud | Anywhere | Two databases |

**Chosen: PostgreSQL + TimescaleDB, self-hosted.**

- With the structure below, every heavy query at our scale is small; a second
  database would cost more to run than it saves.
- The cost: compression and continuous aggregates are in the TimescaleDB
  community edition, which generic managed Postgres (RDS, Supabase…) doesn't
  offer. We self-host (or use Timescale's cloud).
- **Growth path: Postgres + ClickHouse** (the model Plausible Analytics runs
  on, in Elixir). Raw facts are append-only, so copying them to ClickHouse
  later is mechanical.

### 12.2 Identity and time

- **Kick-only.** `channels.id` is our own id; `kick_user_id` (the
  broadcaster, used by the public API and webhooks) is unique. Kick has other
  ids for the same channel (v2 channel id, chatroom id), stored as
  attributes. For one channel, e.g. channel `<channel id>` and user `<user id>` are
  different numbers.
- **Slugs change** when a streamer renames. The slug is an attribute with
  history (`channel_slugs`), never a key.
- **Streams are keyed on `(channel_id, started_at)`**, since Kick sends no
  livestream id (§3.3).
- **UTC everywhere** (`timestamptz`). Kick's time (`occurred_at`) is kept
  apart from ours (`observed_at` for polls, `received_at` for events). Events
  without their own timestamp (`channel.followed`) use the
  `Kick-Event-Message-Timestamp` header, and so do subscription renewals,
  whose `created_at` is when the subscription first started, not the
  renewal (KICK.md §4.1).
- **Channel timezone** (`channels.timezone`) for everything daily: rollups
  are by UTC hour and turned into days in the channel's timezone when read,
  hour by hour: a stream that crosses midnight counts in both days, each
  getting the hours that fell in it. In a timezone that isn't a whole
  number of hours from UTC (+05:30, +05:45, −03:30) a local day or weekday
  hour is made of whole UTC hours, so it is off by the odd minutes; daily
  series and the heatmap then carry a `note` saying so. A 15-minute
  rollup would fix it and wasn't worth its size for a few channels.

### 12.3 Chat at two levels of detail

| Table | One row per | Answers | Kept |
|---|---|---|---|
| `chat_minutes` | channel × minute | messages per minute, distinct chatters in that minute | Forever |
| `chat_minute_users` | channel × minute × chatter | active chatters for any window inside a stream | **90 days** |
| `chat_stream_users` | stream × chatter | unique chatters per stream/day/month, returning vs new, overlap between channels, top chatters | Forever |

Windows inside a stream read one stream's rows (small). Everything longer
reads `chat_stream_users`, 20–50× smaller than per-minute rows. After 90 days
a stream's per-minute detail is gone, but its per-minute counts
(`chat_minutes`) and all long-term statistics remain. No extensions needed.

### 12.4 Titles and categories

- `stream_changes` is an append-only log: field, old value, new value, when.
  It is built by comparing each `livestream.metadata.updated` snapshot with
  the previous one (the event carries every field, not only the changed
  one); `occurred_at` is the delivery's `Kick-Event-Message-Timestamp`. The
  poll's title and category fill in changes whose events were missed; the
  API lags Kick, so a poll counts a difference only when it sees it twice
  in a row and not within two minutes of an event, dated at the first
  sighting (`Metrics.Changes`). Titles in `livestream.status.updated` are not used for changes.
- `stream_segments` is derived from it: stretches where title, category and
  language don't change. "Time per category" and "viewers after the switch
  to GTA" are simple queries on it.
- Viewer samples still carry `category_id` directly: compression makes the
  repetition nearly free and per-category queries need no join.
- `categories` is filled whenever a category is seen.

### 12.5 Tables

```
-- dimensions (normal tables, may change)
channels           (id, kick_user_id UNIQUE, kick_channel_id, chatroom_id,
                    slug, timezone, tracked_since, active,
                    visibility public|live_only|hidden, §13.2)
channel_slugs      (channel_id, slug, seen_from, seen_to)
categories         (id, name, slug)
kick_users         (id, username, seen_at)
                   -- the only place usernames live; facts hold ids only

-- ingest (normal tables)
webhook_events     (message_id PK, subscription_id, event_type, event_version,
                    sent_at (verbatim text), occurred_at, signature,
                    body bytea, received_at, receiver, stored_at,
                    processed_at NULL, broadcaster_user_id NULL)
                   -- every delivered event, permanently; source for
                   -- reprocessing if handling logic changes. The body is
                   -- raw bytes, not jsonb, and sent_at the header's own
                   -- string: together they're the signed text, and jsonb
                   -- would reformat it
coverage           (id, channel_id NULL, source: api | subscribers | chat |
                    ingress | followers, from_at, to_at, ok)
                   -- our own gaps, so every stat can say how complete it
                   -- is. Periods are always closed (extended by each
                   -- outcome), so a dead collector claims nothing; time
                   -- no period covers is a gap. `to_at` is nullable in
                   -- the schema but always written (from_at = to_at at
                   -- the first outcome); a null would cover nothing.
                   -- `ingress`: recorded by SubscriptionSync every 15
                   -- minutes, ok while all of a channel's webhook
                   -- subscriptions are in place at Kick

-- streams (normal tables)
streams            (id, channel_id, started_at, ended_at NULL,
                    end_source: event | poll, kick_livestream_id NULL,
                    UNIQUE (channel_id, started_at))
                   -- ended_at >= started_at; an end always says how it
                   -- was learnt
stream_changes     (id, stream_id, occurred_at, field: title | category |
                    language | mature, old_value, new_value,
                    source: event | poll,
                    UNIQUE (stream_id, field, occurred_at))
                   -- a stream's first values have no old_value

-- time series (hypertables, compressed, segmented by channel_id)
viewer_samples     (channel_id, observed_at, stream_id, viewers, category_id,
                    PRIMARY KEY (channel_id, observed_at))
                   -- every 60s while live
follower_samples   (channel_id, observed_at, followers,
                    PRIMARY KEY (channel_id, observed_at))
                   -- 15 min live, daily offline, stream start and end
subscriber_samples (channel_id, observed_at, active, active_gifted, canceled,
                    PRIMARY KEY (channel_id, observed_at))
                   -- every 5 min, from the /channels safety-net poll
chat_minutes       (channel_id, minute, stream_id, messages, chatters,
                    PRIMARY KEY (channel_id, minute))
chat_minute_users  (channel_id, minute, user_id, messages,
                    PRIMARY KEY (channel_id, minute, user_id))
                   -- retention policy: 90 days

-- per-stream and event facts (normal tables)
chat_stream_users  (stream_id, user_id, messages, first_at, last_at,
                    PRIMARY KEY (stream_id, user_id))
follows            (message_id PK, channel_id, occurred_at, user_id)
support_events     (message_id PK, channel_id, occurred_at,
                    kind: sub | resub | gift | kicks,
                    user_id NULL,            -- subscriber / gifter / sender
                    quantity,                -- giftees, months, or Kicks amount
                    tier, payload jsonb)     -- giftee ids, expiry, gift type;
                                             -- never message text or usernames
channel_events     (id, channel_id, occurred_at,
                    kind: hosted_by | hosting,
                    other_channel NULL, viewers NULL, dedup_key, payload jsonb,
                    UNIQUE (channel_id, dedup_key))
                   -- hosts (occurred_at: our receive time); other_channel:
                   -- the host's username (hosted_by) or the hosted slug
                   -- (hosting), viewers: the viewers taken along; payload
                   -- {event, pusher_channel, data} with only the fields
                   -- read (§2.4); pusher_channel is the feed (a name
                   -- from Pusher days, kept)
                   -- Other unknown chat-feed events are logged by name only
```

- Follows and support events carry **no stream id**: which stream they
  belong to is read from `occurred_at` against the streams' ranges. A
  follow stored before its stream's start event arrives is then still
  counted for that stream, whatever the arrival order. `channel_events`
  works the same way.
- `payload jsonb` keeps raw data so new fields need no migration.
- `follows` and `support_events` can be rebuilt from `webhook_events`.
- Unique keys on hypertables include the time column (a TimescaleDB rule).
  `webhook_events` stays a normal table: its `message_id` key is what makes
  repeated deliveries harmless.
- Writes are upserts on these keys, so replaying anything is safe.

### 12.6 Derived

- `stream_segments` (view): periods of constant title, category, language.
- `stream_stats` (cache, rebuildable): airtime, avg and peak viewers, hours
  watched, followers at start and end and the gain, gross follows, unique
  chatters, new chatters (no earlier stream of the channel), messages, subs,
  resubs, gifted subs, Kicks. Unknown is null, never 0: follows, subs,
  resubs, gifted subs and Kicks come by webhook and are null unless
  `ingress` coverage covers at least 99% of the stream.
- `merge_groups` (view): merges resolved transitively, each merged stream
  with the root of its group. A root's `stream_stats` cover every part:
  airtime is the parts' sum (the drop between them isn't airtime), and
  each part's first sample is weighted from that part's own start, as in
  `hourly_stats`.
- `excluded_streams` (view): streams an admin excluded (`stream_overrides`)
  and the streams merged into them, left out of every stream and viewer
  figure and marked where listed. Follows, chat and support during them
  still count toward the channel's totals (they happened).
- `hourly_stats` by **UTC hour** (cache, rebuildable, a hypertable):
  samples, avg and peak viewers, hours watched, chat minutes and messages,
  last follower total, follows, subs, gifted subs, Kicks. Daily, weekday and
  30-day figures are built from it in the channel's timezone.
- Both are recomputed by a job (last 3 hours every 5 minutes, last 2 days
  nightly), by a replay of stored webhooks (which queues the rollups of
  its range when done), by the shadow's backfill for what it copied (one
  channel's hours, and the streams it names, §10.5) and by
  `mix kick_tracker.rebuild` for any range (by default from the earliest
  raw fact of any kind). Rebuilds of `hourly_stats` take turns on an
  advisory lock and upsert their rows, so overlapping ones never
  collide; computations of one stream's `stream_stats` take turns too
  (a lock per stream, from before the first read to the write), so the
  one that began last, having read everything committed before it, is
  the one that stays. A rebuild of hours first flags the readings of
  every stream with a reading in them, whatever the stream's start and
  end say (a reading can lie past its stream's end: the API's lag, or
  one copied from the shadow), each stream under that same lock and in
  a transaction of its own, before the hours are replaced: so the hours
  and the stream agree on its peak, and no flag made from fewer
  readings outlives one made from more.
- **Not continuous aggregates**, as first planned: hours watched weights
  each sample by the time since the previous one (capped at 75s), which
  needs a window function a continuous aggregate can't run, and TimescaleDB
  Toolkit (time-weighted averages) isn't in the community image. One job-
  maintained table keeps a single definition: `KickTracker.Metrics` is the
  reference, the SQL is tested to agree with it, and hourly hours watched
  add up exactly to the stream's.

### 12.7 Retention and privacy

- Hypertables compressed (columnstore), segmented by `channel_id`:
  `viewer_samples`, `subscriber_samples`, `chat_minutes` and
  `chat_minute_users` after 7 days, `follower_samples` (sparse, 90-day
  chunks) after 90 days. `hourly_stats` isn't compressed: it is small, and
  rebuilds rewrite its rows.
- `chat_minute_users`: dropped after **90 days** (TimescaleDB retention
  policy). Everything else is kept.
- Kick user ids (in the chat tables, `follows`, `support_events`,
  `webhook_events`) and usernames (`kick_users`, event bodies) count as
  personal data even without message text. Chat text is stored only by chat
  logging (§12.8). Usernames live in one table, so deletion requests touch
  one place plus the raw event bodies, and hosts, which name the other
  channel by its owner's username or slug (`channel_events.other_channel`).
- Nothing from v2 beyond `followers_count` and the chatroom id (which
  chat needs) is stored.

### 12.8 Chat logging (opt-in, per channel)

Off by default. An admin turns it on for a channel (`channels.chat_log`)
and sets how long its log is kept (`chat_log_retention_days`, 90 by
default, 1 to 3 650). Only then is message text stored:

- `chat_messages` (hypertable on `sent_at`, 1-day chunks, not compressed):
  channel, time, Kick's message id, sender id, type, text, and for a reply
  the message and sender it answers (not its text). Usernames come from
  `kick_users`. Unique on `(channel_id, message_id, sent_at)`.
- `chat_log_events`: every other chat-feed event on the channel (bans,
  unbans, deleted messages, clears, pins, polls...) as sent, until parsers
  are written from them.

The socket passes a message's text (and other events' data) to the
channel's process only while logging is on; for every other channel it
stops there. Turning logging on or off reaches the running channel at
once when the nodes are connected, and through the Manager's sync within a
minute otherwise. Writes go through the journal like every collected
write (`{:chat_messages, …}`, `{:chat_log_event, …}`).

Emotes stay in the text as Kick sends them (`[emote:<id>:<name>]`); the admin page draws them as Kick's images (`<KICK_FILES_URL>/emotes/<id>/fullsize`, loaded by the admin's browser; the CSP allows that host on admin pages only), a run of one emote once with its count. The export keeps the tokens.

Kept per channel for its retention (`Workers.ChatLog`, hourly), whether
logging is still on or not. An admin can view a channel's or a user's log
(across channels), export a selection, and delete a channel's log for a
period (a collector job, audited). Privacy deletions remove a person's
messages and scrub events naming them; replies to them keep their text
but no longer say whom they answered. Never shown on the public site or
`/data`; readable outside the admin only with an admin API key (§13.10);
not in exports between instances; the shadow collector never logs (it
doesn't copy the setting).

Storage at production's volume (~270 000 messages a day across 42
channels, the busiest ~117 000): about 150 bytes per message with
indexes, so ~6.5 GB a year for the busiest channel and ~15 GB for all of
them, at 365 days' retention; 90 days is a quarter of that.

### 12.9 Channel pictures

A channel's picture comes from what Kick already sends: `profile_picture`
in `/livestreams` answers (every poll of a live channel) and in stream
status and metadata events (`broadcaster.profile_picture`). The channel's
process records it in `channels.avatar_url` when it changes (a journaled
`{:avatar_url, …}`), which queues `Workers.ChannelAvatar`; the job
downloads it (PNG, JPEG, GIF or WebP by their first bytes, up to 1 MB,
streamed and dropped past that) into `channel_avatars` (one row per
channel: source URL, type, bytes, hash). A daily sweep retries any not
copied. The site serves the copy at `/img/channels/:id/avatar?v=<hash>`
(a year's cache, `nosniff`, a sandboxing CSP; rate-limited like `/data`),
so a visitor's browser never contacts Kick; hidden channels' pictures
aren't served (live-only channels' are: they appear while live). The avatar component shows the picture where a copy
exists and the channel's initial otherwise. Not exported between
instances (re-fetched from the next poll or event); deleted with the
channel. The fake Kick serves solid-colour PNGs for its channels
(`--asset-url` sets the address the code under test reaches it at).

## 13. Frontend

Two surfaces from the same `web` role: a **public site** for casual visitors
(no login, fast, shareable, honest about gaps) and an **admin interface**
(login, manages channels, watches the collection's health, repairs data).

### 13.1 Principles

- **Never ship raw data to the browser.** The server picks a resolution for
  the range and sends at most ~2 000 points per series (§13.4).
- **History is cacheable, only "now" is live.** Closed streams and past
  periods never change: they are served as cacheable JSON. Only the live part
  (current viewers, the open stream) streams over LiveView.
- **Gaps look like gaps.** Missing data breaks the line and is shaded "no
  data"; it is never drawn as zero or interpolated. Every chart and card can
  show its coverage.
- **Estimates look like estimates.** Revenue and anything modeled carry a
  label and a link to the methodology page.
- **One chart library, a few chart kinds**, used the same way everywhere.

### 13.2 Public site

| Page | Route | Content |
|---|---|---|
| Home | `/` | Live now (tracked channels on air, current viewers, sparkline), leaderboards (hours watched, avg viewers, peak, follower gain, Kicks) for 7 / 30 / 90 days / all, notable moments (records, big raids, gift bursts) |
| Channel overview | `/c/:slug` | Header (avatar, live badge, current viewers, tracked since), KPI cards with change vs previous period, viewers over the period (avg line + peak band), follower growth, weekday × hour heatmap, categories (share of hours watched), days of the week (hours watched, average viewers, airtime per weekday), recent streams, lifetime records, coverage badge |
| Streams | `/c/:slug/streams` | Every stream: date, duration, avg / peak, hours watched, category, follower gain, chatters, support; sortable, filterable by period and category |
| Stream | `/c/:slug/streams/:id` | **The richest chart** (§13.3); live-updating while the stream is on |
| Chat | `/c/:slug/chat` | Active chatters over time, window picker (5 / 10 / 15 min, rolling), messages per minute, engagement (chatters ÷ viewers), new vs returning chatters |
| Support | `/c/:slug/support` | Subs, resubs, gifted subs, Kicks per stream and period, top gifters and supporters, estimated revenue (labeled) |
| Categories | `/c/:slug/categories` | Hours watched, airtime and avg viewers per category, viewer change after switching |
| Compare | `/compare?c=a,b,c` | 2–4 channels overlaid on the same metrics and period; chatter overlap between them |
| Category | `/category/:slug` | Tracked channels in that category, ranked |
| Methodology | `/about/methodology` | How every number is computed, what "coverage" means, what is estimated, where data comes from |

Chrome shared by all pages: period picker (7d / 30d / 90d / 1y / all /
custom) kept in the URL, channel search, and a timezone switch (see §13.6).
Every page is a URL that reproduces exactly what was shown, so links can be
shared.

**How much of a channel is shown** is the admin's choice per channel
(`channels.visibility`), a removal request included:

- **Public:** everything above.
- **Live only:** only "now" while the channel is live: on the home page's
  live list with its current viewers (no title, category, start time or
  sparkline), and a channel page with its current viewers and active
  chatters (distinct chatters in the last 5 whole minutes, unknown unless
  chat coverage vouches for all of them). No history anywhere: no other
  tab, no stream pages, no `/data`, no leaderboard, category or compare
  entry. Search finds it.
- **Hidden:** nowhere on the public site; the admin sees it as before.

### 13.3 The stream page

One time axis, stacked panels sharing zoom and crosshair:

1. **Viewers** (60s resolution), with:
   - **shaded bands** for category segments, labeled ("Just Chatting",
     "GTA V"), and ticks for title changes;
   - **hosts** in and out as vertical lines across the panel (solid in,
     dashed out, their own legend entry), labelled above it with the other
     channel and the viewers (`← other · 542`, `→ other · 1 200`); the
     tooltip says it in words and, for an incoming host, what the viewer
     count did in the 5 minutes after;
   - **markers** for sub gift bursts and big Kicks;
   - "no data" shading where coverage is missing.
2. **Active chatters**, with the window picker (5 / 10 / 15 min, rolling),
   and messages per minute.
3. **Support**: subs, gifts, Kicks per minute (bars).

Beside it: stream stat cards, the change timeline (title and category
history), top chatters and supporters of the stream. While live, new points
append every 60s and the cards update.

### 13.4 Resolution by range

The server chooses the bucket from the requested range, so no series exceeds
2 000 points (`Series.Resolution`):

| Range | Bucket | Presets | Source |
|---|---|---|---|
| ≤ 12h (one stream) | raw 60s samples, per minute | | `viewer_samples`, `chat_minutes` |
| ≤ 6 days | 5 minutes | 24h | `viewer_samples`, `chat_minutes` (time_bucket) |
| ≤ 20 days | 15 minutes | 7d | same |
| ≤ 80 days | 1 hour | 30d | `hourly_stats` |
| ≤ 200 days | 6 hours | 90d | `hourly_stats` |
| < 2 000 days | 1 day (channel timezone) | 1y | `hourly_stats` |
| Longer | 1 week (channel timezone) | all | `hourly_stats` |

A custom range is at most 20 years (1 044 weeks). Follower totals use the
same buckets (last, min and max reading; buckets without a reading are
left out), and every reading only up to 12 hours.

Each bucket carries **avg and max** (and min where useful), drawn as a line
with a peak band, so downsampling never hides a peak. Viewer buckets follow
the rollups: an excluded stream's readings are left out, and a flagged
reading counts in the average but is never a max. Buckets without data
are sent as `null` (a break), never 0. Chat counts are 0 only where chat
coverage says we were listening (a raw minute without a row: for all of
that minute, and once it is over), `null` where we weren't; subs, gifts
and Kicks likewise with ingress coverage.

### 13.5 Data delivery

- **History over cacheable JSON:** charts fetch
  `GET /data/v1/channels/:slug/viewers?from=…&to=…&res=…` (also `chat`,
  `support`, `followers`, `heatmap`, `categories`), `/data/v1/streams/:id`
  (the stream page), `/data/v1/streams/:id/chatters?window=5` and
  `/data/v1/compare?c=a,b&metric=…`. `res` can only ask for fewer points.
  Compact column format (`{"t":[…unix seconds…],"avg":[…],"max":[…]}`).
  Responses get an ETag and a browser-only `Cache-Control` (`private`): a
  day for ranges ending more than two days ago, 30s for ranges reaching
  into the last two days (rollups and late events can still change them).
  A range that reaches now (a live stream, a rolling period) is
  revalidated every time, so a chart refreshing it (every minute while
  live) sees each new reading; an unchanged answer is a 304.
- **`/data/v1` is internal to our pages.** Every page carries a signed
  token (`<meta name="data-token">`, `Phoenix.Token`, 6 hours); the chart
  hook sends it in `x-data-token`, and `/data/v1` answers 403
  `{"error":"data_token"}` without a valid one, or when the browser says
  the request comes from another site (`Sec-Fetch-Site` other than
  `same-origin`). A page left open longer asks its LiveView for a new
  token and tries once more. Not a secret (anyone can load a page), so
  not a wall: it makes `/data/v1` useless to build on, and its format
  changes with our charts. Outside use goes through `/api/v1` with a key
  (§13.10). Shared caches can't serve `/data/v1` past the check, hence
  `private`; nothing caches it today anyway (Caddy has no cache,
  Cloudflare doesn't cache JSON without a rule). The admin's anomalies page reads a live
  stream again every minute too, findings and chart.
- **Live over LiveView:** the page subscribes to `"channel:<id>"`; new
  readings are pushed to the chart hook with `push_event` (append a point),
  at most every 60s. Chart data is **never kept in LiveView assigns**, so a
  connected visitor costs a few KB, not a copy of the series.
- **Charts left open keep up:** a chart whose range ends now (a preset
  period, a live stream) fetches its `/data/v1` URL again every 60s
  (`data-refresh`), while the page is visible, keeping the reader's zoom;
  a custom range or an ended stream doesn't move and isn't fetched again.
  The home page's sparklines are cacheable JSON too
  (`/data/v1/sparklines/:slug?at=<minute>`): each minute's broadcast moves
  the `at` in their URL, so the hook fetches the moved window (computed
  once a minute for everyone).
- **Home page:** one aggregated `"live"` broadcast every 60s with all live
  channels' current viewers, not one per channel. A visitor's page reads
  the live list again only when the set of public channels named in it
  changes; otherwise it only updates the viewer counts.
- **Custom range:** the period picker's "custom" takes two dates (days in
  the channel's timezone on its pages, UTC elsewhere) and turns them into
  `from`/`to` in the URL. Query params that aren't plain strings are
  ignored, never an error.
- **Query cache** (`KickTracker.Cache`, ETS) in the `web` role for expensive aggregates
  (leaderboards, 30-day cards), keyed by query and period: minutes for
  periods including today, long for closed periods. A preset period ends
  at now rounded up to the next minute (`KickTrackerWeb.Period`), so its
  key repeats for a minute and the cache hits. "all" starts at the
  channel's tracking start, or on pages across channels at the earliest
  public channel's.

### 13.6 Time, numbers, languages

- **Two clocks.** Timestamps (a raid at 21:42) show in the **visitor's
  timezone** (detected in the browser, sent on connect). Daily, weekday and
  "per day" figures use the **channel's timezone**, labeled ("days in Tunis
  time"). A switch lets the visitor see everything in channel time.
- Numbers and dates formatted with the browser's `Intl` (1 086, 1,086 or
  1.086 by locale). Compact forms (26K) only in cards, exact on hover.
- **English first, translation-ready**: all text through Gettext, layout
  written with logical CSS properties (Tailwind `ms-`/`me-`, `start`/`end`)
  so an Arabic (right-to-left) or French version is a translation, not a
  redesign.

### 13.7 Charts

**Apache ECharts** for everything, loaded only on pages with charts (esbuild
code splitting). It covers every chart kind we need with one API:

- time series with shared zoom (`dataZoom`) and crosshair across panels;
- shaded bands (`markArea`) for category segments and "no data";
- event markers (`markPoint` / `markLine`) for raids, gifts, title changes;
- heatmap (weekday × hour), bars, donuts, sparklines;
- built-in `lttb` sampling and canvas rendering for dense series.

Wrapped in **one LiveView hook** and a small set of **chart kinds** written
once in JS (`timeseries`, `stream`, `bars`, `share`, `heatmap`, `sparkline`;
`stream` is the stream page's stacked panels). The
server sends data and a kind, never ECharts options, so every chart of a
kind looks and behaves the same and the payload stays small.

**Zoom.** A time chart opens on the stretch that has data, first to last
point with a little room, rather than the whole requested period (a 30-day
view of a channel tracked since yesterday would otherwise be a sliver at
the edge), and a stream opens on what we recorded rather than Kick's own
start. The axis still spans the whole period or stream: the reader zooms
in or out from there (wheel or pinch, drag to pan). Their zoom is kept
across live points and theme changes; double-click, or the chart's "show
all" button, fits the data again. The value axes follow the window: zoomed
in, each spans what is visible (counts still from zero), and a series
switched off in the legend no longer counts.

(Chart.js was the earlier pick; it lacks bands, markers, linked zoom and
heatmaps without plugins. uPlot is faster but too narrow for heatmaps and
shares.)

Also: every chart can switch to a **table view** and **export CSV** (the same
JSON), which also serves accessibility. Each metric has one hue and one
icon, used everywhere it appears (stat card, chart header, line or bars,
meter): hours watched blue, average viewers amber, peak viewers pink,
airtime magenta, followers violet, chat teal, subs and support orange. A
series that is a metric takes its hue (`metric` on the column); other
series, and channels in a comparison, take the same seven hues in a fixed
order. Every pair stays apart under simulated protanopia, deuteranopia
and tritanopia in both themes, and every hue holds 4.5:1 as text on a
card. Magnitudes use one blue ramp. The site opens dark; a visitor can
pick light or "follow the system", which is remembered. Both themes come
from the same CSS tokens (`assets/css/app.css`): a near-black canvas,
cards a step lighter with a soft shadow, and an inset well inside cards
for the chart area, table headers and bar columns. `primary` is the only
interactive colour; `up`/`down` only mark change against the previous
period, always with an arrow.

### 13.8 Admin interface

Under `/admin`, same `web` role, separate `live_session` with an `on_mount`
auth check.

Layout: a sidebar of sections with icons (Monitor: health, anomalies,
audit log, errors, dashboard; Channels: channels, groups, subscriptions;
Data: corrections, chat log, export / import, dead letters; People:
privacy requests, admins; Site: settings, API keys, the public site), the admin's
account, the theme and logging out at its foot; on a phone, a drawer
opened from a top bar (daisyUI's, no script). Every page is built from
the same pieces (`KickTrackerWeb.AdminComponents`): a page header with
its actions, cards, stat tiles, status pills, empty states, search boxes
and icon buttons. Long lists (channels, subscriptions, export's channels,
group members) are searched on the server and scroll inside their card.

- **Access:** accounts on phx.gen.auth's model (server-side session tokens),
  password + TOTP on every login, **no public sign-up** (admins invite
  admins). Optionally reachable only over the private
  network (Caddy IP allowlist or Tailscale) as a second layer. An open
  admin page is held to its session: disabling an admin or changing a
  password disconnects their pages, every event re-checks the session
  before it runs, and a page leaves when its session expires (14 days).
  Disabling an admin also revokes the invitations they created. An
  invitation link carries its token in the query
  (`/admin/invite?token=…`), which request logs leave out.
- **Channels:**
  - Add by slug: resolve through the public API, preview (avatar, ids, live
    status, category), set timezone (default from language/country, editable)
    and groups, confirm.
  - Pause / resume tracking (keeps data), deactivate (stops, keeps data),
    delete data (explicit confirmation, typed slug).
  - How much the public site shows (§13.2): public, live only or hidden,
    audited with the level before and after.
  - **Groups** (e.g. "Tunisian streamers"): lists of channels used for public
    leaderboards and the compare page.
- **Health:** per channel, live status, last poll, chat socket connected,
  webhook subscriptions per event type, last event received, last follower
  reading, poll and chat coverage % for 24h, 7 days, 30 days and since the
  channel was added (each counted from when it was added). System-wide: RabbitMQ queue depth
  and dead letters, consumer lag, receivers last seen, Oban queues and
  failures (Oban Web), LiveDashboard.
- **Dead letters:** list, inspect the envelope, replay into the queue, or
  discard with a reason. A message is named by a hash of its id and bytes
  (one without an id works too); acting on one searches the whole queue,
  and copies of it are listed once and handled together. One naming a
  Kick id removed on request is shown redacted and can only be
  discarded: replaying it would bring the person back.
- **Subscriptions:** Kick's webhook subscriptions vs what they should be;
  resync one channel or all.
- **Reprocess:** rebuild `stream_stats` or rollups for a channel and range;
  replay `webhook_events` through the current handlers.
- **Data corrections** (never editing raw facts, only adding on top):
  - merge two streams the sessionizer split (built), or split one it merged
    (not built yet: it needs an id for each half). A merge goes into the
    root of the earlier stream's group, and is allowed when every stream
    between them is already part of it, so a broadcast split in three
    becomes one stream whichever way it is merged;
  - exclude a stream (test stream, rebroadcast) from statistics, with the
    streams merged into it;
  - **annotations** on a channel's timeline ("collector outage", "suspected
    viewbots", "charity stream"), optionally shown publicly on charts.
- **Privacy:** find everything held about a Kick user id; delete it
  (per-user rows, username, raw event bodies redacted). Searches are
  audited without what was searched for.
- **Chat log** (`/admin/chat-log`, §12.8): turn chat logging on or off
  per channel and set its retention; read the log by channels, users
  (across channels) and period, filters in the URL (times in UTC there;
  shown, grouped by day and typed in the admin's browser timezone,
  converted by Postgres), with the chat-feed
  events beside it; export the selection as CSV (streamed; formula-like
  cells get a leading apostrophe); delete one channel's log over a period
  (typing its slug confirms; the collector's `Workers.ChatLog` runs it).
  Views, exports, deletions and setting changes are audited, without the
  users looked up.
- **Export / import:** download chosen channels, alone or with their
  history over an optional date range, as a `.zip` of CSVs (one per table,
  local ids kept so they join, plus `manifest.json`); upload one from
  another instance, preview it (new channels, channels already here,
  channels it would delete), and merge it. Only raw facts and admin
  corrections travel; derived tables are rebuilt afterwards. Imports only
  add, matching rows on natural keys (Kick ids, `(channel, started_at)`,
  `message_id`), so rows already here win and a second import changes
  nothing. A channel's "tracked since" comes only with its history: the
  channel list alone tracks new channels from the import. Removal requests travel with the data (`removals`): a channel or
  user removed on either side stays removed. The collector does the work
  (`Workers.Transfer`, its own queue); the files live in `TRANSFER_DIR`,
  shared by both roles, for 7 days.
- **API keys:** issue a key for an application (shown once), choose the
  channels, scopes and limits it has or make it an admin key, edit what it
  reaches, revoke it (§13.10).
- **Settings:** feature flags (show the support page publicly, show top
  chatters and supporters by name), the assumptions behind the revenue
  estimate; public groups on their own page. Polling cadences stay in code,
  with the rules that depend on them. Saved all together or not at all,
  each checked against its range (a share is 0–1).
- **Audit log:** every admin action, who and when, including resolving
  or muting errors in ErrorTracker. LiveDashboard is read-only (no
  killing processes).

**How admin actions reach the collector:** the database is the source of
truth. The admin writes (e.g. a new active channel) and broadcasts
`"channels:changed"` over the cluster; the collector reconciles (start or
stop `ChannelSup`s, sync subscriptions). The collector also reconciles from
the database every minute, so a lost message only delays the change.

New tables for this: `admins`, `admin_tokens` (sessions, invitations), `channel_groups`,
`channel_group_members`, `stream_overrides` (merge / split / exclude),
`annotations`, `admin_audit_log`, `settings`, `transfers` (export and
import log), `api_keys` (§13.10). The `web` role is read-only against the
collected data and writes only these. `removals` (Kick ids whose removal was carried out) is
written by the collector, with the deletion itself.

### 13.9 Performance targets

- Public page first render < 1s on a phone; chart data < 100 KB per chart.
- Server-rendered first paint (LiveView's static render) with titles and meta
  tags, so pages are indexable and links preview properly.
- Open Graph images per channel and stream (later): a server-rendered SVG
  summary card converted to PNG, so shared links show the channel's numbers.
- A visitor on a live page costs one LiveView process with no chart data in
  it; thousands of concurrent visitors fit on the same server.

### 13.10 Public read API

Other applications read our data at `/api/v1`, with a key an admin issues
by hand (`/admin/api-keys`); `API.md` at the repo root documents it and is
what the owner sends with a key. Its format is a contract (`v1` only gains
fields), kept apart from `/data/v1`, which follows our charts and answers
our pages only (§13.5).

- **Keys** (`api_keys`, an admin table): a name and contact, the key's
  SHA-256 (the key, `kt_` and 43 characters, is shown once), its first
  characters to tell keys apart, what it reaches, its limits, expiry,
  revocation, last use (written at most every 5 minutes). Sent as
  `Authorization: Bearer`, never in the URL. A key is looked up at most
  every 30 seconds per web node, so a revoked or edited key takes effect
  within 30 seconds. Created, edited and revoked keys are audited.
- **Channels** (`ApiKeys.Access`, pure): a regular key reaches every
  channel or chosen channels and groups; within that, a public channel
  fully, a live-only one only "now" (`/now`, `/live`), a hidden one never.
  A channel or stream the key doesn't reach is a 404, like one that
  doesn't exist.
- **Scopes:** `channels` (the list, streams, a stream's timeline), `live`,
  `viewers` (with the heatmap), `chat`, `followers`, `support` (granted by
  the key, whatever `support_page_public` says), `categories`. A stream
  row carries only the figures of the key's scopes.
- **Limits** per key: requests a minute (600 by default, counted per key
  on each web node, or per key and address for a shared key, one built
  into an app such as KickPlus; 60 a minute per address without a valid
  key), how far
  back it reads (`from` moved forward, `"clamped": true`), the finest
  resolution (per-minute active chatters refused below it), the addresses
  it works from (CIDRs), an end date.
- **Admin keys** reach every channel, hidden ones included, every scope,
  and the logged chat of channels with chat logging on
  (`/channels/:slug/chat-log/messages` and `/events`, a page at a time).
  The admin page asks for them to be kept to people who could be admins,
  and suggests limiting their addresses.
- `/streams/:id` and its chatters take `from`, so a client following a
  live stream (KickPlus's chart polls the last 15 minutes every minute)
  doesn't fetch the whole stream each time.
- Endpoints reuse the site's queries (`Series`, `Reports`), which don't
  filter by visibility; the key's access decides. Same rules as the site:
  `null` is unknown, gaps are listed, at most 2 000 points a series,
  estimates labelled. Answers have an ETag and are `private` to the
  client.

## 14. Collection rules

- **Gaps are recorded as gaps.** A failed poll writes nothing, never a zero.
  No answer is not the same as offline. Every gap lands in `coverage`.
- **Hours watched** = Σ `viewers × min(Δt, 75s)`: 75s tolerates a poll a
  few seconds late, while a missed poll (a 120s gap) is filled by at most
  15s, never interpolated.
- **Events are idempotent** (unique `message_id`) and **order-independent**
  (event timestamps and `started_at`, never arrival order).
- **UTC everywhere, channel timezone at read time**: daily and weekday
  figures are built from UTC hours in the channel's timezone; a stream that
  crosses midnight counts for the day it started.
- **Ack after commit**; the receiver answers Kick only after a publisher
  confirm or a spool write.
- **Webhooks lead, polling corrects**: stream state and metadata from events,
  the 60s `/livestreams` poll repairs starts, ends and metadata missed; the
  5-minute `/channels` poll follows renames.
- **Metric, sessionizing, envelope and signature code is pure** and tested;
  it is where bugs silently corrupt history.
- **Batch and back off**: 50 channels per public API request, respect 429;
  v2 requests spread out, one channel at a time.
- **Chat and v2 are optional**: if the chat feed or v2 fails, everything else keeps
  collecting.
- **Estimates are labeled** (revenue, anything modeled).

## 15. Deployment and redundancy

### 15.1 Services

| Service | Image | Redeployed | Down means |
|---|---|---|---|
| `receiver` ×2 | `ingress/receiver` | Rarely, one at a time | Nothing, while the other answers |
| `rabbitmq` | official | Rarely | Receivers spool to disk; nothing lost |
| `collector-a`, `collector-b` | `app`, `ROLE=collector` | When tracking changes, the standby is updated and takes over; the other keeps the previous build | One down: the other collects (within a second after a clean stop or a crash, ~7s if the leader freezes). Both down: events wait in the queue; polls and chat come from the shadow's backfill (§10.5) |
| shadow (second VPS) | `app`, `COLLECTOR_MODE=shadow`, own database | With the collectors | Nothing, while the primary side collects; the main VPS down, it is what still collects |
| `web-a`, `web-b` | `app`, `ROLE=web` | Often, one at a time | One down: Caddy sends everyone to the other. Both down: site down; collection unaffected |
| `db` | TimescaleDB | Rarely | Collection continues into the leader's journal and is written when it is back; the consumer stops acking, events wait in the queue; the site is down |
| `caddy` | official, or the host's own Caddy (it imports `caddy/sites.caddy`) | Rarely | Ingress unreachable (see stage 2) |

The app's containers (web, collectors, receivers) are run by Kamal and
deployed with deploy-kit (§19.1), each pair one at a time by its group
(`.kamal/groups/`): `kit group deploy web` redeploys only the website; the
receivers, the queue and the collectors keep running the images they have
(images are named by commit, and a plain `kamal deploy` that would touch
the collectors is refused). The database, the queue and Caddy are
compose's (`deploy/compose.single.yml`), on the same Docker network.

### 15.2 Stages

**Stage 1: one VPS.**
Caddy → two receivers (`lb_policy first`, active health checks) → RabbitMQ
(single node) → two collectors, one collecting (§10.1). Covers receiver
crashes and updates, collector crashes and updates, and database restarts;
app deploys never touch webhook intake.

**Stage 2: the shadow machine.**
A second machine that fails independently of the main VPS (another
provider or network, its own power; it needs no open port), linked to it
by Tailscale. It runs the same receiver image as a **backup receiver**,
with its own spool, publishing to the main RabbitMQ over Tailscale (the
main VPS publishes AMQP on its private address only), and the **shadow
collector** (§10.5), so polls and chat are collected through an outage
too and backfilled after it. Webhooks reach the backup through a
**Cloudflare Worker** on the webhook hostname (`ingress/worker`): each
delivery goes to the main VPS first and, if it can't take it (no
connection, a timeout, a 5xx), the same request goes to the backup through
its Cloudflare Tunnel. Per request, not by health check, because Kick
doesn't seem to redeliver a webhook that failed. Covers the main VPS or
Caddy going down: events are received and spooled on the backup until
RabbitMQ is back.

**Stage 3 (if ever needed): a redundant queue.**
A 3-node RabbitMQ cluster (quorum queues replicate across nodes), or managed
RabbitMQ (CloudAMQP), or another queue with its own Broadway producer. No
change to the app beyond producer config.

### 15.3 Deploy rules

- Migrations are **expand-then-contract**: add first, remove only once no
  running code uses it. `collector` and `web` may run different versions for a
  while, and the standby collector deliberately runs the **previous** build
  (the rollback), so a contract step ships only once the build before the
  current one no longer uses what it removes: one deploy later than "no
  running code".
- **The shadow lags on purpose** (§10.5): the main VPS's backfill reads
  the shadow's database, written by a build up to `KT_SHADOW_SOAK` older.
  A column the backfill starts reading there ships at least a soak after
  the migration that adds it (in practice: the migration in one release,
  the backfill reading it in a later one, once the follower has brought
  the migration to the shadow).
- The receiver never touches the database, so app migrations never affect it.
- The envelope changes only in a backward-compatible way (new optional
  fields); a breaking change means a new `version` and a consumer that reads
  both.
- Redeploy receivers one at a time; the other keeps answering.
- Redeploy the web nodes one at a time too: Caddy health-checks both
  every 2s, keeps a visitor on one (by address) and retries a request on
  the other when one is being replaced.
- A release is run by a person, from their machine, on `main` once CI has
  passed and built the images (`deploy/release.sh`: deploy-kit and Kamal,
  §19.1). Before anything is replaced it checks the branch, a clean and
  pushed tree, CI green for the exact commit and the images' build
  attestations, brings the server's checkout up to the commit and
  decrypts its secrets there, and runs the migrations; after, smoke tests
  through Caddy roll a failed release back. The whole path runs on a
  development machine in the sandbox (deploy-kit's `kit sandbox`,
  `.kamal/sandbox/`: the production stack, deployed by the kit and Kamal
  to a "server" container, with the fake Kick), and is rehearsed there with
  `deploy/rehearsal/rehearse.sh` (the sandbox under load, upgraded step by
  step, with what each step costs measured).
- A release deploys **only what it changes**: a group (collectors, web,
  receivers) is redeployed when something it runs (its image's build
  context, its Kamal config, its secrets file; for the collectors, minus
  what only web nodes run) differs between the build it runs and the
  release. A web-only change leaves collection and the receivers alone,
  so it can't cost a reading or a webhook; `deploy/release.sh --all`
  deploys everything.
- A collector deploy updates **only the standby**, waits for it to be
  healthy, then switches collection to it: the leader restarts in place,
  on the build it had, and its clean stop hands over within a second
  (§10.1). The old leader stays on the previous build as the standby, so
  rolling back is `kit group switch collectors` (collection back to it, a
  second's handover), and the next deploy updates it. The collectors'
  group finds the leader from their status ports; each collector is
  stopped before it's replaced, so two containers never share a journal.
  Stopped builds stay stopped across a Docker daemon restart (restart
  policy `unless-stopped`, never `always`), and a collector whose journal
  is held by another process refuses to start (SQLite's exclusive lock).
- Migrations run with `lock_timeout = 5s`: one that would queue behind
  the collector's writes (and hold every later write behind it) fails and
  is retried at a quieter moment; the collectors' journals absorb the wait.

## 16. Open questions

Answered:

- ~~Is follower count in the public API?~~ No. Totals from v2 (§2.3), gross
  follows from `channel.followed`.
- ~~Batching limits?~~ 50 channels per request for `livestreams` and
  `channels`.
- ~~Is there a "stream started" signal?~~ Yes, `livestream.status.updated`,
  subscribable with the app token; the same event signals the end.
- ~~How often does Kick refresh `viewer_count`?~~ About every 60s (§2.1).
- ~~Are the `channels` subscriber-count fields filled for channels that
  haven't authorized us?~~ Yes (§2.1); now tracked every 5 minutes.
- ~~Does Pusher accept connections without auth?~~ Yes, from a home machine
  (§2.4). Its Centrifugo successor takes a guest token, no account.

Partly answered:

- **Sub, gift and Kicks webhooks with the app token:** delivered in
  production for channels that never authorized us (KICK.md §4.1), but
  not recorded into fixtures yet. Seven of the ten event types are still uncaptured:
  `channel.subscription.new`, `.renewal`, `.gifts`, `kicks.gifted`,
  `moderation.banned`, `channel.reward.redemption.updated` and
  `chat.message.sent`. Record a busy channel where people subscribe, gift
  and get timed out. Until then the simulator's shapes for them follow the
  documentation, and must be re-checked against a recording.
- **Public API rate limits:** no rate-limit headers are sent, so the limits
  are unknown. We don't probe for them; stay batched and back off on 429.

Still open:

1. **Kick's webhook retry policy:** stop the ingress, trigger an event, watch
   whether and when it is delivered again. Decides how urgent stages 2 and 3
   are.
2. ~~Does v2 answer from the VPS?~~ Yes: production has read followers
   from the VPS since 2026-09-24 without a failed reading (KICK.md §5.1).
3. **Chat feed limits** per connection or IP. From a datacenter IP Pusher
   worked: production kept every channel's socket up from the VPS; the
   same is to be seen of Centrifugo. Host events:
   answered and parsed (§2.4).
4. **Outgoing raids:** answered: the hosting channel's `channel.<id>` feed
   carries `ChatMoveToSupportedChannelEvent`.

## 17. Development: recorded payloads and a fake Kick

Two things come **before** any tracking logic: real payloads recorded once,
and a fake Kick built from them. Together they let us develop the pipeline
and the website without hammering Kick's endpoints, and generate as much
data as we want, whenever we want, including the failures that are rare in
real life.

### 17.1 Recording real payloads (once, lightly)

A set of `mix` tasks in `sim/` (`record.api`, `record.v2`,
`record.subscribe`, `record.webhooks`, `record.probe`, then
`fixtures.anonymize`), run by hand
against the real Kick, on one or two channels, for a limited time. The
runbook is `sim/README.md`. They record:

- **Public API:** `/livestreams`, `/channels`, the token endpoint, and error
  responses (401, 404, 429 if seen).
- **v2:** one `channels/<slug>` response per recorded channel.
- **Webhooks:** subscribe the recorded channels through a tunnel and keep
  every delivery **with its headers** (for signature tests), all event
  types we can trigger or wait for.
- **The chat feed:** recorded with `record.pusher` while it was Pusher
  (`fixtures/pusher`); since the move to Centrifugo, by kicksdk's
  `tools/record-realtime.mjs` into kicksdk's fixtures.

Raw recordings go to `sim/recordings/` (git-ignored); tokens, `Authorization`
and v2's `playback_url` are redacted before anything is written. They reach
`fixtures/` only through `mix fixtures.anonymize`: user and channel ids,
usernames and slugs, avatars and every URL, and free text (chat, titles,
bios) are replaced consistently, so the same person stays the same fake
person across files and runs (the mapping stays in `sim/recordings/`). It
reports every text field it kept without a rule, by path only, for review
before committing, and then runs an independent **leak check**: every real
username, slug, chat text and id in the raw files is searched for in the
output (names, chat texts, numeric and string ids, UUIDs), and the run fails
if any is found. (On the first real data it caught the channel id under
`chatroom.chatable_id`, which the rules had missed.) UUIDs (whole, or inside a
longer string such as a media file name) and opaque string ids are replaced
by consistent fakes of the same shape, so links between messages survive;
strings directly in a list get the rules of the list's key. A test also
checks the committed `fixtures/` themselves, raw data or not: no UUID in
them may be a real one. the ids Kick issues to our app for webhook subscriptions
and deliveries are kept, since they also appear in webhook headers. Signed webhook fixtures keep their original
body next to the anonymized one, since re-signing is impossible without
Kick's key; signature tests use the originals, and those files stay out of
the public repo if it ever becomes public.

The same run answers most open questions (§16): retry behavior, refresh
rate of `viewer_count`, rate limits, v2 from the VPS, app-token access to
sub / Kicks events.

The recorder is re-run when Kick changes something (a new event version, a
changed field), and fixtures are versioned with the event version.

### 17.2 The fake Kick (`sim/`)

A standalone Elixir app (Bandit + Plug + WebSock) that **speaks Kick's
protocols**, built from the fixtures:

| Real | Fake |
|---|---|
| `id.kick.com` token endpoint | Issues tokens, expiring, refreshable |
| `api.kick.com/public/v1` | `/livestreams`, `/channels`, `/events/subscriptions`, with the 50-per-request limit and 429s |
| `kick.com/api/v2/channels/<slug>` | `followers_count` and the rest of the shape |
| The realtime chat feed | Kick's Centrifugo as kick.com's chat uses it: the connection and token endpoints, the websocket (Origin checked), connect, subscribe, pings, token refresh and expiry, chat; tests publish hosts |
| Webhook deliveries | POSTs to the ingress URL with all `Kick-Event-*` headers, **signed with the simulator's own key pair** |

The app and ingress point at it purely **through configuration**
(`KICK_API_URL`, `KICK_ID_URL`, `KICK_V2_URL`, `KICK_REALTIME_URL`,
`KICK_PUBLIC_KEY`). No code path knows it is talking to a fake; if something
only works against the simulator, that is a bug.

**Scenarios** (plain Elixir or YAML, seeded, reproducible):

- **Channels with profiles:** size (50 to 50 000 viewers), schedule (days,
  start times, durations), viewer curve shape (ramp-up, plateau, decline),
  chat rate and chatter pool, category switches and title changes, follower
  growth, sub / gift / Kicks rates, raids between channels.
- **Fault injection**, switchable per scenario: dropped, duplicated,
  delayed and out-of-order webhooks; webhook retries; 429s, 5xx and timeouts;
  chat feed disconnects; viewer glitches (a sudden 0, a one-reading spike);
  brief stream drops with the same or a new `started_at`; streams crossing
  midnight or lasting over 24h; renamed slugs; banned channels.
- **Controls:** a small HTTP API and CLI to trigger things on demand ("start
  stream on channel X", "raid X → Y with 1 200", "gift 50 subs", "drop the
  socket"), for manual testing and demos.

**Built so far** (2026-09-24): the clock, scenarios and channel profiles,
schedules and viewer curves, the payload builders, the HTTP side (token,
public key, channels, livestreams, webhook subscriptions, v2), signed
webhook delivery with drop and duplicate faults, and a process per channel
that announces streams starting and ending, title and category changes, and
the follows, subs, gifts, Kicks, bans and redemptions of each passing
minute, and a chat feed carrying each stream's chat (Pusher until
2026-10-13; now Kick's Centrifugo, with its endpoints, handshake, pings,
token refresh and close codes, tested with kicksdk's session). The recorder
drives the HTTP side unchanged, and its payload shapes (API, webhooks, chat
frames) are checked against `fixtures/` by tests, so a shape Kick changes
shows up when we re-record. Hosts wait for real payloads (stored raw in
production, §16) before the simulator sends them. A control API (`/_sim`) and CLI (`mix sim.ctl`)
drive it by hand: start or end a stream now, change title or category,
send any event, move or speed up the clock, drop the next N webhooks, set
faults, disconnect chat clients, expire tokens. Manual changes are
overrides layered over the schedule, so the simulation stays a function of
time. Still to come: bulk mode (phase 2).

**Two modes:**

1. **Live mode:** the simulator runs in real time (or a faster clock for
   the simulator only) and the whole pipeline runs against it: ingress →
   RabbitMQ → collector → database → site. Used to develop and test the
   pipeline end to end.
2. **Bulk mode** (after phase 2, see below): generates **months of history** for dozens or hundreds of
   channels in minutes, written straight into the raw fact tables with the
   same shapes the pipeline would produce. Used to develop the website,
   charts, rollups and performance at realistic volume (§6), without waiting
   for real time to pass. Bulk data is tagged so it can never mix with real
   data (separate database in practice).

The simulator is also what the automated end-to-end tests run against.

### 17.3 Tests alongside features

Tests are written **with** each feature or logic change, not in a later
phase:

- Pure modules (sessionizer, metrics, envelope, signature, parsers) get unit
  tests, and **property tests** (StreamData) for anything that must survive
  random orders, duplicates and gaps.
- Parsers are tested against the recorded fixtures.
- Pipeline pieces get integration tests against the simulator, with real
  TimescaleDB and RabbitMQ in containers.
- A change to a metric or the sessionizer comes with a test showing the
  before and after.
- Unknown figures: one test sets every nullable column of the collected and
  derived tables (read from the schema) to NULL and loads every page and data
  endpoint, so a reader that adds, rounds or compares a figure without
  handling "unknown" fails in CI, not in production.

## 18. Operations and legal

Done once the core logic and features work (§20, phase 5), **before real
data collection starts in earnest**.

### 18.1 Backups

The collected history can't be fetched again from Kick; losing the database
loses it for good.

- Continuous Postgres backups with point-in-time recovery (**WAL-G**, built
  into the database image, `deploy/db`), encrypted before they're written,
  to a volume of their own on the VPS, mirrored to **Filen** every 5
  minutes (rclone): at most a minute lost with the database, at most 5
  with the VPS. WAL-G can write to S3-compatible storage instead.
- **Restore tested regularly**, scripted, from the copy on Filen into a
  scratch database, with a check that row counts and a few metrics match.
- Archiving that falls behind is alerted (§18.2): a failing push makes
  Postgres keep every WAL segment, until the disk is full.
- Also backed up: RabbitMQ definitions, `deploy/` config, encrypted secrets.
  Receiver spools are short-lived and not backed up.

### 18.2 Alerts

Notifications (Telegram, a Discord/Slack webhook or ntfy), not just dashboards, sent
after the check is recorded (a failing target never makes one repeat), with many
problems of one kind at once combined into one message, when:

- no collector is collecting, or the standby is gone (from the
  collectors' heartbeat rows, checked by the web role too: a dead
  collector can't report itself);
- a collector's journal has writes waiting for the database for more than
  5 minutes, or writes set aside because they can't be applied;
- a channel is live but no viewer readings arrive;
- no webhooks arrive while channels are live;
- the dead-letter queue grows, or the consumer falls behind;
- a chat socket stays disconnected;
- coverage for a channel drops below a threshold;
- disk nearly full, a backup fails, a certificate is close to expiry.

Plus an **external uptime check** on the ingress URL and the site, a
**dead man's switch** pinged every minute by the collecting node
(`HEARTBEAT_URL`), and error tracking (**ErrorTracker**, self-hosted in
Elixir, or Sentry), which stores no password, TOTP code or invitation
token: they are scrubbed from its context, as from the logs.

### 18.3 Legal and privacy

- **Kick's developer terms:** read for rules on storing and displaying data,
  and on handing it on (the read API, §13.10, gives other applications our
  data),
  attribution and rate limits. v2 and the chat feed are the grey area; both can
  already be switched off.
- **Public name without "Kick"** in it or its logo (trademark). The repo name
  doesn't matter.
- **Privacy:** GDPR (EU visitors, EU chatters whose ids we store) and
  Tunisia's data protection law. A privacy policy, a stated legal basis
  (legitimate interest), deletion requests (admin, §13.8), and a way for a
  **streamer to ask to be removed**: answered by hiding the channel
  (entirely, or showing only "now" while live, the admin's choice, §13.2),
  or by deleting its data.
- A User-Agent identifying us, with a contact address, on every request to
  Kick.

## 19. Hardening

Done after everything else is set up and working (§20, phase 6).

### 19.1 CI/CD

- On every push: `mix format --check-formatted`, Credo, Dialyzer, tests
  (with TimescaleDB, RabbitMQ and the simulator as services).
- On `main`, images built and pushed to GHCR, one per deployable (app,
  receiver, database), tagged with the commit, labelled for Kamal and
  **attested** (signed provenance from the CI workflow).
- **CI deploys nothing** and holds no key to the server. A person deploys
  with deploy-kit (presets around Kamal, vendored in `.kamal/kit`):
  gates (branch, pushed, CI green for the commit, attestations), then
  each group by its strategy (collectors: standby; web and receivers: one
  at a time), migrations as a separate step before any container is
  replaced (expand-then-contract, §15.3), smoke tests with rollback. The
  app's secrets stay on the server (decrypted there, passed as env files).

### 19.2 Data quality

- Outlier detection on viewer readings (a sudden 0 mid-stream, a one-reading
  spike): **flagged, never deleted**, and excluded from peaks when flagged
  (`Metrics.Outliers` → `viewer_flags`, rebuilt with the rollups; drawn as
  hollow markers on the stream chart).
- Strict parsing, with an **alert when a payload changes shape** (missing
  field, unknown event version): `Events.Shape` checks every stored event,
  counts problems in `payload_issues`, and the alerts and health page show
  them; the event is stored anyway, to replay once handled.
- Server clocks synced (NTP); an alert when the median delay between Kick's
  send time and our receive time passes 30 seconds.
- Edge cases from §17.2's fault list covered by tests and handled in the
  sessionizer.

### 19.3 Security

- Rate limits on public pages and `/data` (PlugAttack: pages 120/min,
  `/data` 600/min, counted before its page token is checked, `/api` per key
  (600/min by default) and 60/min per address without a valid key, admin logins 10/min and a one-hour ban after 20 failures
  in 10 minutes), keyed on the visitor's address as our own proxies saw it.
- Security headers (CSP with a per-request script nonce, HSTS, frame
  options), from the app and again from Caddy.
- **Sobelow** (static security analysis) and **mix_audit** (vulnerable
  dependencies) in CI.
- Secrets encrypted in the repo (sops + age), never committed in clear.
- Admin behind the private network in production, TOTP enforced.

### 19.4 Audience anomalies (admin only, proof of concept)

Signs that a stream's audience may not be what its viewer count says
(viewbots), for an admin to review: `/admin/anomalies`, never on the
public site. None is proof: a front-page placement, a followers-only chat
or a watch party can look the same, so the page says what was seen and
the figures it rests on, not a verdict.

The page lists every finding across the channels, most recent first
(from each channel's latest 20 streams): when, the channel and its
stream, the kind and the figures. A row opens its stream: all its
findings, the stream's chart with them shaded, and its figures against
the channel's usual ones.

- **Rules, not a model** (`Metrics.Anomalies`, pure): each finding is a
  plain rule with its evidence, so it can be checked and argued with.
  - *Jump without chat*: the median of the 5 readings after a point is
    at least 100 viewers and 30% above the 5 before, and chatters per
    minute rose by less than a quarter as much. Not in the first 15
    minutes (the start's ramp), nor within 5 minutes of an incoming host
    (`hosted_by`).
  - *Drop without chat*: the same downwards, with chat carrying on. Not
    in the last 10 minutes, nor near an outgoing host (`hosting`).
  - *Flat viewer count*: for 20 minutes or more, at 100 viewers or more,
    the median change between readings is under a quarter of the
    channel's usual (at most 1%, and always under 0.2%).
  - *Full audience at the start*: the first three readings are at least
    60% of the level after the first 15 minutes, well above the channel's
    usual start, with no host and no stream ending in the 30 minutes
    before.
  - *Little chat for the viewers*: chatters per minute per viewer under
    half the channel's usual.
  - *Few follows for the hours watched*: under a third of the channel's
    usual follows per 1 000 hours watched (only when follows are known
    and the stream had 50 hours watched or more).
- **Against the channel's own streams**: "usual" is the median over its
  30 earlier ended, not excluded streams, and is unknown with fewer than
  5 that have the figure. There's no comparison across channels yet.
- **Only what was observed**: chat is compared only in minutes chat
  coverage covers, windows never cross a gap in the readings, and a
  figure that can't be computed is shown as "–".
- **Computed when the page is opened**, from tables kept forever
  (`viewer_samples`, `chat_minutes`, `channel_events`, `coverage`,
  `stream_stats`); nothing is stored, so a changed rule applies to every
  stream at once.
- **Not yet**: per-chatter signals (one-message accounts, returning
  chatters, chatting in several channels at once, account age from user
  ids), comparison with similar channels, and admin verdicts on streams
  to tune the rules against.

## 20. Next steps

Tests are written alongside every step (§17.3), not as a step of their own.

**Phase 0: set up and record**

1. Register a Kick app, get client id and secret.
2. `contracts/envelope.md` + schema.
3. The recorder (§17.1): record API, v2, webhooks (through a tunnel) and
   Pusher for one or two channels; anonymize into `fixtures/`. Answer
   the open questions (§16) along the way.

**Phase 1: the fake Kick**

4. `sim/`: token endpoint, public API, v2, Pusher, signed webhook sender,
   built from the fixtures.
5. Scenarios with channel profiles and fault injection; control API and CLI.
6. Control API and CLI.

   (Bulk mode moves to phase 2: it writes the raw fact tables, which don't
   exist until the schema does. Everything it needs is already pure and
   time-addressable, so it is a writer over `Schedule.windows_between/3`
   and `Curve`, not new simulation.)

**Phase 2: the pipeline, against the simulator**

7. `mix phx.new` in `app/`, Docker Compose (TimescaleDB, RabbitMQ,
   simulator), first migrations (channels, webhook_events, streams,
   viewer_samples as a hypertable, coverage), `ROLE` switch; every Kick URL
   and key from configuration.
8. `ingress/receiver`: signature verification, publisher confirms, SQLite
   spool; `deploy/rabbitmq` definitions.
9. `Events.Consumer` (Broadway) writing `webhook_events`.
10. `Kick.Token`, `Kick.API`, `Poller` and `ChannelServer` writing viewer
    samples; stream start/end and metadata from events; `Sessionizer`;
    `SubscriptionSync`.
11. `FollowerPoll` (v2), `follows`, support events.
12. `ChatSocket`, the three chat tables, raids and hosts.
13. `Metrics`; `stream_stats`; hourly rollups (job-maintained, see §12.6).
13b. Bulk mode: months of history written straight into the raw tables
    (`mix kick_tracker.bulk`, dev only; 14 days of the default scenario,
    2.4M chat messages, in about a minute).

**Phase 2 built** (2026-09-24). A live run with every piece as its own
process (fake Kick → receiver → RabbitMQ → collector → TimescaleDB): a
stream's start and metadata events opened it and logged its first values,
samples every 60s carried the category, chat minutes were attributed to
it, and follows, a gift and Kicks became rows. With the collector stopped,
a whole stream (start, events, end) was sent: the events waited in
RabbitMQ and were all handled after the restart, the stream recorded with
Kick's exact end, nothing dead-lettered. The run found two bugs the tests
couldn't: the consumer refused its AMQP URL under `mix run` (a lazily
loaded module), and a fresh collector waited up to 15 minutes before
subscribing to webhooks.

**Phase 3: admin core**

14. Auth, add / pause channels, health page.

**Phase 3 built** (2026-09-24). Invitations (`mix kick_tracker.admin.invite`,
then from the admin pages), password + TOTP login, channels added by slug
with a preview and a timezone, pause / resume, and a health page (sources per
channel, coverage over 24h and 7 days, webhook subscriptions, queue depth,
receivers, jobs, LiveDashboard under `/admin/dashboard`). Checked in a
browser against the fake Kick: an invitation accepted, a login with a code,
three channels added and collecting within a minute.

**Phase 4: the public site (on bulk-mode data, then live-mode data)**

15. `/data/v1` endpoints with resolution by range; the ECharts hook and chart
    kinds.
16. Stream page (the richest chart), then channel overview.
17. Home, leaderboards, compare, category pages; caching.
18. Rest of admin: dead letters, reprocess, corrections, annotations,
    privacy, audit log.

**Phase 4 built** (2026-09-24). `/data/v1` JSON with resolution by range,
ETags and cache headers; one ECharts hook (loaded only on chart pages) with
six kinds, table view and CSV; home (live now from one aggregated broadcast
per poll, leaderboards by group and period, notable moments), channel pages
(overview, streams, chat, support, categories), the stream page (stacked
panels, category bands, title ticks, markers, "no data" shading, rolling
active chatters, live appends), compare with chatter overlap, category
pages, search, methodology, privacy and removal pages. Admin: groups,
subscriptions (resync), dead letters (inspect, replay, discard with a
reason), data (exclude and merge streams, annotations, reprocess rollups or
replay events), privacy requests, settings, audit log. Checked in a browser
on 90 days of bulk-mode history (4 channels, 15M chat messages).

**Phase 5: operations and legal (§18), then real collection**

19. Backups with a tested restore.
20. Alerts, uptime checks, error tracking.
21. Kick terms reviewed, public name, privacy policy, removal requests.
22. Point the configuration at the real Kick; start tracking the first real
    channels.

**Phase 5 built, up to step 22** (2026-09-24). WAL-G in the database image;
`deploy/backup/restore-test.sh` restored a base backup plus archived WAL into
a scratch container and passed its checks (rows written after the base
backup came back). Alerts (webhook or Telegram, heartbeat), ErrorTracker,
`/healthz`, host checks. Hide or delete a channel on request; an identifying
User-Agent on every request to Kick; draft privacy and removal pages. App and
receiver images (releases checked to boot, both roles), the stage 1 and 2
compose files, Caddy, production RabbitMQ definitions, sops-encrypted
secrets; runbook in `deploy/README.md`. **Left to the owner:** reading
Kick's developer terms, choosing the public name, a legal review of the
privacy page, and step 22 itself (deploy/README.md, "Going live").

**Phase 6: hardening (§19)**

23. CI/CD.
24. Data quality checks.
25. Security.

**Phase 6 built** (2026-09-24). CI (`.github/workflows/ci.yml`): format,
compile warnings, Credo, Sobelow, `mix deps.audit` and `hex.audit`,
Dialyzer, and the three test suites against real TimescaleDB and RabbitMQ;
images pushed to GHCR from `main`; a manual per-role deploy with
migrations first (`deploy.yml`). Outlier flags, payload shape checks and
the clock drift alert; CSP, rate limits, the visitor's address behind the
proxies. Everything ran locally except the workflows themselves and the
image builds, which need GitHub and hex.pm.

**Collector hardening built** (2026-09-24, §10.1–10.3). Two collectors
with a lease and fencing, every collected write through a local journal
and an exactly-once writer, sources on one behaviour and runner, deploys
standby first, collectors' health checked from web. Tried on a local run
against the real Kick with two collector nodes: a clean stop handed
collection over in under half a second; a 75-second database outage lost
nothing (the leader kept polling, 362 writes waited in its journal and
were written 14s after the database came back, the lease stayed put); a
`kill -9` of the leader was taken over in 16s. The release image booted as
a collector without web secrets, reported healthy, and stopped cleanly in
a second. The run also showed the old failure for real: before the
change, a code reload crash-looped the collector's Manager until the whole
node stopped.

**Fast takeover and the shadow collector built** (2026-09-24, §10.1,
§10.5). A standby now tells a crashed leader (its session ended, the
database didn't restart) from a database restart, and ends the session of
a leader that holds the lock but has gone silent. Tried on the same local
run: a `kill -9` of the leader was taken over in 0.6s (16s before); with
both primary collectors stopped for three minutes, a shadow node with its
own database kept collecting, and the next backfill filled the outage for
all 24 channels (viewers and chat). The run also found two bugs the tests
then covered: a leader process restarting left the previous collection
tree running and couldn't start its own, and lock checks on `pg_locks`
weren't scoped to our database, so a shadow on the same server ended the
primary leader's session every few seconds.

**Deploy rehearsal** (2026-09-24, §15.3). Two web nodes behind Caddy, all
app containers in one cluster, the deploy steps in `deploy/deploy.sh`, and
`deploy/rehearsal/rehearse.sh` running the production stack on a
development machine under load while upgrading it. Measured: no failed
request through web, collector and receiver deploys, a RabbitMQ restart,
a collector killed and a rollback; about 3s during a database restart; no
minute of viewer readings missing; 910 of 910 webhooks stored. Its runs
found four production faults first: the site down from the first deploy
(Caddy's health check redirected to HTTPS), RabbitMQ unable to read its
definitions, the live broadcasts never reaching the site (the nodes weren't
clustered), and deploy script details.

**Later** (not planned yet): history before tracking from v2's VOD list
(marked as imported), streamer accounts via Kick login with private stats and
embeds, Discord notifications, Open Graph images.

**Read API built** (2026-09-28, §13.10, §13.2, §13.5). Two levels of hiding
(live only, hidden), `/data/v1` kept to our pages by a page token, and
`/api/v1` with keys issued from `/admin/api-keys`: channels and scopes per
key, limits, admin keys with logged chat; `API.md` for the keys' holders.
