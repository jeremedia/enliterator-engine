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
  # * `exhausted?(error)` names it. `Bedrock.unavailable?` counts it, so a visit
  #   is recorded `deferred` (no per-record backoff) and the heartbeat defers.
  # * The circuit lives at the ADAPTER SEAM (`Guard`, wrapped around the gateway
  #   LLM client and the gateway-pointed embedder). A refusal from ANY phase goes
  #   through `note_refusal!`: it sets a Rails.cache marker whose TTL is
  #   PROBE_INTERVAL and announces once per burst. While the marker is set the
  #   Guard refuses locally (no network) and `Heartbeat.open!` raises Blocked.
  #   When the marker lapses ONE call goes out as the probe.
  # * `clear!` closes the circuit by hand (a forced beat, the rake task) once the
  #   budget has been raised or has reset; `retry_at` says when the next probe is.
  # * A host with no real cache falls back to a visit-based circuit: the newest refusal
  #   by the GATEWAY that no hand has cleared. The engine's own refusals don't count, or
  #   each try would start the pause again.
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

    # In the message of a local refusal, and so in the visit it leaves.
    NOT_SENT = "call not sent"
    # Put before a visit's error by clear!, so that the refusal no longer counts.
    CLEARED  = "[budget circuit cleared by hand"

    # The newest visit refused for budget by the gateway and not cleared, or nil.
    def last_refusal
      refusals.where("created_at > ?", OPENING_WINDOW.ago).order(created_at: :desc).first
    end

    def refusals
      Enliterator::Visit.where(status: "deferred").where("error ~* ?", BUDGET_RX.source)
                        .where.not("error LIKE ?", "%#{NOT_SENT}%").where.not("error LIKE ?", "#{CLEARED}%")
    end

    # The circuit marker lives in the HOST's cache (Rails.cache), not in Visit rows:
    # a refusal outside tend (consider, conserve, audit, MCP search/ask, the
    # embedder) writes no visit, and an alert/circuit that only reads visits is
    # blind to it (review r3). A shared store (solid_cache in Spine prod) carries
    # it across the heartbeat, puma and queue processes, and its TTL IS the probe
    # interval: when it lapses one call goes out as the probe. A host with a null
    # store gets only the visit-based half (below).
    MARK_KEY     = "enliterator:gateway_budget:refused"
    ANNOUNCE_KEY = "enliterator:gateway_budget:announced"
    # When a key's standing refusal began, per key (key_mark). Unlike the marker it
    # doesn't lapse with the probe, and clear! leaves it: only a call with the same
    # key that succeeds ends it.
    SINCE_KEY    = "enliterator:gateway_budget:since"

    # Raised locally, before any network call, while the circuit is open. Its
    # message carries "BudgetExceededError" so `exhausted?` sees it as the same
    # condition, and every phase already knows how to stop on that.
    class Blocked < StandardError; end

    # nil for a host with no real cache (null store), which falls back to the
    # visit-based circuit.
    def cache
      return nil unless defined?(Rails) && Rails.respond_to?(:cache) && Rails.cache
      Rails.cache.is_a?(ActiveSupport::Cache::NullStore) ? nil : Rails.cache
    end

    def marked?
      !!cache&.exist?(MARK_KEY)
    rescue StandardError
      false
    end

    # Close the circuit by hand (budget raised or reset): the next call is the probe.
    # Without a cache the visits are the circuit. They keep their error, marked as cleared.
    def clear!
      if cache
        cache.delete(MARK_KEY)
        cache.delete(ANNOUNCE_KEY)
      else
        refusals.where("created_at > ?", OPENING_WINDOW.ago)
                .update_all([ "error = ? || error", "#{CLEARED} #{Time.current.utc.iso8601}] " ])
      end
      true
    end

    # Can one process see and clear what another one has marked? Not in a memory store.
    def shared? = !(defined?(ActiveSupport::Cache::MemoryStore) && cache.is_a?(ActiveSupport::Cache::MemoryStore))

    # Human words for "when": the marker's own time plus the probe interval.
    def retry_at
      stamp = cache&.read(MARK_KEY)
      stamp ? (Time.iso8601(stamp.to_s) + PROBE_INTERVAL) : nil
    rescue StandardError
      nil
    end

    def when_clause
      t = retry_at
      t ? "next probe after #{t.utc.strftime('%Y-%m-%d %H:%MZ')}" : "next probe within #{PROBE_INTERVAL.inspect}"
    end

    # True while the circuit is open: the cache marker is set, OR a visit-based
    # refusal inside PROBE_INTERVAL has no success after it.
    def blocked?
      return marked? if cache   # a usable cache is the one source of truth
      refusal = last_refusal
      return false unless refusal && refusal.created_at > PROBE_INTERVAL.ago
      !Enliterator::Visit.where(status: "succeeded").where("created_at > ?", refusal.created_at).exists?
    end

    # THE single place a refusal is noted, from the adapter seam and the visitor:
    # set the marker (its TTL schedules the probe) and announce once per burst
    # (an atomic write-if-absent, so concurrent refusals announce once and a
    # lost alert is retried at the next probe).
    def note_refusal!(error)
      return false unless exhausted?(error)
      return true if error.is_a?(Blocked)   # our own local refusal must not extend the marker or re-announce
      cache&.write(MARK_KEY, Time.current.iso8601, expires_in: PROBE_INTERVAL)
      announce!(error)
      true
    rescue StandardError => e
      Enliterator.logger&.error("[enliterator] note_refusal! failed: #{e.class}: #{Enliterator.log_message(e)}")
      false
    end

    # Tells keys apart without keeping one: a short digest of address and key.
    def key_mark(base_url, api_key)
      Digest::SHA256.hexdigest("enliterator gateway budget\n#{base_url.to_s.chomp('/')}\n#{api_key}").first(12)
    end

    # The Guard says which key was refused; a refusal noted elsewhere was noted here first.
    def note_since!(key)
      cache&.write("#{SINCE_KEY}:#{key}", Time.current.iso8601, unless_exist: true) if key
    rescue StandardError => e
      Enliterator.logger&.error("[enliterator] note_since! failed: #{e.class}: #{Enliterator.log_message(e)}")
    end

    # A call with this key has succeeded: if its refusal stood, it is over. A call with
    # another key proves nothing. Said once (the process that
    # deletes the key says it). While the marker is set nothing is sent, so a success
    # then belongs to a call that was already under way and proves nothing.
    # Without a usable cache nobody knows that a refusal stood, and nothing is said.
    def note_success!(key)
      since = key && cache&.read("#{SINCE_KEY}:#{key}")
      return if since.nil? || marked? || !cache.delete("#{SINCE_KEY}:#{key}")

      began = Time.iso8601(since.to_s)
      days  = ((Time.current - began) / 1.day).round(1)
      message = "[enliterator] gateway budget works again — calls succeed, the first refusal was " \
                "#{days} days ago (#{began.utc.strftime('%Y-%m-%d %H:%MZ')})"
      Enliterator.logger&.warn(message)
      Enliterator.configuration.on_gateway_recovered&.call(message)
    rescue StandardError => e
      Enliterator.logger&.error("[enliterator] on_gateway_recovered failed: #{e.class}: #{Enliterator.log_message(e)}")
    end

    def announce!(error)
      return unless first_of_burst?
      pause = "beats pause and probe every #{PROBE_INTERVAL.inspect}"
      # The log counts, it never quotes: the gateway's own words (spend, limit) go only to the host's hook.
      Enliterator.logger&.error("[enliterator] gateway budget exhausted — #{error.class}: #{Enliterator.log_message(error)}; #{pause}")
      hook = Enliterator.configuration.on_gateway_blocked
      hook&.call("[enliterator] gateway budget exhausted — #{error.message.to_s.truncate(200)}; #{pause}")
    rescue StandardError => e
      Enliterator.logger&.error("[enliterator] on_gateway_blocked hook failed: #{e.class}: #{Enliterator.log_message(e)}")
    end

    # Atomic where the cache is shared; with no usable cache, announce every time
    # (the host's dedup absorbs it).
    def first_of_burst?
      return true unless cache
      !!cache.write(ANNOUNCE_KEY, "1", expires_in: ANNOUNCE_DEBOUNCE, unless_exist: true)
    end

    # Wraps a built OpenAI-style client so EVERY call that spends the key goes
    # through the circuit: refused locally while open and noted on refusal (the marker's
    # TTL closes it, one probe at a time). No phase, current or future, can refuse silently or hammer a spent
    # key, because the seam is the client, not the caller.
    class Guard
      def initialize(target, key = nil) = (@target, @key = target, key)
      def method_missing(name, *args, **kw, &blk)
        result = @target.public_send(name, *args, **kw, &blk)
        result.is_a?(Numeric) || result.nil? || result == true || result == false ? result : Guard.new(result, @key)
      end

      def respond_to_missing?(name, priv = false) = @target.respond_to?(name, priv)

      %i[create stream_raw].each do |m|
        define_method(m) do |*args, **kw, &blk|
          if Enliterator::GatewayBudget.blocked?
            raise Enliterator::GatewayBudget::Blocked,
                  "litellm.BudgetExceededError: gateway budget exhausted (circuit open, #{Enliterator::GatewayBudget::NOT_SENT}; #{Enliterator::GatewayBudget.when_clause}; clear: rake enliterator:gateway_budget:clear)"
          end
          begin
            answer = @target.public_send(m, *args, **kw, &blk)
          rescue StandardError => e
            Enliterator::GatewayBudget.note_since!(@key) if Enliterator::GatewayBudget.exhausted?(e)
            Enliterator::GatewayBudget.note_refusal!(e)
            raise
          end
          Enliterator::GatewayBudget.note_success!(@key)
          answer
        end
      end
    end

    def guard(client, key: nil) = Guard.new(client, key)
  end
end
