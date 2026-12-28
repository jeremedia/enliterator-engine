module Enliterator
  module Mcp
    module Tools
      # "How do you know that?" — one claim's full chain: the visit that
      # minted it (tier, model, reason, what it read), what it derived from,
      # what superseded what, and every audit verdict rendered on it. The
      # answer that makes an agent's citations trustworthy.
      class Provenance < Tool
        honors_member_scope!   # v0.83
        name_and_description "provenance",
          "A claim's full provenance: the minting visit (tier/model/reason/inputs), " \
          "derivation chain, supersession in both directions, and all audit verdicts " \
          "(examiner, human, agent). Call before asserting anything load-bearing."

        schema({
          "claim_id" => int("The claim id (from record_entry)")
        }, required: [ :claim_id ])

        def call(claim_id:)
          claim = visible_claim!(claim_id)
          visit = claim.visit
          record = claim.tendable

          {
            # v0.64: this is THE single-claim drill-down — return the FULL value
            # (value_chars: nil), not a 400-char card. An agent following provenance
            # to read a long contribution argument now gets the whole thing.
            claim: claim_card(claim, value_chars: nil),
            record: record && { type: claim.tendable_type, id: claim.tendable_id,
                                label: label_for(record), entry: entry_path(claim.tendable_type, claim.tendable_id) },
            visit: visit && {
              id: visit.id, facet: visit.facet, tier: visit.tier, model: visit.model,
              reason: visit.reason, at: visit.created_at,
              escalation_step: visit.escalation_step,
              inputs: visible_inputs(visit.input_refs)
            }.compact,
            derived_from: claim.derived_from.presence,
            supersedes: Enliterator::Claim.where(superseded_by_id: claim.id).pluck(:id),
            superseded_by: claim.superseded_by_id,
            audits: claim_audits(claim),
            next: { quote: "the source passage this claim was read from" }
          }.compact
        end

        private

        # Under an audience scope, a neighbour the reader may not see is left
        # out of what the visit was given, and so is one whose embedding row is
        # gone (nothing says whose it was). No scope ⇒ the inputs as stored.
        def visible_inputs(refs)
          return refs unless Enliterator::MemberScope.active? && refs.is_a?(Hash) && refs["neighbor_ids"].present?

          ids  = Array(refs["neighbor_ids"])
          seen = Enliterator::MemberScope.restrict(
            Enliterator::Embedding.where(id: ids),
            type_sql: "enliterator_embeddings.embeddable_type", id_sql: "enliterator_embeddings.embeddable_id"
          ).pluck(:id).to_set
          refs.merge("neighbor_ids" => ids.select { |id| seen.include?(id) })
        end

        def claim_audits(claim)
          Enliterator::Audit.where(claim_id: claim.id).order(:created_at).map do |a|
            { source: a.source, auditor: a.auditor, verdict: a.verdict,
              rationale: render_value(a.rationale, cap: 300), at: a.created_at,
              source_truncated: a.source_truncated || nil,
              **audit_evidence(a) }.compact
          end
        end

        # v0.87: the quoted evidence, whether the engine found it in the source,
        # and the kind of text it sits in. Absent for audits rendered without
        # the evidence requirement (nil ⇒ "not asked", never "none found").
        def audit_evidence(a)
          return {} unless a.has_attribute?(:evidence_found) && !a.evidence_found.nil?

          { evidence: a.evidence.presence && render_value(a.evidence, cap: 400),
            evidence_found: a.evidence_found, evidence_basis: a.evidence_basis }
        end
      end
    end
  end
end
