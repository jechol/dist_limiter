[![mix test](https://github.com/jechol/global_rate_limiter/actions/workflows/mix_test.yml/badge.svg)](https://github.com/jechol/global_rate_limiter/actions/workflows/mix_test.yml)
[![Hex version badge](https://img.shields.io/hexpm/v/global_rate_limiter)](https://hex.pm/packages/global_rate_limiter)
[![License badge](https://img.shields.io/hexpm/l/global_rate_limiter)](https://github.com/jechol/global_rate_limiter/blob/main/LICENSE.md)

# GlobalRateLimiter

GlobalRateLimiter is an in-memory sliding-window rate limiter shared by connected
Erlang nodes. It is intended for low-traffic workloads where simple distributed
coordination is more important than maximum throughput.

It requires Elixir 1.18 or later and Erlang/OTP 25 or later.

## Installation

Add `global_rate_limiter` to the dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:global_rate_limiter, "~> 0.2.0"}
  ]
end
```

## Rate limits

A rate is a `{window_in_milliseconds, limit}` tuple. The following rate allows
three operations in any one-hour sliding window:

```elixir
rate = {60 * 60 * 1_000, 3}
```

The resource can be any Erlang term. Include every dimension that should have
an independent limit:

```elixir
resource = {:password_challenge, client_ip}
```

The same resource with a different rate is tracked independently.

## Immediate consumption

`try_consume/3` either consumes the requested count immediately or returns a
rate-limit error with a retry hint:

```elixir
iex> resource = {:password_challenge, "192.0.2.10"}
iex> rate = {60 * 60 * 1_000, 3}
iex> GlobalRateLimiter.try_consume(resource, rate, 1)
{:ok, 2}
iex> GlobalRateLimiter.try_consume(resource, rate, 2)
{:ok, 0}
iex> GlobalRateLimiter.try_consume(resource, rate, 1)
{:error, {:rate_limited, retry_after_ms}}
iex> GlobalRateLimiter.remaining(resource, rate)
0
```

The number in `{:ok, remaining}` is the capacity left immediately after that
consumption. If the requested count is greater than the rate's limit,
`try_consume/3` returns `{:error, :count_exceeds_limit}` instead of the temporary
`{:error, {:rate_limited, retry_after_ms}}`. The retry value is a millisecond
hint from the current cluster snapshot; another caller may consume the capacity
first.

## Waiting for capacity

`consume/4` blocks until it can atomically consume the requested count:

```elixir
case GlobalRateLimiter.consume(resource, rate, 1, 5_000) do
  {:ok, remaining} ->
    run_limited_operation()

  {:error, :timeout} ->
    retry_later()

  {:error, :count_exceeds_limit} ->
    reject_request()
end
```

Pass `:infinity` explicitly to wait without a deadline:

```elixir
{:ok, remaining} = GlobalRateLimiter.consume(resource, rate, 1, :infinity)
```

The waiting process is monitored. Its queue entry is removed without consuming
capacity if it exits, and a timed-out call also leaves no reservation behind.
Waiters for the same resource and rate are served FIFO on each node. Immediate
`try_consume/3` calls and waiters on other nodes are not part of that local FIFO
ordering, so the library does not promise cluster-wide fairness.

If `count` is greater than the rate's limit, waiting can never succeed and
returns `{:error, :count_exceeds_limit}` immediately. A timeout of `0` only
succeeds when capacity is available immediately.

## Distribution model

Each node records its own consumption in a process registered with `:pg`.
Operations for the same resource and rate are serialized across connected
nodes with a `:global` lock, then all active counters are read to enforce the
cluster-wide limit atomically.

This model has a few operational consequences:

- Nodes must be connected as an Erlang cluster.
- State is held only in memory. Restarting the application or a node discards
  the counters on that node.
- A network partition lets each partition enforce its own view of the limit.
  The combined traffic can therefore exceed the configured limit until the
  cluster reconnects.
- The distributed lock favors simplicity over high throughput.
  GlobalRateLimiter is not designed for hot rate-limit keys.

Counter processes stop automatically after their last record has fallen out of
the sliding window.

## Usage rules for coding agents

The Hex package includes `usage-rules.md`. Projects using
[`usage_rules`](https://hexdocs.pm/usage_rules) can include
`:global_rate_limiter` (or use `:all`) in their `usage_rules` configuration and run
`mix usage_rules.sync` to import the library-specific guidance.
