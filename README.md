<p>
  <a href="https://monitor.io">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="https://cdn.cronitor.io/static/img/monitorio-logo-dark.svg">
      <source media="(prefers-color-scheme: light)" srcset="https://cdn.cronitor.io/static/img/monitorio-logo-light.svg">
      <img alt="Monitor.io" src="https://cdn.cronitor.io/static/img/monitorio-logo-light.svg" width="222" height="28">
    </picture>
  </a>
</p>

# Monitorio Ruby Library

![Tests](https://github.com/monitor-io/monitorio-ruby/workflows/Test/badge.svg)
[![Gem Version](https://img.shields.io/gem/v/monitorio?color=brightgreen)](https://rubygems.org/gems/monitorio)

> Moved from `cronitorio/cronitor-ruby` ([`cronitor`](https://rubygems.org/gems/cronitor) on RubyGems).

[Monitor.io](https://monitor.io/) is production monitoring for developers and their agents — error tracking, cron and background job monitoring, uptime checks, heartbeats, web analytics, and status pages in one tool. Use the Ruby SDK (`monitorio`) to capture errors, monitor background jobs and scheduled tasks, send custom telemetry, and configure monitors via the API. See the [Monitor.io docs](https://monitor.io/docs) for full reference guides.

In this guide:

- [Installation](#Installation)
- [Monitoring Background Jobs](#monitoring-background-jobs)
- [Sending Telemetry Events](#sending-telemetry-events)
- [Error Tracking](#error-tracking)
- [Integrations](#integrations)
- [Configuring Monitors](#configuring-monitors)
- [Package Configuration & Env Vars](#package-configuration)
- [Migrating from `cronitor`](#migrating-from-cronitor)
- [Contributing](#contributing)

## Installation

```
gem install monitorio
```

Or add it to your `Gemfile`:

```ruby
gem 'monitorio'
```

## Monitoring Background Jobs

The `Monitorio#job` helper will send telemetry events before calling your block and after it exits. If your block raises an exception a `fail` event will be sent (and the exception re-raised). The `fail` event has the message of the exception, at most its last 1600 characters. URL credentials, values of credential-looking keys (`password=...`, `Authorization: Bearer ...`) and card numbers in it are replaced with `[Filtered]`; the Sidekiq and ActiveJob integrations do the same. A message that your code gives to `monitor.ping(message: ...)` is sent as it is.

```ruby
require 'monitorio'
Monitorio.api_key = 'api_key_123'

Monitorio.job 'important-job' do
    ImportantJob.new(Date.today).run()
end
```

### Integrating with Sidekiq
Sidekiq job monitoring and error capture are built directly into this gem. See [Sidekiq](#sidekiq) under Integrations below.


## Sending Telemetry Events

If you want more control over when/how [telemetry pings](https://monitor.io/docs/telemetry-api) are sent,
you can instantiate a monitor and call `#ping`.

```ruby
require 'monitorio'
Monitorio.api_key = 'api_key_123'

monitor = Monitorio::Monitor.new('heartbeat-monitor')

monitor.ping # a basic heartbeat event

# optional params can be passed as kwargs
# complete list - https://monitor.io/docs/telemetry-api#parameters

monitor.ping(state: 'run', env: 'staging') # a job/process has started in a staging environment

# a job/process has completed - include metrics for Monitorio to record
monitor.ping(state: 'complete', metrics: {count: 1000, error_count: 17, queue_depth: 42, quality_score: 0.98})
```

`metrics:` accepts any metric name and value.

## Error Tracking

Monitorio captures exceptions and messages natively and sends them from a background thread, so your application is not blocked or interrupted by the network: requests time out after `Monitorio.ingest_timeout` (5 seconds by default), a failed send is logged as a warning once and then not again until a send succeeds (a rejected ingest key is logged once, as an error), and capture methods never raise into your code.

Configure `Monitorio.ingest_key`, or set the `MONITORIO_INGEST_KEY` environment variable, using the ingest key from an Error App created in the Monitorio dashboard or via `Monitorio::ErrorApp.create`. `Monitorio.ingest_url` is optional and defaults to `https://ingest.monitor.io`; it is the host for both telemetry pings and error events. EU accounts set it to `https://eu.ingest.monitor.io` (`__EU_MONITORIO_LINK__` still works and is treated the same). See [Keys and hosts](#keys-and-hosts). Envelopes are posted to `/e`, and redirects are not followed:

```ruby
require 'monitorio'

Monitorio.ingest_key = '<ingest_key>'                  # or MONITORIO_INGEST_KEY
# Monitorio.ingest_url = 'https://eu.ingest.monitor.io' # optional, or MONITORIO_INGEST_URL
Monitorio.environment = 'production'                   # optional, or MONITORIO_ENVIRONMENT
Monitorio.release = '5.4.0'                            # optional, or MONITORIO_RELEASE
# Monitorio.project_root = Dir.pwd                     # optional; marks in-app frames and relative paths
# Monitorio.include_local_variables = true             # optional; off by default, sends the local variables of the raising frame
# Monitorio.breadcrumbs_logger = [:logger, :http]      # optional; set [] to disable automatic breadcrumbs
# Monitorio.max_breadcrumbs = 100                      # optional; max breadcrumbs kept per scope
```

If `Monitorio.environment` is not set, error events fall back to `ENV['RAILS_ENV']` then `ENV['RACK_ENV']`. If `Monitorio.release` is not set, error events fall back to `HEROKU_BUILD_COMMIT`, `HEROKU_SLUG_COMMIT`, `KAMAL_VERSION`, a Capistrano `REVISION` file in `Monitorio.project_root`, or `.git/HEAD` in `Monitorio.project_root`. These fallbacks apply to error events only and do not modify `Monitorio.environment` or `Monitorio.release` for telemetry pings.

### Capturing exceptions and messages

```ruby
begin
  import_orders
rescue StandardError => e
  Monitorio.capture_exception(
    e,
    monitor: 'import-orders',
    level: 'error',
    tags: { region: 'us-east-1' },
    extra: { batch: 42 },
    user: { id: 'usr_123', email: 'ops@example.com' },
    contexts: { import: { source: 'csv' } },
    fingerprint: ['import-orders', 'timeout']
  )
end

Monitorio.capture_message(
  'Disk 90% full',
  level: 'warning',
  tags: { host: 'worker-1' },
  extra: { mount: '/var' },
  user: { id: 'usr_123' },
  contexts: { disk: { device: '/dev/nvme0n1' } },
  fingerprint: 'disk-space-warning'
)

# Bound to a monitor and its environment
monitor = Monitorio::Monitor.new('import-orders')
monitor.capture_exception # inside a rescue block, defaults to the current exception ($!)
monitor.capture_message('Import finished with warnings', level: 'warning')
```

`capture_exception` and `capture_message` return the event id String, or `nil` if nothing was sent (for example when `Monitorio.ingest_key` is not configured). Events include the `cause` chain, backtrace frames with five lines of source context, OS and Ruby runtime contexts, hostname, release, and environment. `Monitorio.project_root` (default `Dir.pwd`) determines which stack frames are marked `in_app` and reported relative to your project root: a frame is `in_app` when its file is under `Monitorio.project_root`, except files under `vendor/`, files of gems and files of the Ruby installation. Monitorio groups errors by their `in_app` frames first, so set `Monitorio.project_root` when the process does not start in the project directory. `fingerprint` accepts a String or an Array of strings for custom grouping; it is cut to 32 parts of 1024 characters each. Release, environment, and hostname are cut to 255 characters.

### Scope and breadcrumbs

Attach user details, tags, contexts, extra data, and breadcrumbs globally or inside an isolated `with_scope` block (propagated across fibers and threads spawned inside the block on Ruby 3.2+, and thread-local on older Rubies):

```ruby
Monitorio.set_tag(:service, 'billing')
Monitorio.set_tags(region: 'us-east-1')
Monitorio.set_context(:deployment, { cluster: 'prod-1' })
Monitorio.set_extra(:worker_pid, Process.pid)

Monitorio.with_scope do |scope|
  Monitorio.set_user(id: 'usr_42', email: 'jane@example.com')
  Monitorio.set_tag(:request_id, 'req_abc')
  Monitorio.add_breadcrumb('Charging order', category: 'billing', level: 'info', data: { order_id: 99 })
  scope.transaction = 'OrdersController#charge'
  Monitorio.capture_message('Order processed')
end

Monitorio.clear_breadcrumbs
```

Events merge global scope, then the active isolated scope, then per-call keyword arguments (per-call wins). `Monitorio.scope` returns the current scope object.

Cost on Ruby 3.1 and older: these versions have no fiber storage. While a `with_scope` block or a `Monitorio.job` block (with `Monitorio.ingest_key` set) is open in any thread, the SDK runs a process-wide `TracePoint` for fiber switches, so that two fibers of one thread do not share a scope. Every fiber switch in the process is slower during that time, also in other threads. Measured on Ruby 3.1.6: 200,000 calls of `Enumerator#next` take 56 ms with no open scope and 358 ms inside `with_scope`. Ruby 3.2 and later do not have this cost.

Automatic breadcrumbs are enabled by default (`Monitorio.breadcrumbs_logger = [:logger, :http]`) whenever `Monitorio.ingest_key` is set, keeping up to `Monitorio.max_breadcrumbs` (100) entries per scope:
- `:logger` records stdlib `Logger` entries at or above the logger's level (skipping `Monitorio.logger`). A breadcrumb keeps the first 8 KB of a message. The SDK reads and scrubs only the first 9 KB of a log message, so a long log line costs about the same as a 9 KB line (about 1.5 ms).
- `:http` records `Net::HTTP` requests with method, URL (without query strings or userinfo), and status code (skipping requests to Monitorio's own hosts).

Set `Monitorio.breadcrumbs_logger = []` to disable automatic breadcrumbs.

### Changing or dropping events

`Monitorio.before_send` takes a callable. The SDK calls it once for every event, after its own filters and before the event is cut to size and sent. It gets the event (a Hash with String keys) and a hint. The hint holds the exception object under `:exception` for an exception event, and it is empty for a message. Return the event to send it, or `nil` to drop it.

```ruby
Monitorio.before_send = lambda do |event, hint|
  next nil if hint[:exception].is_a?(Orders::Cancelled)   # drop the event

  event['user']&.delete('email')                           # remove a field
  event
end
```

If the hook raises, the event is dropped and a warning is logged: a hook that removes data and fails never lets the event out as it was. A return value that is not a Hash and not `nil` also drops the event, with a warning. The hook runs on the thread that captures the event, and it does not run for telemetry pings.

### Local variables

Local variable capture is off by default: an event holds no local variables until you turn it on.

```ruby
Monitorio.include_local_variables = true
```

With it on and `Monitorio.ingest_key` configured, the local variables of the raising frame, which include the arguments of that method, are attached to the top frame of the stack trace (up to 50 variables per frame, values inspected and cut to 256 characters). These values leave your machine and are stored with the event, so turn it on only when the code that raises does not hold personal data in its local variables. Sensitive variable names (such as passwords, secrets, tokens, API keys, cookies, sessions, cards, CVV/CVC, SSNs, and PINs) and values containing Luhn-valid 13-19 digit card numbers are replaced with `"[Filtered]"`. Local variables are the first field dropped if an event exceeds the size limit.

The value of a local variable is sent as text. Strings, numbers, symbols, times, arrays, hashes, sets, ranges and structs are sent with their content (arrays and hashes: the first 10 items, 3 levels deep). For any other object the SDK sends only the class name, for example `#<User>`. It does not read the instance variables of the object, so a model object in a local variable does not put its database row in the event. A string local such as `email = params[:email]` is sent as it is, unless its name is sensitive.

Cost, with local variable capture on: the SDK reads the local variables in a `TracePoint` for `raise`. Every `raise` in the process pays for it, also when the exception is rescued and never reported. Measured on Ruby 3.3 without YJIT: about 7 microseconds for each `raise` with two simple locals, about 28 microseconds with 30 locals, and about 0.1 milliseconds when the frame holds large hashes and arrays (the SDK copies at most 300 values for each `raise`). Code that does not raise is not slowed. If your application raises and rescues exceptions at a high rate, leave local variable capture off. With it off the SDK installs no `TracePoint` for `raise`.

### Event size

An event is at most 200 KB of JSON. Monitorio does not store a larger event, and the HTTP response does not report that. When an event is over the limit, the SDK removes data in this order until the event fits:

1. local variables
2. breadcrumbs
3. source context lines around each frame
4. `extra`
5. all but the last 20 frames of each exception
6. request data
7. contexts

The event then has an `extra._trimmed` entry that names what was removed, for example `local variables dropped; breadcrumbs dropped: event over 200 KB`. If the event is still over the limit after step 7, the SDK does not send it and logs a warning.

### Process exit and unhandled exceptions

Uncaught exceptions that terminate the Ruby process (excluding `SystemExit`, `Interrupt`, and `SignalException`) are captured automatically at exit with level `fatal` and mechanism `at_exit`, unless already captured or `Monitorio.capture_exceptions` is `false`.

Queued events are flushed automatically at process exit. Call `Monitorio.flush(timeout: 2.0)` to flush earlier, for example at the end of a short-lived worker or serverless handler.

The exit flush waits at most 2 seconds; events still queued after that are dropped. A process that leaves through `exit!` runs no exit handlers, so a forked worker that ends that way (Resque's default for its job processes) must call `Monitorio.flush` before it exits:

```ruby
pid = fork do
  run_job # captured events are queued in this child process
  Monitorio.flush(timeout: 2.0)
  exit!
end
Process.wait(pid)
```

### Exceptions inside `Monitorio.job`

When a block passed to `Monitorio.job` raises an exception, Monitorio sends a best-effort `fail` ping, captures an unhandled exception event (when `Monitorio.ingest_key` is configured and auto-capture is enabled) bound to the same monitor key and series, and continues to re-raise the original exception.

When `Monitorio.ingest_key` is set, the block runs in its own scope, like a `with_scope` block. User details, tags, contexts, extra data and breadcrumbs that the block sets are on the events of that job only. They are not on the events of the next job or on later events of the same thread.

An exception that was already sent, by `capture_exception` inside the block or by a nested `Monitorio.job`, is not sent a second time. Nested jobs send one event, bound to the innermost job.

Auto-capture defaults to `true`. Setting `Monitorio.capture_exceptions = false` disables all automatic capture (`Monitorio.job` and `at_exit`), or you can opt out per `Monitorio.job` call:

```ruby
Monitorio.capture_exceptions = false

Monitorio.job('import-orders', capture_exceptions: false) do
  import_orders
end
```

Exceptions and messages captured while `Monitorio.job` runs are bound to that monitor and run series automatically via thread-local state. New threads spawned inside a job do not inherit this binding, so pass `monitor:` and `series:` explicitly from worker threads.

### Managing Error Apps and Error Groups

Use `Monitorio::ErrorApp` and `Monitorio::ErrorGroup` with your REST API key (`Monitorio.api_key`):

```ruby
require 'monitorio'

Monitorio.api_key = 'api_key_123'

# Create and manage Error Apps
app = Monitorio::ErrorApp.create(name: 'Billing API')
puts "#{app.key} #{app.ingest_key} #{app.ingest_url}"

apps = Monitorio::ErrorApp.list(page: 1, page_size: 50)
all_apps = Monitorio::ErrorApp.list(auto_paginate: true) # every page; page_size is at most 200
app.update(name: 'Payments API')
app.rotate_key # refreshes app.ingest_key; the old key stops working immediately
app.delete

# Query and triage Error Groups
groups = Monitorio::ErrorGroup.list(app: 'app_0123456789abcdef', status: 'open', env: 'production')
group = Monitorio::ErrorGroup.new('err_0123456789abcdef')
puts group.data[:title]
group.update(status: 'resolved', env: 'production')

events = group.events(env: 'production', limit: 25)
event = group.event(events['data'].first['event_id'])
```

## Integrations

Framework integrations are built into the `monitorio` gem with no extra runtime dependencies. Error capture runs whenever `Monitorio.ingest_key` is configured (and `Monitorio.capture_exceptions` is `true`); integrations never raise into your application.

### Rack

Add `Monitorio::Rack::CaptureExceptions` to your Rack middleware stack:

```ruby
require 'monitorio'
require 'monitorio/rack'

Monitorio.ingest_key = '<ingest_key>'

use Monitorio::Rack::CaptureExceptions
```

Each request runs in an isolated `Monitorio.with_scope` with `scope.request` (URL without query string, HTTP method, query string with filtered values, headers, and `SERVER_NAME`/`SERVER_PORT`) and `scope.transaction` set to the request path. Unhandled exceptions — as well as exceptions stored in `env['rack.exception']` or `env['sinatra.error']` on 5xx responses — are captured with mechanism `rack` and re-raised.

By default `Monitorio.send_default_pii` is `false`:
- Cookies, client IPs, `X-Forwarded-For` / `X-Real-IP` headers, and `user.ip_address` are omitted.
- The request body is not read and not sent. The `Content-Type` and `Content-Length` headers are sent.
- Job arguments are not sent. The event has the types of the arguments instead, for example `["String", "Integer", "Hash(2)"]` in `contexts['active_job']['argument_types']` or `contexts['sidekiq']['arg_types']`.
- The request parameters in a Rails `Parameters: {...}` log line are replaced with `"[Filtered]"`.
- The SDK sets no user data by itself. `Monitorio.set_user` sends what your code gives it.
- `Cookie`, `Authorization`, and `Set-Cookie` header names are kept with values replaced by `"[Filtered]"`.
- Credential-looking keys in query strings, request bodies, and headers (`password`, `secret`, `token`, `api_key`, `authorization`, `cookie`, `session`, `csrf`, `card`, `cvv`, etc.) are always replaced with `"[Filtered]"`. Short words such as `auth`, `pin`, `card`, `pass`, `otp`, and `salt` must be a complete part of the key: `pin`, `user_pin`, and `pinCode` are replaced, `pinned` and `author` are not.
- The same key names are checked in the data that your code gives to the SDK: a tag, a key at any depth of `extra` or of a context, and a key at any depth of the `data` of a breadcrumb. `Monitorio.capture_message('x', extra: { password: 'p' })` sends `"password": "[Filtered]"`. The user that you set is sent as you give it.
- Query values are not sent. Every query parameter keeps its name and its value is replaced: `?page=2&q=jane` is sent as `page=[Filtered]&q=[Filtered]`. A parameter without a value (`?debug`) is sent as it is. This covers `request.query_string`, URLs in request headers such as `Referer`, the Rails `Started ...` log breadcrumb and the path of the `process_action.action_controller` breadcrumb. An `:http` breadcrumb of an outbound request has no query string with both settings.
- With `send_default_pii = true` the query values are sent, but in a query string the parameters named `code`, `otp`, `pin` and `ssn` are also replaced, for example the `code` of an OAuth callback. This covers `request.query_string`, URLs in request headers, the Rails `Started ...` log breadcrumb and the path of the `process_action.action_controller` breadcrumb. A key named `code` in other data, for example in `extra`, is not replaced.

Set `Monitorio.send_default_pii = true` to include cookies, to send the values of query parameters, to populate `user.ip_address` from `X-Forwarded-For` / `REMOTE_ADDR` when not already set on the scope, and to send request bodies (parsed form-urlencoded or JSON bodies under 10 KB, always rewound) and job arguments. Values of credential-looking keys are replaced with `"[Filtered]"` in both.

Data that is sent with both settings, because the SDK cannot know if it is personal:
- The SQL text of `sql.active_record` breadcrumbs in Rails, without its values. Bound values are not sent, and every string or numeric literal in the text is replaced with `?`: `WHERE email = 'jane@example.com' LIMIT 10` is sent as `WHERE email = ? LIMIT ?`. Table names, column names, keywords and placeholders are sent. A string in double quotes is sent only when it reads like a name (`"users"`), so on MySQL a one-word string in double quotes (`name = "jane"`) is sent; write string values in single quotes or bind them. When a string has a backslash before a quote (`'O\'Brien'`), the text stops after that string, because MySQL and PostgreSQL end it in different places.
- Local variables of the frame that raised (see [Local variables](#local-variables)). A job argument or a request parameter that the method holds in a local variable, for example the `email` parameter of `perform(email)`, is sent as the value of that local variable. They are sent only with `Monitorio.include_local_variables = true`.
- The other text of your log lines that become breadcrumbs. Set `Monitorio.breadcrumbs_logger = [:http]` to record no log lines.

Log lines that become breadcrumbs, the message of an exception and the text of `capture_message` are scrubbed with both settings: URL credentials, values of credential-looking keys, and card numbers are replaced with `"[Filtered]"`. The exception object in your application is not changed. With `send_default_pii = false` the SDK also replaces every e-mail address and every IPv4 or IPv6 address in a log line that becomes a breadcrumb, and removes the arguments of an ActiveJob log line. This is done only for log lines: the message of an exception, the text of `capture_message`, tags, `extra` and the user are sent as your code gives them. A number with four parts such as `120.0.0.0` is read as an IP address. A name, a street address or a phone number in a log line is not recognized and is sent.

### Sinatra

Sinatra integrates through the Rack middleware:

```ruby
require 'sinatra/base'
require 'monitorio'
require 'monitorio/rack'

Monitorio.ingest_key = '<ingest_key>'

class App < Sinatra::Base
  use Monitorio::Rack::CaptureExceptions

  post '/orders/:id/charge' do
    charge_order(params[:id])
  end
end
```

When Sinatra matches a route (`env['sinatra.route']`), `transaction` is the route pattern (for example `"/orders/:id/charge"`). This holds for an unhandled error and for `Monitorio.capture_message` or `Monitorio.capture_exception` inside the route. An event that is captured before Sinatra matches a route (for example in a `before` filter), or in a Rack application without a router, has the request path as `transaction`. A transaction that your code sets on the scope is kept. Both raised exceptions and 5xx errors caught by Sinatra (`env['sinatra.error']`) are captured.

### Rails

When `Rails` is loaded, `Monitorio::Railtie` is registered automatically (or you can `require 'monitorio/rails'` explicitly):

```ruby
# config/initializers/monitorio.rb
Monitorio.ingest_key = ENV['MONITORIO_INGEST_KEY']
# Monitorio.send_default_pii = false
# Monitorio.rails_error_subscriber = true
# Monitorio.excluded_exceptions += ['MyApp::NotFoundError']
```

What the Railtie configures:
- **Middleware**: wraps requests in `Monitorio.with_scope` after `ActionDispatch::RequestId` and intercepts rescued exceptions after `ActionDispatch::DebugExceptions` (also reading `env['action_dispatch.exception']`), capturing with mechanism `rails` and `transaction` set to `"Controller#action"`. An error raised while rendering a view gives one event, for the exception that `ActionView::Template::Error` wraps (for example `KeyError`), on every supported Rails version.
- **4xx filtering**: `Monitorio::Railtie` appends `Monitorio::RAILS_DEFAULT_EXCLUDED_EXCEPTIONS` (`ActionController::RoutingError`, `ActiveRecord::RecordNotFound`, etc.) to `Monitorio.excluded_exceptions` unless it was assigned explicitly, and HTTP requests also skip exceptions whose `ActionDispatch::ExceptionWrapper.status_code_for_exception` (after unwrapping `ActionView::Template::Error`) is 4xx. Use `Monitorio.excluded_exceptions += [...]` or `.delete(...)` to customize without dropping the Rails defaults. The list also holds `ActionDispatch::RemoteIp::IpSpoofAttackError`: Rails raises it when the `Client-Ip` and `X-Forwarded-For` headers of a request disagree, any client can cause it, and its message holds the addresses from those headers. If you assign `Monitorio.excluded_exceptions` yourself, keep this class in your list unless you want those addresses in an event.
- **Parameter filtering**: filters request query strings and, with `send_default_pii = true`, request bodies and ActiveJob arguments through `Rails.application.config.filter_parameters` (`ActiveSupport::ParameterFilter`) in addition to Monitorio's default denylist.
- **Breadcrumbs**: subscribes to `ActiveSupport::Notifications` for `process_action.action_controller`, `sql.active_record` (SQL without binds, skipping `SCHEMA`), `perform.active_job`, and `render_template.action_view` (paths relative to `Rails.root`), capped by `Monitorio.max_breadcrumbs`. On Rails 7.0, lines written to `Rails.logger` do not become breadcrumbs: `ActiveSupport::Logger` 7.0 has its own `add` method (in `ActiveSupport::LoggerThreadSafeLevel`) that does not call `Logger#add` of the standard library, where the SDK records log lines. Rails 7.1 and later record them. The breadcrumbs from `ActiveSupport::Notifications` are the same on all versions.
- **`Rails.error` subscriber (Rails 7.0+)**: enabled by default. Reports from `Rails.error.handle`, `Rails.error.record`, and `Rails.error.report` are captured with their `handled` flag, `severity` mapped to event `level`, and `context` attached as `contexts['rails.error']`. Cache-store noise (`*.active_support`) and exceptions already captured by middleware or ActiveJob are skipped. Set `Monitorio.rails_error_subscriber = false` to opt out.
- **Defaults**: `Monitorio.project_root` defaults to `Rails.root.to_s` (unless explicitly set) and error event `environment` defaults to `Rails.env`. `Monitorio.logger` is left unchanged.

### ActiveJob

In Rails, `Monitorio::Railtie` instruments `ActiveJob::Base` automatically for all jobs:
- Every execution runs in `Monitorio.with_scope` with `transaction` set to the job class name, `contexts['active_job']` (`job_class`, `job_id`, `provider_job_id`, `queue_name`, `executions`, `enqueued_at`, and `argument_types`, or filtered/truncated `arguments` with `send_default_pii = true`), and tags `job_id`, `queue`, and `provider_job_id`.
- Exceptions escaping `perform` are captured with mechanism `active_job` and re-raised. When a job runs on the Sidekiq adapter and `Monitorio::Sidekiq` is active, ActiveJob skips duplicate capture so only one event is sent.

To also send Monitorio job monitoring pings (`run` / `complete` / `fail`) and link error events with `cronitor.monitor` and `cronitor.series` tags, include the `Monitorio::ActiveJob` concern (replacing the standalone `cronitor_activejob` gem):

```ruby
class ChargeOrderJob < ApplicationJob
  include Monitorio::ActiveJob
  monitorio_key 'charge-order' # optional; defaults to class name
  # monitorio_disabled true    # optional; disables pings for this job

  def perform(order_id)
    # ...
  end
end
```

Jobs that do not include `Monitorio::ActiveJob` still receive automatic error capture without sending monitor pings.

### Rake

When `Rake` is loaded (in Rails via `rake_tasks` or standalone via `require 'monitorio/rake'`), exceptions escaping a Rake task are captured with mechanism `rake`, and with `transaction` and the `rake_task` tag set to the name of the task that raised (without task arguments), then flushed before Rake exits (without double-capturing in the `at_exit` hook).

### Sidekiq

Sidekiq monitoring and error capture are built into `monitorio` as `Monitorio::Sidekiq` (supporting Sidekiq 6.5 through 8.x):

- **Auto-registration**: when `Sidekiq` is loaded (before `monitorio`, via Rails, or via `require 'monitorio/sidekiq'`), `Monitorio::Sidekiq::ServerMiddleware` is registered automatically in `Sidekiq.configure_server`. Set `Monitorio::Sidekiq.auto_enable = false` before Sidekiq starts to keep the middleware out of the chain (then there are no pings and no error events from Sidekiq jobs), or add the middleware manually (Sidekiq deduplicates by class).
- **Error capture**: independent of job monitoring. Whenever `Monitorio.ingest_key` is set, every failed job attempt is captured in an isolated `Monitorio.with_scope` with mechanism `sidekiq`, `transaction` `"Sidekiq/<Class>"` (using the wrapped ActiveJob class name when present), `contexts['sidekiq']` (with `arg_types`, or filtered/truncated `args` with `send_default_pii = true`), and tags `jid` and `queue` — even if `Monitorio.api_key` is unset or `monitorio_disabled: true`.
- **Job monitoring**: when `Monitorio.api_key` or `Monitorio.ingest_key` is set, the middleware sends `run`, `complete`, and `fail` telemetry pings for every job of every worker class, and Monitorio creates a monitor for each worker class. This needs no setup. To stop it:
  - Set `Monitorio.auto_discover_sidekiq = false` (or `MONITORIO_AUTO_DISCOVER_SIDEKIQ=false`). No worker class is then monitored, unless it has `sidekiq_options monitorio_enabled: true`.
  - Or set `sidekiq_options monitorio_disabled: true` in a worker class to leave out that class only.

  `sidekiq_options monitorio_key: 'my-key'` sets the key of the monitor; the default is the name of the worker class. For monitored jobs, captured errors carry `cronitor.monitor` and `cronitor.series` tags linking them to the monitor run. The message of a `fail` ping is the message of the exception, with secrets replaced as described in [Monitoring Background Jobs](#monitoring-background-jobs).

```ruby
class BillingWorker
  include Sidekiq::Job
  sidekiq_options monitorio_key: 'billing-worker'
  # sidekiq_options monitorio_disabled: true
  # sidekiq_options monitorio_enabled: true # when Monitorio.auto_discover_sidekiq = false

  def perform(account_id)
    # ...
  end
end
```

For Sidekiq Enterprise Periodic Jobs or `sidekiq-scheduler`, schedule syncing is available at:

```ruby
Monitorio::Sidekiq::PeriodicJobs.sync_schedule!
Monitorio::Sidekiq::SidekiqScheduler.sync_schedule!
```

**Migrating from `sidekiq-cronitor`**: remove `gem 'sidekiq-cronitor'` from your `Gemfile` and remove the manual `Sidekiq::Cronitor::ServerMiddleware` registration: the middleware that `monitorio` registers sends the pings (same `sidekiq_options` and `Monitorio.auto_discover_sidekiq` behavior). You can keep `sidekiq-cronitor` for a time. While `Sidekiq::Cronitor::ServerMiddleware` is in the chain, it sends the pings and `Monitorio::Sidekiq::ServerMiddleware` sends none, so no ping is sent two times; an error event then has the `cronitor.monitor` tag but no `cronitor.series` tag.

## Configuring Monitors

### YAML Configuration File

You can configure all of your monitors using a single YAML file. This can be version controlled and synced to Monitorio as part of
a deployment or build process. For details on all of the attributes that can be set, see the [Monitor API](https://monitor.io/docs/monitor-api) documentation.

```ruby
require 'monitorio'
Monitorio.api_key = 'api_key_123'

# read config file.
Monitorio.read_config('./monitorio.yaml')

# sync config file's monitors to Monitorio.
Monitorio.apply_config

# send config file's monitors to Monitorio to validate correctness.
# monitors will not be saved.
Monitorio.validate_config

# generate a new config file from the Monitorio API.
Monitorio.generate_config
```

The `monitorio.yaml` file (or `./cronitor.yaml` as a fallback when no explicit path is passed to `Monitorio.read_config`) includes four top level keys `jobs`, `checks`, `heartbeats`, and `errors`. You can configure monitors under each key by defining [monitors](https://monitor.io/docs/monitor-api#attributes). Monitors under `errors` have `type: 'error'`; their `error` object and `error.*` assertions are described in the [Errors API](https://monitor.io/docs/errors-api#error-alerting-typeerror-monitors) documentation.

```yaml
jobs:
    nightly-database-backup:
        schedule: 0 0 * * *
        notify:
            - devops-alert-pagerduty
        assertions:
            - metric.duration < 5 minutes

    send-welcome-email:
        schedule: every 10 minutes
        assertions:
            - metric.count > 0
            - metric.duration < 30 seconds

check:
    monitorio-homepage:
        request:
            url: https://monitor.io
            regions:
                - us-east-1
                - eu-central-1
                - ap-northeast-1
        assertions:
            - response.code = 200
            - response.time < 2s

    monitorio-telemetry-api:
        request:
            url: __MONITORIO_LINK__/ping
        assertions:
            - response.body contains ok
            - response.time < .25s

heartbeats:
    production-deploy:
        notify:
            alerts: ['deploys-slack']
            events: true # send alert when the event occurs

errors:
    billing-errors:
        error: # which error events this monitor watches
            apps:
                - app_0123456789abcdef
            level: [error, fatal]
        assertions: # when it alerts
            - error.new = 0
            - error.group_count < 25 over 5 minutes
        notify:
            - devops-alert-pagerduty

```
#### Async Uploads
If you are working with large YAML files (300+ monitors), you may hit timeouts when trying to sync monitors in a single http request. This workload to be processed asynchronously by adding the key `async: true` to the config file. The request will immediately return a `batch_key`. If a `webhook_url` parameter is included, Monitorio will POST to that URL with the results of the background processing and will include the `batch_key` matching the one returned in the initial response.

### Using `Monitorio::Monitor.put`

You can also create and update monitors by calling `Monitorio::Monitor.put`. This method can handle multiple monitors at once and supports various configurations and options.


#### Usage
```ruby
require 'monitorio'

# Define monitors as an array of hashes
monitors = [
  {
    type: 'job',
    key: 'send-customer-invoices',
    schedule: '0 0 * * *',
    assertions: ['metric.duration < 5 min'],
    notify: ['devops-alerts-slack']
  },
  {
    type: 'check',
    key: 'Monitorio Homepage',
    request: { url: 'https://monitor.io' },
    schedule: 'every 60 seconds',
    assertions: [
      'response.code = 200',
      'response.time < 600ms'
    ]
  },
  {
    type: 'error',
    key: 'new-billing-errors',
    error: { apps: ['app_0123456789abcdef'] },
    assertions: ['error.new = 0'],
    notify: ['devops-alerts-slack']
  }
]

# Options hash with monitors array
options = {
  monitors: monitors,
  format: 'json', # Optional, can be 'json' or 'yaml'
  rollback: false, # Optional, default is false
  timeout: 10 # Optional, specify request timeout in seconds
}

# Create or update monitors
Monitorio::Monitor.put(options)
```

#### Parameters
- `monitors`: An array of monitor configuration hashes.
- `options`: A hash containing:
  - `:monitors`: An array of monitor hashes (required).
  - `:format`: String, format of the request ('json' or 'yaml'). Default is 'json'.
  - `:rollback`: Boolean, indicates whether to rollback on failure. Default is `false`.
  - `:timeout`: Integer, request timeout in seconds. Falls back to `Monitorio.timeout` if not specified.

#### Return Value
Depending on the `:format` option, this method returns:
- For JSON: An array of `Monitorio::Monitor` instances or a single instance if only one monitor is provided.
- For YAML: The parsed response body.

#### Error Handling
- `ValidationError`: Raised when the API returns a 400 status code, indicating invalid monitor configurations.
- `Error`: Raised for other non-successful responses, indicating issues with connecting to the Monitorio API.

### Pause, Reset, Delete

```ruby
require 'monitorio'

monitor = Monitorio::Monitor.new('heartbeat-monitor')

monitor.pause(24) # pause alerting for 24 hours
monitor.unpause # alias for .pause(0)
monitor.ok # manually reset to a passing state alias for monitor.ping({state: ok})
monitor.delete # destroy the monitor
```

## Package Configuration

The package needs to be configured with your account's `API key`, which is available on the [account settings](https://monitor.io/settings) page. You can also optionally specify an `api_version` and an `environment`. If not provided, your account default is used. These can also be supplied using the environment variables `MONITORIO_API_KEY`, `MONITORIO_API_VERSION`, `MONITORIO_ENVIRONMENT` (all `MONITORIO_*` environment variables automatically fall back to their legacy `CRONITOR_*` equivalents when unset).

```ruby
require 'monitorio'

# your api keys can found here - https://monitor.io/settings
Monitorio.api_key = 'apiKey123'
Monitorio.api_version = '2020-10-01'
Monitorio.environment = 'cluster_1_prod'
Monitorio.ingest_key = '<ingest_key>' # or ENV['MONITORIO_INGEST_KEY']
# host for telemetry pings and error events, defaults to https://ingest.monitor.io, or ENV['MONITORIO_INGEST_URL']
Monitorio.ingest_url = 'https://eu.ingest.monitor.io' # EU accounts; __EU_MONITORIO_LINK__ is treated the same
Monitorio.release = '5.4.0' # or ENV['MONITORIO_RELEASE']
Monitorio.capture_exceptions = true # default true; disables all automatic capture (Monitorio.job and at_exit) when false
Monitorio.project_root = Dir.pwd # default Dir.pwd; used for in_app frames and relative filenames
Monitorio.include_local_variables = true # default false; sends the filtered local variables of the raising frame
Monitorio.breadcrumbs_logger = [:logger, :http] # default [:logger, :http]; set [] to disable
Monitorio.max_breadcrumbs = 100 # default 100
Monitorio.send_default_pii = false # default false; omits cookies, client IPs, and user.ip_address
# class names skipped by integrations; DEFAULT_EXCLUDED_EXCEPTIONS holds only Sidekiq control-flow exceptions
# (in Rails, Monitorio::Railtie appends RAILS_DEFAULT_EXCLUDED_EXCEPTIONS unless excluded_exceptions= is set,
# and HTTP requests also skip 4xx responses via ActionDispatch::ExceptionWrapper)
Monitorio.excluded_exceptions += ['MyApp::NotFoundError']
Monitorio.rails_error_subscriber = true # default true; set false to disable Rails.error subscription
Monitorio.before_send = ->(event, hint) { event } # default nil; change an event, or return nil to drop it

# seconds allowed for calls to the Monitorio REST API
Monitorio.timeout = 20 # defaults to 10 can also be set with ENV['MONITORIO_TIMEOUT']
Monitorio.logger = nil # defaults to Logger.new($stdout)
# seconds allowed for telemetry pings and error events
Monitorio.ingest_timeout = 10 # defaults to 5 can also be set with ENV['MONITORIO_INGEST_TIMEOUT']
```

### Keys and hosts

`Monitorio.ingest_key` alone sends error events and job pings: `Monitorio.job`, `Monitorio::Monitor#ping`, `Monitorio::ActiveJob` and the Sidekiq middleware send their pings with the ingest key when no API key is set, and with `Monitorio.api_key` when it is set. Syncing monitors (`Monitorio::Monitor.put`, `Monitorio.apply_config`, the Sidekiq schedule sync) and every call to the REST API need `Monitorio.api_key`.

Pings and error events go to `https://ingest.monitor.io`. When a host gives no HTTP response (DNS failure, refused connection, TLS failure or timeout), the same request goes to the next host at once: `__MONITORIO_LINK__`, then `https://monitor.io`. With an EU ingest URL the order is `https://eu.ingest.monitor.io`, then `__EU_MONITORIO_LINK__`, and no US host is used. A fallback host that answers with a 2xx or 3xx status after another host gave no response is tried first for the next 5 minutes, until it fails to respond or answers with another status. Any other `Monitorio.ingest_url` (a proxy, a different scheme or port) is the only host that is tried.

## Migrating from `cronitor`

`monitorio` 6.2.0 is the successor to `cronitor` 6.2.0. To migrate:

1. Replace `gem 'cronitor'` with `gem 'monitorio'` in your `Gemfile`.
2. Replace `require 'cronitor'` (and `require 'cronitor/...'`) with `require 'monitorio'` (and `require 'monitorio/...'`).
3. Replace the `Cronitor` module namespace with `Monitorio` (e.g., `Monitorio.api_key`, `Monitorio.job`, `Monitorio::Monitor`, `Monitorio::Rack::CaptureExceptions`, `Monitorio::ActiveJob`, `Monitorio::Sidekiq`).
4. Update environment variables from `CRONITOR_*` to `MONITORIO_*` (all `CRONITOR_*` environment variables continue to work as fallbacks when their `MONITORIO_*` counterpart is unset).
5. Rename `./cronitor.yaml` to `./monitorio.yaml` (`Monitorio.read_config` continues to fall back to `./cronitor.yaml` when `./monitorio.yaml` is not present).
6. Sidekiq worker options (`monitorio_key`, `monitorio_disabled`, `monitorio_enabled`) and ActiveJob DSL helpers (`monitorio_key`, `monitorio_disabled`) also continue to accept legacy `cronitor_*` names.

## Contributing

Pull requests and features are happily considered! By participating in this project you agree to abide by the [Code of Conduct](http://contributor-covenant.org/version/2/0).

### To contribute

Fork, then clone the repo:

    git clone git@github.com:your-username/monitorio-ruby.git


Set up your machine:

    bin/setup


Make sure the tests pass:

    rake spec


Make your change. You can experiment using:

    bin/console


Add tests for your change. Make the tests pass:

    rake spec

Push to your fork and [submit a pull request]( https://github.com/monitor-io/monitorio-ruby/compare/)


## Release a new version

The bump gem makes this easy:

1. `rake bump:(major|minor|patch|pre)`
2. `rake release`
