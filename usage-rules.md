# DistLimiter usage rules

## Choosing an API

- Use `DistLimiter.consume/3` when the operation must either start immediately
  or be rejected. It returns `{:ok, remaining}`, `{:error, :overflow}` when
  current consumption leaves insufficient capacity, or
  `{:error, :count_exceeds_limit}` when the requested count can never fit.
- Use `DistLimiter.wait/4` when the caller may block until capacity is
  available. Prefer a finite timeout in request-handling processes.
- `wait/4` consumes capacity before returning `{:ok, remaining}`. Do not call
  `consume/3` again after a successful wait.
- Do not implement check-then-consume logic with `get_remaining/2`.
  `get_remaining/2` is an observational snapshot; `consume/3` and `wait/4`
  perform the atomic capacity check.

```elixir
resource = {:password_challenge, client_ip}
rate = {60_000, 3}

case DistLimiter.consume(resource, rate, 1) do
  {:ok, _remaining} -> perform_operation()
  {:error, :overflow} -> reject_operation()
  {:error, :count_exceeds_limit} -> reject_invalid_count()
end
```

```elixir
case DistLimiter.wait(resource, rate, 1, 5_000) do
  {:ok, _remaining} -> perform_operation()
  {:error, :timeout} -> retry_later()
  {:error, :count_exceeds_limit} -> reject_operation()
end
```

## Resource and rate design

- A rate is `{window_in_milliseconds, limit}`. The window must be positive and
  the limit must be non-negative.
- The resource may be any Erlang term. Include every dimension that needs an
  independent limit, such as an action and user, tenant, API key, or IP address.
- Keep resource terms deterministic across nodes. Do not include a PID,
  reference, or node-local value in a resource intended to be cluster-wide.
- The same resource with different rate tuples creates independent counters.
  Use a stable rate for each logical limiter.
- Counts must be positive. Both `consume/3` and `wait/4` return
  `{:error, :count_exceeds_limit}` when a count is greater than the rate limit.

## Waiting and process lifetime

- Waiting callers are monitored. If a caller exits while queued, its entry is
  removed without consuming capacity.
- A timeout leaves no reservation behind. A timeout of `0` succeeds only when
  capacity is immediately available.
- FIFO ordering applies only to waiters for the same resource and rate on one
  node. Immediate consumers and waiters on other nodes may overtake them.

## Distribution and operational limits

- DistLimiter starts with the application; do not manually start its `:pg`
  scope, supervisor, counters, or waiter.
- Cluster-wide enforcement requires connected Erlang nodes. Consumption is
  coordinated with `:global` and discovered through `:pg`.
- State is in memory. Node or application restarts discard that node's
  counters, and a network partition allows each partition to enforce its own
  view of the limit.
- DistLimiter is intended for low-traffic keys. Do not use it as a
  high-throughput or durable distributed quota system.
