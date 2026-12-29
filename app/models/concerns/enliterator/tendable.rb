module Enliterator
  module Tendable
    extend ActiveSupport::Concern
    included do
      has_many :enliterator_visits,     class_name: "Enliterator::Visit",     as: :tendable,   dependent: :destroy
      has_many :enliterator_claims,     class_name: "Enliterator::Claim",     as: :tendable,   dependent: :destroy
      has_many :enliterator_measures,     class_name: "Enliterator::Measure",     as: :tendable,   dependent: :destroy
      has_many :enliterator_embeddings,  class_name: "Enliterator::Embedding",  as: :embeddable, dependent: :destroy
      has_many :enliterator_suggestions, class_name: "Enliterator::Suggestion", as: :tendable,   dependent: :destroy
      has_many :enliterator_lacunae,     class_name: "Enliterator::Lacuna",     as: :tendable,   dependent: :destroy
      # v0.13: an item lives in the root collection implicitly and in any number
      # of labeled sub-contexts explicitly (the M2M lens membership).
      has_many :enliterator_context_memberships, class_name: "Enliterator::ContextMembership",
                                                 as: :member, dependent: :destroy
      has_many :enliterator_contexts, through: :enliterator_context_memberships, source: :context
      # v0.25: the registry is for HOST models — engine-internal tendables
      # (Enliterator::Part) get the full machinery but must not enter the
      # planner's root lanes, the corpus census, or the condition survey.
      Enliterator.register_tendable(self) unless name.to_s.start_with?("Enliterator::")
    end

    # Host SHOULD override to provide the text representation used for embedding + tending.
    # Default tries common fields.
    #
    # v0.4: facet-aware. Different facets may need different source text (e.g. an
    # authorship facet wants the title page, not the abstract). If the host's
    # `to_enliterator_text` accepts a `facet:` keyword, it's passed through; otherwise
    # the zero-arg override is called (back-compat). `facet:` defaults to nil so
    # `enliterator_text` with no args keeps working everywhere.
    def enliterator_text(facet: nil)
      if respond_to?(:to_enliterator_text)
        if method(:to_enliterator_text).parameters.any? { |type, name| name == :facet && %i[key keyreq].include?(type) }
          return to_enliterator_text(facet: facet)
        end
        return to_enliterator_text
      end
      [ try(:title), try(:name), try(:description) ].compact.join("\n")
    end

    # The compounding context handed to each visit.
    #
    # recent_visits reflects only AUTHORITATIVE visits (applied: true). A junior
    # visit that escalated and had its reconciliation discarded is recorded with
    # applied: false (provenance only) and must NOT condition the next tending —
    # otherwise a superseded draft would leak into future prompts. v0.1 visits are
    # all applied: true, so this filter is a no-op for the existing contract.
    # v0.13: context-aware. Tending IN a context reads cumulatively up the
    # ancestry (root rule): the context's own claims plus every ancestor's plus
    # root (NULL), each labeled with its context key so the model can tell
    # inherited intrinsic claims from this lens's own. With no context the read
    # is unfiltered — byte-identical to v0.12 (and the root/aggregate view).
    def literacy_state(facet: nil, context: nil)
      claims = literacy_claims(context: context)
      visits = enliterator_visits.applied.where(facet: facet)
      visits = visits.where(context_id: context.scope_ids) if context
      {
        claims:        claims.map { |c| context ? c.to_state.merge(context: c.context&.key || "root") : c.to_state },
        recent_visits: visits.order(created_at: :desc).limit(5).map(&:to_state),
        measures:        enliterator_measures.each_with_object({}) { |f, h| h[f.name] = f.score }
      }
    end

    # v0.76: THE claim scope literacy_state reads — extracted so the ids
    # substrate below can never drift from what the reader was actually shown.
    def literacy_claims(context: nil)
      claims = enliterator_claims.live
      claims = claims.where(context_id: context.scope_ids).includes(:context) if context
      claims
    end

    # v0.76: the IDS of exactly the claims a visit's state carried — the
    # implicit derivation channel's substrate (input_refs.state_claim_ids).
    # to_state stays id-less by design (prompt-facing); the ids travel on the
    # VISIT record instead, so "claim X was in the state that produced Y"
    # becomes reconstructable from here forward.
    def literacy_claim_ids(context: nil)
      literacy_claims(context: context).pluck(:id)
    end

    def tend!(facet:, context: nil, **opts)
      Enliterator::Tending::Visitor.new(self, facet: facet, context: context, **opts).call
    end

    # Idempotently place this record in a Context (the M2M lens membership).
    def place_in_context!(context)
      Enliterator::ContextMembership.find_or_create_by!(context: context, member: self)
    end

    def last_tended_at(facet: nil, context: nil)
      scope = enliterator_visits.completed
      scope = scope.where(facet: facet) if facet
      scope = scope.where(context_id: context&.id) if context
      scope.maximum(:finished_at)
    end

    # Writers of this record's claims take turns here: a reading, and the four
    # methods below. The lock is a Postgres advisory lock on the record, held until
    # the outermost transaction commits. The block's writes land together or not at
    # all, also when the caller has a transaction open and catches the error itself
    # (hence requires_new). The host's own row is not locked. Reads inside skip the
    # query cache: what stands must be read after the wait, not before.
    #
    # Two limits. Writes past these methods don't take the lock: imports
    # (Portability) and raw SQL. And a caller that writes many records in ONE
    # transaction of its own holds each lock to the end of it: take the records in a
    # fixed order, or two such callers can deadlock (Postgres then stops one of them
    # with an error).
    #
    # A caller that rolls back its own transaction after this has succeeded should
    # `reload` the record: Rails still holds the claims (and a visit) as new ones, and
    # the next save would write them.
    def with_claims_lock(&block)
      held = association(:enliterator_claims).target.select(&:new_record?)
      done = false
      Enliterator::Claim.transaction(requires_new: true) do
        connection = Enliterator::Claim.connection
        name       = "enliterator_claims:#{self.class.polymorphic_name}:#{id}"
        connection.execute("SELECT pg_advisory_xact_lock(hashtextextended(#{connection.quote(name)}, 0))")
        Enliterator::Claim.uncached(&block)
      end.tap { done = true }
    ensure
      forget_discarded_claims(held) unless done
    end

    # Rails keeps rolled-back claims in memory as new ones, and would write them the
    # next time the host saves this record. Drops them, but none the host built itself.
    def forget_discarded_claims(held)
      # In place: assigning `target` would mark the claims as loaded, without the
      # ones that stand in the table.
      association(:enliterator_claims).target.reject! { |c| c.new_record? && held.none? { |own| own.equal?(c) } }
    end
    private :forget_discarded_claims

    # Locked-claim import. Seed structured host metadata as a
    # first-class, governed Claim the LLM never derives — e.g. an authoritative
    # `published_at` pulled from the source record. The same fact again changes nothing.
    # Anything else about it (value, lock, status, name, tier) makes a new claim and
    # supersedes the one that stood, a reading's included, so the history keeps both.
    # Where old duplicates stand, it replaces the locked one, else the newest; the others
    # stay. Does NOT create a Visit (this is import, not tending). Because reconcile
    # NOOPs locked claims on UPDATE, a locked claim seeded here survives all subsequent
    # tending untouched.
    #
    # A PERSON'S RULING WINS over the host (Claim#human_authored?: a correction, or the
    # ruling that there is no value). It stays, the log says so, and it is what comes
    # back, with `assertion_refused?` true, so that an import can count these. Only a
    # person's word replaces it: attributed_to "human" or "human:<name>".
    # v0.13: context-scoped — `context: nil` asserts at root (NULL, the root
    # rule), exactly where all pre-v0.13 locked claims already live.
    def assert_claim!(key:, value:, locked: true, status: "verified", attributed_to: "host", tier: nil, context: nil)
      attrs = {
        value:         value.as_json,   # as the database gives it back, to compare
        locked:        locked,
        status:        status,
        attributed_to: attributed_to,
        tier:          tier
      }

      with_claims_lock do
        standing = standing_claims(key, context)
        ruling   = standing.find(&:human_authored?)
        if ruling && !Enliterator::Claim.person?(attributed_to)
          ruling.assertion_refused = ruling.value != attrs[:value]
          refused_by_ruling("assert_claim!", ruling) if ruling.assertion_refused?
          next ruling
        end

        old = ruling || standing.first
        next old if old && old.visit_id.nil? && attrs.all? { |name, given| old[name] == given }

        fresh = enliterator_claims.create!(
          key: key, context: context, **attrs,
          derived_from: old ? [ { "type" => "claim", "id" => old.id } ] : []
        )
        old&.supersede!(fresh)
        fresh
      end
    end

    # Correct a wrong claim with a human verdict (v0.18, the Review surface's
    # write path). NOT assert_claim! — that is the host's word, and a
    # person's ruling refuses it. This mints a NEW claim — same key,
    # SAME context (reconcile is context-scoped), locked (curator anchor:
    # future reconciles NOOP it), verified, human-attributed, derived from the
    # claim it corrects — then supersedes the old one. literacy_state carries
    # the correction into every future tend: the fix feeds back.
    #
    # For a key the host has marked (Policy#keys_hold) the correction is the answer
    # for the key: it replaces every live claim in the same context, locked ones
    # included, and names them all as its origin.
    #
    # Raises Claim::AlreadySuperseded if a re-tend got there first (the
    # surface should re-check liveness and render the successor instead).
    def correct_claim!(claim, value:, note: nil)
      raise ArgumentError, "claim belongs to a different record" unless claim.tendable == self
      with_claims_lock do
        if claim.superseded_by_id.present? || claim.status == "superseded" ||
           !enliterator_claims.live.exists?(claim.id)
          raise Enliterator::Claim::AlreadySuperseded,
                "claim ##{claim.id} (#{claim.key}) was superseded after examination"
        end

        replaced = [ claim ]
        if Enliterator::Vocabulary.holding_for(claim.key, context: claim.context)
          replaced += enliterator_claims.live.where(key: claim.key, context_id: claim.context_id).where.not(id: claim.id).order(:id)
        end

        fresh = enliterator_claims.create!(
          key:           claim.key,
          context_id:    claim.context_id,
          value:         value,
          locked:        true,
          status:        "verified",
          visit:         nil,
          attributed_to: note.present? ? "human:#{note}" : "human",
          derived_from:  replaced.map { |c| { "type" => "claim", "id" => c.id } }
        )
        replaced.each { |c| c.supersede!(fresh) }
        fresh
      end
    end

    # Adjudicate a key ABSENT (v0.73, the /review retract lane's write path):
    # a curator's ruling that this key is EMPTY, and stays empty. Mints a
    # locked BLANK claim — the one primitive the loop can never re-assert
    # over (UPDATE/DELETE/ADD all NOOP against locked) — and the visitor's
    # effective_required filter lifts the required-term obligation for it:
    # no escalation chasing a value that does not exist, no perpetual open
    # lacuna, `verified` mintable again.
    #
    # The verb's authority is the KEY-SCOPE, not the passed claim: duplicate
    # live siblings for one (key, context) exist in the wild (pre-v0.73
    # explicit-ADD minted them unconditionally), and superseding only the
    # passed claim would leave a sibling live — still in the catalog, and
    # flipping adjudicated_absent? nondeterministic. So EVERY live claim for
    # the pair is superseded to the fresh blank. A locked NON-blank in the
    # set is another curator's VALUE ruling — Claim::AdjudicationConflict,
    # loudly, never a quiet win. A standing locked blank is reused as the
    # anchor (double adjudication is a NO-OP: absence re-ruled is the same
    # ruling; superseding it with an identical one manufactures provenance
    # noise). Ordering matters: the live set is COLLECTED before the fresh
    # blank is minted, or the fresh claim — itself live under the same pair —
    # self-supersedes the adjudication it just created.
    #
    # Closes every open lacuna for (key, context) with reason "adjudicated"
    # (distinct from "supplied": the gap is no longer a known-unknown — the
    # answer is "nothing", and that is knowledge). Returns the locked blank
    # in every branch (the controller's corrected_claim linkage).
    def adjudicate_absent!(claim = nil, key:, context: nil, note: nil)
      raise ArgumentError, "claim belongs to a different record" if claim && claim.tendable != self

      key_s    = key.to_s
      ctx_id   = context&.id
      with_claims_lock do
        siblings = enliterator_claims.live.where(key: key_s, context_id: ctx_id).to_a

        if claim && (claim.superseded_by_id.present? || claim.status == "superseded") && siblings.empty?
          raise Enliterator::Claim::AlreadySuperseded,
                "claim ##{claim.id} (#{claim.key}) was superseded and no live claim remains for the key"
        end

        if (conflict = siblings.find { |s| s.locked && !Enliterator::Claim.blank_value?(s.value) })
          raise Enliterator::Claim::AdjudicationConflict,
                "a curator already ruled a VALUE for #{key_s} (locked claim ##{conflict.id}: #{conflict.value.inspect}) — adjudicating absence over it is a contradiction"
        end

        anchor = siblings.find { |s| s.locked && Enliterator::Claim.blank_value?(s.value) }
        others = siblings - [ anchor ].compact

        # v0.76 fan fix: derived_from records EVERY claim this adjudication
        # supersedes (lineage refs, role-less), not just the passed one — the
        # provenance must match the fan `supersede!` actually performs. Pure-
        # lacuna case writes [] (the column default; nil was an inconsistency).
        lineage = (siblings + (claim ? [ claim ] : [])).uniq(&:id)
                    .map { |s| { "type" => "claim", "id" => s.id } }
        fresh = anchor || enliterator_claims.create!(
          key:           key_s,
          context_id:    ctx_id,
          value:         "",
          locked:        true,
          status:        "verified",
          visit:         nil,
          attributed_to: note.present? ? "human:#{note}" : "human",
          derived_from:  lineage
        )
        others.each { |s| s.supersede!(fresh) }

        enliterator_lacunae.open.where(key: key_s, context_id: ctx_id)
                           .each { |l| l.close!(reason: "adjudicated") }
        fresh
      end
    end

    # Retract a host-asserted claim (v0.17): tombstone the live claim for
    # `key` in the given scope — `status: "superseded"` with no successor,
    # exactly the loop's own DELETE shape, so trajectory/state reconstruction
    # reads it correctly. The missing inverse of assert_claim!: a condition
    # survey that asserts source_status when a record fails must be able to
    # withdraw the note when the record recovers. No-op (nil) when no live
    # claim exists.
    #
    # NOT the curator path: this is the UNPROTECTED tombstone — a re-tend
    # re-asserts the claim straight over it (PROBE A, v0.72 campaign). For a
    # curator's "this should not exist", use adjudicate_absent! — the locked
    # blank is the ruling that HOLDS.
    #
    # A person's ruling stays here too: the host takes back only what isn't one.
    def retract_claim!(key:, context: nil)
      with_claims_lock do
        rulings, others = standing_claims(key, context).partition(&:human_authored?)
        claim = others.first
        refused_by_ruling("retract_claim!", rulings.first) if claim.nil? && rulings.any?
        claim&.update!(status: "superseded")
        claim
      end
    end

    # The live claims of a key in one context: locked before unlocked, then the newest.
    private def standing_claims(key, context)
      enliterator_claims.live.where(key: key, context_id: context&.id)
                        .order(locked: :desc, created_at: :desc, id: :desc).to_a
    end

    private def refused_by_ruling(method, ruling)
      Enliterator.logger&.warn("[enliterator] #{method} refused: a person's ruling stands " \
                               "(claim ##{ruling.id} on #{self.class.name}/#{id})")
    end

    class_methods do
      def enliterator_tendable? = true
    end
  end
end
