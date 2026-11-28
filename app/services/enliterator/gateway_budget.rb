module Enliterator
  # v0.90.2 — the gateway key's budget ran out, and nothing stopped.
  #
  # A project key on the LLM gateway has a spend cap. When it is spent the proxy
  # answers every call with `422 BudgetExceededError` (0 tokens, $0). Before this,
  # that read as a real fault in ONE record: the visit was `failed`, that record
  # went into the planner's 24h backoff, and the next beat picked five others —
  # the pool was walked forever, ~240 doomed calls a day for 18 days (spine,
  # 2026-11-10 → 11-28), with no alert.
  #
  # A spent budget is not a fault in the record and not a transient blip. It is
  # a BLOCK on the whole key, and it ends on a calendar, not on a retry:
  #
  # * `exhausted?(error)` names it. `Bedrock.unavailable?` counts it, so the
  #   visit is recorded `deferred` (no per-record backoff) and the heartbeat
  #   defers instead of aborting or counting failures.
  # * `blocked?` is the circuit: while the newest budget refusal is younger than
  #   PROBE_INTERVAL and nothing has succeeded since, `Heartbeat.open!` refuses
  #   to open a beat (`Heartbeat::Blocked`). After PROBE_INTERVAL one beat is
  #   allowed through as the probe; if it is refused too, the circuit shuts again.
  #   So a spent key costs a handful of calls per probe, not hundreds a day.
  # * `announce!` fires the host's `on_gateway_blocked` hook ONCE per opening
  #   (no budget refusal in the previous OPENING_WINDOW), so the alert is a
  #   signal, not a stream.
  module GatewayBudget
    module_function

    BUDGET_RX       = /BudgetExceeded|budget_exceeded|ExceededBudget|Budget has been exceeded/i
    PROBE_INTERVAL  = 6.hours
    OPENING_WINDOW  = 24.hours   # how far back last_refusal looks
    ANNOUNCE_DEBOUNCE = 10.minutes # refusals closer than this are one probe beat

    def exhausted?(error)
      return false if error.nil?
      "#{error.class}: #{error.message}".match?(BUDGET_RX)
    rescue StandardError
      false
    end

    # The newest visit refused for budget, or nil.
    def last_refusal
      refusals.where("created_at > ?", OPENING_WINDOW.ago).order(created_at: :desc).first
    end

    def refusals
      Enliterator::Visit.where(status: "deferred").where("error ~* ?", BUDGET_RX.source)
    end

    # True while the circuit is open: a budget refusal inside PROBE_INTERVAL with
    # no success after it. nil-safe, and false when the ledger has no refusal.
    def blocked?
      refusal = last_refusal
      return false unless refusal && refusal.created_at > PROBE_INTERVAL.ago
      !Enliterator::Visit.where(status: "succeeded").where("created_at > ?", refusal.created_at).exists?
    end

    # Fire the host hook once per PROBE: the lowest-id refusal of a burst (refusals
    # within ANNOUNCE_DEBOUNCE of each other are one beat, and concurrent ones
    # announce once because only the lowest id sees no earlier one). A spent key
    # therefore announces at most once per probe interval (~4 a day) and again
    # after any recovery, so a lost alert is retried and the host's dedup (one
    # incident, count bumped) keeps it quiet. Called from the visitor right after
    # the refusing visit is stamped.
    def announce!(visit, error)
      return if refusals.where("created_at > ? AND id < ?", ANNOUNCE_DEBOUNCE.ago, visit.id).exists?
      msg = "[enliterator] gateway budget exhausted — #{error.message.to_s.truncate(200)}; " \
            "beats pause and probe every #{PROBE_INTERVAL.inspect}"
      Enliterator.logger&.error(msg)
      hook = Enliterator.configuration.on_gateway_blocked
      hook&.call(msg)
    rescue StandardError => e
      Enliterator.logger&.error("[enliterator] on_gateway_blocked hook failed: #{e.class}: #{e.message}")
    end
  end
end
