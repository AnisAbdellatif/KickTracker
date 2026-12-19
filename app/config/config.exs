# This file is responsible for configuring your application
# and its dependencies with the aid of the Config module.
#
# This configuration file is loaded before any dependency and
# is restricted to this project.

# General application configuration
import Config

config :kick_tracker,
  ecto_repos: [KickTracker.Repo],
  generators: [timestamp_type: :utc_datetime]

# Background jobs (project.md §10). Queues and plugins run only on a
# collector; a web node can insert jobs but runs none (see Application).
config :kick_tracker, Oban,
  repo: KickTracker.Repo,
  # Paused at start: only the leading collector runs them (Collector.Leader).
  queues: [
    kick: [limit: 5, paused: true],
    followers: [limit: 2, paused: true],
    alerts: [limit: 1, paused: true],
    transfers: [limit: 1, paused: true],
    # The backfill's rollup jobs (Workers.Backfill), away from `kick`: a
    # build from before they named their channel doesn't run this queue.
    backfill: [limit: 1, paused: true]
  ],
  plugins: [
    {Oban.Plugins.Pruner, max_age: 7 * 24 * 3600},
    {Oban.Plugins.Cron,
     crontab: [
       {"* * * * *", KickTracker.Workers.Alerts},
       {"*/15 * * * *", KickTracker.Workers.SubscriptionSync},
       {"*/5 * * * *", KickTracker.Workers.ProcessEvents},
       {"*/5 * * * *", KickTracker.Workers.Rollups},
       {"17 3 * * *", KickTracker.Workers.Rollups, args: %{"hours" => 48}},
       {"42 4 * * *", KickTracker.Workers.Transfer, args: %{"kind" => "prune"}},
       # Fills our gaps from the shadow collector, when one is configured.
       {"*/5 * * * *", KickTracker.Workers.Backfill},
       {"37 * * * *", KickTracker.Workers.ChatLog, args: %{"prune" => true}},
       {"13 5 * * *", KickTracker.Workers.ChannelAvatar, args: %{"sweep" => true}}
     ]}
  ]

# Configure the endpoint
# Errors are kept in our own database (project.md §18.2), browsable at
# /admin/errors. Resolved errors are pruned after 30 days.
config :error_tracker,
  repo: KickTracker.Repo,
  otp_app: :kick_tracker,
  enabled: true,
  # Passwords, TOTP codes and invitation tokens never reach the database.
  filter: KickTracker.ErrorFilter,
  # Pages that don't exist (404s from crawlers and stale links) aren't errors.
  ignorer: KickTracker.ErrorIgnorer,
  plugins: [{ErrorTracker.Plugins.Pruner, max_age: :timer.hours(24 * 30)}]

# Nor the logs: any param whose name contains one of these is logged as
# [FILTERED] (the same list as KickTracker.ErrorFilter.secret_keys/0).
config :phoenix,
  filter_parameters: ~w(password secret token code totp otp cookie authorization signature)

config :kick_tracker, KickTrackerWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [html: KickTrackerWeb.ErrorHTML, json: KickTrackerWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: KickTracker.PubSub,
  live_view: [signing_salt: "aZRpRx1S"]

# Configure LiveView
config :phoenix_live_view,
  # the attribute set on all root tags. Used for Phoenix.LiveView.ColocatedCSS.
  root_tag_attribute: "phx-r"

# Configure the mailer
#
# By default it uses the "Local" adapter which stores the emails
# locally. You can see the emails in your browser, at "/dev/mailbox".
#
# For production it's recommended to configure a different adapter
# at the `config/runtime.exs`.
config :kick_tracker, KickTracker.Mailer, adapter: Swoosh.Adapters.Local

# Configure esbuild (the version is required)
config :esbuild,
  version: "0.25.4",
  kick_tracker: [
    args:
      ~w(js/app.js --bundle --splitting --format=esm --target=es2022 --outdir=../priv/static/assets/js --external:/fonts/* --external:/images/* --alias:@=.),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

# Configure tailwind (the version is required)
config :tailwind,
  version: "4.3.0",
  kick_tracker: [
    args: ~w(
      --input=assets/css/app.css
      --output=priv/static/assets/css/app.css
    ),
    cd: Path.expand("..", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

# Configure Elixir's Logger
config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id]

# Use Jason for JSON parsing in Phoenix
config :phoenix, :json_library, Jason

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
import_config "#{config_env()}.exs"
