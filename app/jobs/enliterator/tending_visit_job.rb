module Enliterator
  # Tends one record along one facet. The record is passed as an ActiveJob
  # argument and serialized via GlobalID, so the host's queue backend (Sidekiq
  # for HSDL, anything ActiveJob-compatible elsewhere) carries only a reference.
  #
  #   Enliterator::TendingVisitJob.perform_later(record, "summary")
  #   Enliterator::TendingVisitJob.perform_later(record, "directive", context,
  #                                              heartbeat_id: hb.id, reason: "frontier")
  #
  # v0.15: optionally carries the tending context plus heartbeat provenance.
  # Old 2-arg jobs already serialized in a queue keep working (defaults).
  # heartbeat_id is a plain integer (not GlobalID) so a deleted ledger row can
  # never fail deserialization — the visit is simply stamped with nil + reason.
  class TendingVisitJob < ApplicationJob
    # Transient failures (LLM/network/embedder hiccups) get a few backoff retries.
    retry_on StandardError, wait: :polynomially_longer, attempts: 3

    # A setting is wrong (no permitted model, an in-house record and only an outside
    # one): the next try would fail in the same way.
    discard_on Enliterator::ConfigurationError do |job, error|
      record, facet = job.arguments
      Enliterator.logger&.error("[enliterator] #{record.class}/#{record.id} #{facet} not tended, and not tried again: " \
                                "#{error.class}: #{Enliterator.log_message(error)}")
    end

    # If the record was deleted between enqueue and run, there's nothing to tend.
    discard_on ActiveJob::DeserializationError

    def perform(tendable, facet, context = nil, heartbeat_id: nil, reason: nil)
      # v0.90.2: once any job has been refused for budget, the rest of the beat's
      # queue must not each spend a refused call proving it again.
      if Enliterator::GatewayBudget.blocked?
        Enliterator.logger&.warn("[enliterator] #{tendable.class}/#{tendable.id} #{facet} skipped — gateway budget exhausted")
        return
      end
      heartbeat = heartbeat_id && Enliterator::Heartbeat.find_by(id: heartbeat_id)
      tendable.tend!(facet: facet, context: context, heartbeat: heartbeat, reason: reason)
    rescue StandardError => e
      # v0.90.2: a spent gateway budget is not transient — retrying 3x only
      # triples the refused calls. The visit is already stamped `deferred`.
      raise unless Enliterator::GatewayBudget.exhausted?(e)
      Enliterator.logger&.warn("[enliterator] #{tendable.class}/#{tendable.id} #{facet} not tended — gateway budget exhausted")
    end
  end
end
