module Enliterator
  module Tending
    # THE compounding contract (literacy rung 5), now WITH staffing & escalation.
    #
    # One Visitor instance performs one tending of one record along one facet. It
    # reads the record's accumulated understanding (prior claims + recent visits +
    # measures) plus its corpus neighbors, hands all of that to a language model, and
    # reconciles the model's proposed claims against what already exists. Because
    # each visit conditions the next, understanding compounds.
    #
    #   Enliterator::Tending::Visitor.new(record, facet: "summary").call
    #
    # TWO paths share this class:
    #
    # * BACK-COMPAT (v0.1): an explicit `llm:` is injected. One visit at that exact
    #   adapter, reconciled and written directly — no staffing, no escalation. The
    #   v0.1 spec drives this path and must stay green.
    #
    # * STAFFING (v0.2): no `llm:` is injected. The staffing policy picks the tier
    #   for the facet, clamps the ladder by the record's constraints, runs a visit
    #   at that tier, and — when the result is low-confidence or self-flagged —
    #   ESCALATES up the ladder (bounded by max_promotions), handing the junior
    #   tier's proposed claims to the senior for review. Only the FINAL tier's visit
    #   reconciles and writes claims; junior visits are recorded as provenance only
    #   (applied: false). A verify_floor gates which tier may mint `verified` claims.
    class Visitor
      # Bump when the prompt contract or reconcile semantics change in a way that
      # should invalidate cached interpretation. Stamped onto every Visit.
      PROMPT_VERSION = "v0.1".freeze

      # A list in one claim longer than this is worth a line in the log.
      LONG_LIST = 100

      attr_reader :tendable, :facet, :context, :embedder

      def initialize(tendable, facet:, context: nil, llm: nil, embedder: Enliterator.embedder,
                     heartbeat: nil, reason: nil, basis: nil)
        @tendable     = tendable
        @facet       = facet.to_s
        # v0.13: the collection context this pass tends WITHIN (an
        # Enliterator::Context or nil = root). Scopes the vocabulary, the claim
        # reconcile, neighbor retrieval, and suggestion governance. Path lookups
        # are memoized — this is the per-tend hot path.
        @context      = context
        @path_keys    = context&.path_keys
        # v0.15: cycle provenance. When a heartbeat scheduled this tend, every
        # Visit row it creates (junior + senior) is stamped with the cycle and
        # the scheduling reason. nil/nil for every direct tend — byte-identical.
        @heartbeat    = heartbeat
        @reason       = reason
        @injected_llm = llm           # non-nil => v0.1 back-compat path
        @embedder     = embedder
        # v0.76: the BASIS — claim ids this tend's input was built FROM (the
        # deep-read synthesis passes the part claims live at synthesis time).
        # Every claim this visitor mints carries them as role:"basis"
        # derived_from refs: the taint-carrying edge, distinct from the
        # role-less LINEAGE refs (supersession — the successor is the cure,
        # not the victim, and is never walked for taint). nil ⇒ byte-identical.
        @basis        = Array(basis).presence
      end

      # The LLM adapter for the back-compat path (kept as a public reader so
      # callers/specs that referenced #llm in v0.1 still work). In the staffing
      # path this is nil; the policy resolves a per-tier adapter instead.
      def llm
        @injected_llm
      end

      # Run the full tending. Returns the finalized (authoritative) Visit.
      def call
        if @injected_llm
          call_back_compat
        else
          call_with_staffing
        end
      end

      # What keeps every model from reading this record, or nil. Asks what #call asks
      # before its first visit, and calls no model. A reading refused there leaves no
      # visit, so whoever picks records has to ask beforehand.
      def refusal
        climb_for_record(Enliterator.staffing) unless @injected_llm
        nil
      rescue StandardError => e
        e
      end

      # ---- BACK-COMPAT (v0.1): single visit, direct write -------------------

      # Exactly the v0.1 lifecycle. One visit at the injected adapter, reconcile
      # immediately, claims minted "draft" with attributed_to = model_id. The new
      # `tier`/`applied` columns are stamped as harmless metadata (tier = the
      # adapter's model_id, applied: true) — no v0.1 assertion depends on them.
      def call_back_compat
        adapter = @injected_llm
        Enliterator::InHouse.check!(tendable, adapter)
        started = Time.current
        visit = tendable.enliterator_visits.create!(
          facet:         facet,
          context:        context,
          heartbeat:      @heartbeat,
          reason:         @reason,
          status:         "running",
          model:          adapter.model_id,
          tier:           adapter.model_id,
          applied:        true,
          prompt_version: PROMPT_VERSION,
          started_at:     started
        )

        begin
          state     = tendable.literacy_state(facet: facet, context: context)
          @state_claim_ids = tendable.literacy_claim_ids(context: context)   # v0.76
          neighbors = neighbors_for(adapter)

          text = tendable.enliterator_text(facet: facet)   # v0.75: hoisted for the digest stamp
          # This path passes no vocabulary. Only the keys that hold several are named, if
          # the host has marked any, because their entries are written by a rule of their own.
          several = Enliterator::Vocabulary.several_keys_for(nil, context: context)
          marks   = tell_several?(adapter, several) ? { holds_several: several } : {}
          response = adapter.tend(
            text:      text,
            facet:    facet,
            state:     state,
            neighbors: neighbors,
            **marks
          )
          parsed = response.parsed || {}

          # What the call returned and cost stays on the visit, whatever comes next.
          stamp_response!(visit, response, parsed, started, neighbors: neighbors, state: state, source_text: text)

          recon = tendable.with_claims_lock do
            reconcile!(
              parsed["claims"], visit,
              attributed_to: adapter.model_id,
              tier:          nil,            # v0.1 claims carry no tier
              may_verify:    false           # v0.1 never mints verified
            ).tap { |done| succeed!(visit, reconciliation: done) }
          end
          log_event("visit", visit_id: visit.id, facet: facet, tier: visit.tier, step: 0,
                             confidence: visit.confidence, applied: visit.applied,
                             ops: recon_ops(recon), tokens: token_total(visit.tokens),
                             duration_ms: visit.duration_ms, status: "succeeded", back_compat: true)

          Enliterator::Measures.recompute!(tendable)
          visit
        rescue => e
          fail_visit!(visit, e)
          raise
        end
      end

      # ---- STAFFING (v0.2): tier routing + bounded escalation --------------

      def call_with_staffing
        policy = Enliterator.staffing
        allowed, start_tier, climb = climb_for_record(policy)
        log_event(:context_cap, **@context_cap_event) if @context_cap_event

        # v0.3 output contract for this facet (the controlled vocabulary), or
        # nil when the facet is unconstrained (declared via #assign / not at all).
        # nil ⇒ open terms + no suggestions ⇒ byte-identical to v0.2.
        # v0.9: the EFFECTIVE contract — code terms + any curator-approved terms — so
        # an approved term is emitted as a claim, not re-proposed. == terms_for when
        # nothing is approved. v0.13: resolved within the tending context.
        contract = Enliterator::Vocabulary.for(facet, context: context)

        # v0.5: terms this facet MUST yield a non-blank claim for (subset of contract),
        # or nil. An unmet required term forces escalation regardless of confidence and
        # bars `verified` at the top tier. nil ⇒ byte-identical to v0.3/v0.4.
        required = policy.required_terms(facet, path: @path_keys)

        # v0.73: ADJUDICATED ABSENCE lifts the obligation. A live LOCKED BLANK
        # claim is a curator's ruling that this key is EMPTY and stays empty —
        # a human answered the question; the answer is "nothing"; that is
        # knowledge. Filtering here, at resolution, is the ONE edit point that
        # reaches all three penalty sites at once: escalation (the ladder no
        # longer climbs chasing a value that does not exist), the adapter's
        # REQUIRED prompt block (the reader is no longer told to force it),
        # and apply_lacunae! (no perpetual open gap). `verified` follows for
        # free (required_unmet is computed from this set).
        #
        # NOT general live-awareness — the predicate is exactly locked && blank
        # (measured: general live-awareness would trade 5.4% waste for a stale
        # claim suppressing escalation on a genuinely-changed source).
        # `.presence` so a fully-adjudicated facet yields nil, never [] — the
        # engine's nil-not-empty convention; the optional-kwarg probe gates on
        # !nil, and third-party adapters may not guard on emptiness.
        required = effective_required(required, context)

        # Stage 1 (read-time warrant accrual): the CANDIDATE vocabulary for this
        # facet/context — live pending proposals other readers have made — so the
        # model AFFIRMS an existing candidate instead of coining a synonym. Gated on
        # the flag AND on contract presence (an unconstrained facet emits no
        # suggestions, so there is nothing to affirm); `established: contract` reuses
        # the contract already resolved above. nil ⇒ byte-identical, kwarg omitted.
        candidates = if Enliterator.configuration.read_time_warrant && contract
                       candidates_for(allowed, contract)
                     end

        # v0.74: SKOS scope notes (value exclusions + key preconditions) —
        # resolved by the VISITOR beside the contract, never by the adapter
        # (an adapter fetching them itself would drop the context: the exact
        # context-path trap). One source (Vocabulary.scope_notes_for) feeds
        # reader AND examiner. The backstop drops a precondition from any key
        # that is ALSO required here (cross-context escape past the ingest
        # guard: required falls through to an ancestor while scope notes read
        # descendant-first) — required wins, loudly, because silently lifting
        # an obligation is the worse failure.
        scope_notes = Enliterator::Vocabulary.scope_notes_for(facet, context: context)
        scope_notes = scope_notes_minus_required(scope_notes, required)

        holds_several = Enliterator::Vocabulary.several_keys_for(contract, context: context)

        prior_visit   = nil          # the junior visit we escalated from (provenance)
        proposed      = nil          # the junior's proposed claims handed up for review
        step          = 0
        current_tier  = start_tier
        current_visit = nil
        current_parsed = nil

        loop do
          current_visit, current_parsed = run_tier_visit(
            tier:              current_tier,
            step:              step,
            escalated_from:    prior_visit,
            proposed_by_lower: proposed,
            contract:          contract,
            required:          required,
            candidates:        candidates,
            scope_notes:       scope_notes,
            holds_several:     holds_several
          )

          # v0.5: a required key that came back empty forces escalation even when the
          # model reported high confidence (the confidently-empty author case).
          required_unmet = required.present? && required_terms_unmet?(required, current_parsed["claims"])

          # Decide whether to climb: low confidence / self-flag / unmet required key,
          # a higher tier exists in the allowed ladder, and we are under the bound.
          next_tier = climb[step + 1]
          break unless next_tier
          break unless step < policy.max_promotions
          break unless policy.escalate?(current_visit) || required_unmet

          # Promote: this junior visit is provenance only — its reconciliation is
          # NOT applied. Carry its proposed claims up for the senior to review.
          mark_superseded!(current_visit)
          prior_visit  = current_visit
          proposed     = current_parsed["claims"]
          step        += 1
          current_tier = next_tier
        end

        # Recompute unmet against the FINAL tier's claims. If still unmet at the top
        # of the climb, the visit finalizes succeeded but mints no verified and is
        # flagged (reconciliation["required_unmet"] = true).
        final_unmet = required.present? && required_terms_unmet?(required, current_parsed["claims"])

        # Only the FINAL tier's visit reconciles and writes claims. It is also the
        # only place v0.3 suggestions are persisted (junior visits never persist).
        finalize_final_visit!(current_visit, current_parsed, current_tier, policy,
                              contract: contract, required: required, required_unmet: final_unmet)
        Enliterator::Measures.recompute!(tendable)
        current_visit
      rescue => e
        # A visit whose claims could not be written is still `running` in the table;
        # it fails here. run_tier_visit has already failed its own.
        fail_visit!(current_visit, e) if current_visit && Enliterator::Visit.exists?(id: current_visit.id, status: "running")
        raise
      end

      # The mem0-style ADD/UPDATE/DELETE/NOOP reconcile contract.
      #
      # `proposed` is an array of `{ "key", "value", "confidence", "op" }`.
      # op ∈ ADD | UPDATE | DELETE | NOOP. When op is absent it defaults to UPDATE
      # if a live claim already exists for the key, otherwise ADD.
      #
      # `attributed_to` / `tier` are stamped on created claims (provenance). When
      # `may_verify` is true AND the model asserted high confidence for a claim,
      # that claim is minted `verified`; otherwise `draft`.
      #
      # The record's claims are locked meanwhile, so two readings at once take turns
      # and the second works from what the first left. (An ADD beside a live claim
      # still makes a second one: a key may hold several values.)
      #
      # Returns `{added:[keys], updated:[keys], deleted:[keys], noop:[keys]}`.
      def reconcile!(proposed, visit, **opts)
        return { added: [], updated: [], deleted: [], noop: [] } if proposed.blank?

        tendable.with_claims_lock { reconcile_locked!(proposed, visit, **opts) }
      end

      def reconcile_locked!(proposed, visit, attributed_to:, tier:, may_verify:)
        recon = { added: [], updated: [], deleted: [], noop: [] }

        # Keys a host has marked (Policy#keys_hold) are written by their own rule, all
        # entries of the answer together. Without a mark nothing below changes.
        marked, unmarked = proposed.partition { |raw| holding_for(raw["key"] || raw[:key]) }
        marked.group_by { |raw| (raw["key"] || raw[:key]).to_s }.each do |key, entries|
          write_marked!(key, entries, visit, recon, attributed_to: attributed_to, tier: tier, may_verify: may_verify)
        end

        unmarked.each do |raw|
          key = raw["key"] || raw[:key]
          next if key.blank?

          value      = raw.key?("value") ? raw["value"] : raw[:value]
          confidence = raw["confidence"] || raw[:confidence]
          existing   = live_claim_for(key)
          op         = normalize_op(raw["op"] || raw[:op], existing)
          status     = claim_status(may_verify: may_verify, confidence: confidence, raw: raw)

          case op
          when "ADD"
            if existing&.locked
              # v0.73 (the durability hole): a model emitting an explicit
              # op:"ADD" against a locked claim would mint a live SIBLING
              # beside it — the phantom returns, and live_claim_for over two
              # live rows goes nondeterministic. A locked claim must never
              # acquire a live sibling, whatever op the model chose — this
              # guards adjudication blanks AND correct_claim! anchors alike
              # (the UPDATE and DELETE branches already refuse; ADD was the
              # one door left open).
              recon[:noop] << key
            else
              create_claim(
                key: key, value: value, confidence: confidence, visit: visit,
                attributed_to: attributed_to, tier: tier, status: status
              )
              recon[:added] << key
            end

          when "UPDATE"
            if existing.nil?
              if blank_value?(value)
                # Blank on nonexistent — nothing to write; let required-unmet / lacuna path handle it.
                recon[:noop] << key
              else
                # Nothing to update — treat as an ADD so the claim isn't lost.
                create_claim(
                  key: key, value: value, confidence: confidence, visit: visit,
                  attributed_to: attributed_to, tier: tier, status: status
                )
                recon[:added] << key
              end
            elsif existing.locked
              # Curator anchor — never auto-supersede.
              recon[:noop] << key
            elsif value == existing.value
              # v0.75: an identical re-emission is a SURVIVAL, not a change —
              # superseding a claim with itself would refresh its authority
              # (tier/confidence/date) without new derivation: warrant
              # laundering. Measured incidence 0.7% (18 of 2,627 supersessions)
              # — a footnote in volume, principled in kind. The visit's own row
              # records the re-emission; the standing claim's history stays
              # immutable (confidence deliberately NOT updated).
              recon[:noop] << key
            else
              fresh = create_claim(
                key:           key,
                value:         value,
                confidence:    confidence,
                visit:         visit,
                attributed_to: attributed_to,
                tier:          tier,
                status:        status,
                derived_from:  [ { "type" => "claim", "id" => existing.id } ]
              )
              existing.supersede!(fresh)
              recon[:updated] << key
            end

          when "DELETE"
            if existing.nil?
              recon[:noop] << key
            elsif existing.locked
              recon[:noop] << key
            else
              # Tombstone: superseded with no replacement.
              existing.update!(status: "superseded")
              recon[:deleted] << key
            end

          else # NOOP
            if existing.nil? && !blank_value?(value)
              # Cannot no-op a claim that doesn't exist — the model supplied a value, so ADD it.
              create_claim(
                key: key, value: value, confidence: confidence, visit: visit,
                attributed_to: attributed_to, tier: tier, status: status
              )
              recon[:added] << key
            else
              recon[:noop] << key
            end
          end
        end

        recon
      end

      # Leaves the key with one live claim (old duplicates aside: it works on the locked
      # one, else the newest, and says that others stand).
      def write_marked!(key, entries, visit, recon, attributed_to:, tier:, may_verify:)
        standing, *siblings = tendable.enliterator_claims.live.where(key: key, context_id: context&.id)
                                      .order(locked: :desc, created_at: :desc, id: :desc).to_a
        log_event("live_siblings", facet: facet, key: key, tendable: tendable_ref, count: siblings.size + 1) if siblings.any?

        entries = entries.map do |raw|
          { op: normalize_op(raw["op"] || raw[:op], standing), value: raw.key?("value") ? raw["value"] : raw[:value], raw: raw }
        end
        step = KeyAnswer.new(holding_for(key), entries, standing).step
        step.notes.each { |note| (recon[note] ||= []) << key }

        case step.action
        when :keep
          recon[:noop] << key
        when :retire
          standing.update!(status: "superseded")
          recon[:deleted] << key
        when :write
          confidences = step.from.map { |e| e[:raw]["confidence"] || e[:raw][:confidence] }
          statuses    = step.from.zip(confidences).map { |e, c| claim_status(may_verify: may_verify, confidence: c, raw: e[:raw]) }
          if step.joined
            confidences << standing.confidence
            statuses    << standing.status
          end
          fresh = create_claim(
            key: key, value: step.value, confidence: confidences.compact.min, visit: visit,
            attributed_to: attributed_to, tier: tier, status: statuses.min_by { |status| Enliterator::Claim::STATUSES.index(status) },
            derived_from: standing ? [ { "type" => "claim", "id" => standing.id } ] : []
          )
          standing&.supersede!(fresh)
          recon[standing ? :updated : :added] << key
          if step.joined && step.value.size > LONG_LIST
            log_event("long_list", facet: facet, key: key, tendable: tendable_ref, count: step.value.size)
          end
        end
      end

      # The tendable's "primary" embedding's nearest corpus NEIGHBORS (excluding
      # self), resolved to the embeddable RECORDS so the model can actually read
      # and reference them (title/summary) — the chapter's "corpus meeting the
      # record". Returns records ordered nearest-first, or [] if this record has no
      # primary embedding yet. (v0.4: previously returned bare Embedding rows, which
      # carried no title/text — the model couldn't connect to records it couldn't see.)
      def nearest_neighbors(tendable, limit:)
        own = tendable.enliterator_embeddings.find_by(kind: "primary")
        return [] if own.nil? || own.embedding.nil?

        pool = Enliterator::Embedding.where(kind: "primary")
        # v0.13 (rule 3): within a context, neighbors are fellow MEMBERS — an EO
        # reads against other EOs, not the undifferentiated corpus. The context
        # IS the neighborhood. Root/nil keeps corpus-wide retrieval (v0.12 path).
        if context
          membership = Enliterator::ContextMembership
                         .where(context_id: context.id)
                         .where("enliterator_context_memberships.member_type = enliterator_embeddings.embeddable_type")
                         .where("enliterator_context_memberships.member_id = enliterator_embeddings.embeddable_id")
          pool = pool.where(membership.arel.exists)
        elsif Enliterator.configuration.default_reading_scope &&
              Enliterator.reading_scope == :whole &&
              (decl = Enliterator.configuration.topology&.declaration_for_member(tendable.class.name))
          # v0.56: a member of a declared WHOLE reads against its own whole at root
          # — a TSI chapter's neighbors are TSI chapters, never another book's. The
          # scope is GROUPING-DIRECT (the host FK, the source of truth per the
          # shape-of-a-collection spec §7), deliberately NOT the derived context's
          # membership rows — those could lag or be unseeded, and a flag that
          # claims whole-scoping must never silently deliver an empty or corpus
          # pool. Table/column names come from the declared member class (engine-
          # side literals, never user input); CAST matches the planner's precedent
          # for text member_id against host PKs. A nil FK means no whole — the
          # honest fallback is corpus-wide. Explicit `context:` (above) still wins.
          whole_id = tendable.public_send(decl.foreign_key)
          if whole_id
            member_klass = decl.member_class
            pool = pool.where(embeddable_type: decl.member_type)
                       .where(
                         "enliterator_embeddings.embeddable_id IN " \
                         "(SELECT CAST(#{member_klass.primary_key} AS TEXT) FROM #{member_klass.table_name} " \
                         "WHERE #{decl.foreign_key} = ?)", whole_id
                       )
          end
        end

        # Fetch one extra so we can drop self without falling short.
        pool.nearest_neighbors(:embedding, own.embedding, distance: "cosine")
          .first(limit + 1)
          .reject { |e| e.id == own.id }
          .first(limit)
          .map(&:embeddable)
          .compact
      end

      private

      # The neighbours this adapter may read: an in-house only record is not
      # shown to a model outside.
      def neighbors_for(adapter)
        near, barred = nearest_neighbors(tendable, limit: 5).partition { |n| Enliterator::InHouse.permits?(n, adapter) }
        log_left_out(neighbours: barred.size)
        near
      end

      # How much an outside model was not shown, never which records.
      def log_left_out(**counts)
        log_event("in_house_left_out", facet: facet, tendable: tendable_ref, **counts) if counts.values.any?(&:positive?)
      end

      # ---- staffing helpers ------------------------------------------------

      # One model per tier for the whole climb: the one that was asked about is the
      # one that is called.
      def adapter_for(tier) = (@adapters ||= {})[tier.to_s] ||= Enliterator.llm(tier: tier)

      # Which tiers may read this record, where the climb starts, and the climb in ladder
      # order. Raises where none may. Records nothing: no visit exists yet.
      def climb_for_record(policy)
        allowed = clamp_to_context_caps(policy, policy.allowed_tiers(tendable, facet, path: @path_keys))
        # E.g. an in-house only record and no in-house tier.
        if allowed.empty?
          raise Enliterator::NoReader,
                "No staffing tier may run #{tendable.class.name}/#{tendable.id} " \
                "on facet #{facet.inspect} (allowed ladder is empty after constraints)."
        end

        start_tier = clamp_start_tier(policy.tier_for(facet, path: @path_keys), allowed)
        climb      = ladder_climb(start_tier, allowed)
        check_in_house_climb!(climb.first(policy.max_promotions + 1))
        [ allowed, start_tier, climb ]
      end

      # An in-house only record is refused before the first model is paid when a model
      # this climb can reach may not see it. Each visit still asks its own model too.
      def check_in_house_climb!(tiers)
        return unless Enliterator::InHouse.only?(tendable)

        tiers.each do |tier|
          adapter = adapter_for(tier)
          refuse_null!(adapter, tier)
          Enliterator::InHouse.check!(tendable, adapter, tier: tier)
        end
      end

      # The candidate vocabulary is resolved once for the whole climb, so one model
      # outside is enough to leave out what in-house only records proposed. The models
      # decide, not the tiers' names (run_tier_visit).
      def candidates_for(allowed, contract)
        read = -> { Enliterator::Vocabulary.candidates_for(facet, context: context, established: contract) }
        return read.call unless Enliterator::InHouse.in_use?
        return read.call if allowed.all? { |tier| Enliterator::InHouse.allows?(adapter_for(tier)) }

        shown = Enliterator::InHouse.outside(&read)
        log_left_out(candidates: (Array(read.call).pluck(:proposed_key) - Array(shown).pluck(:proposed_key)).size)
        shown
      rescue Enliterator::InHouse::Refused => e
        Enliterator.logger&.warn("[enliterator] no candidate vocabulary shown (in-house only records, no scope of them): #{Enliterator.log_message(e)}")
        nil
      end

      # Run one tending at a tier, recording the Visit (tier, tokens, raw,
      # escalation linkage). Does NOT reconcile — the loop decides which visit
      # writes. Returns [visit, parsed].
      def run_tier_visit(tier:, step:, escalated_from:, proposed_by_lower:, contract: nil, required: nil, candidates: nil, scope_notes: nil, holds_several: nil)
        adapter = adapter_for(tier)
        log_event("resolve", tier: tier, adapter: adapter.class.name, model_id: adapter.model_id,
                             facet: facet, tendable: tendable_ref, step: step)
        refuse_null!(adapter, tier)
        # The ladder was clamped by the tiers' names. Without a gateway every name
        # leads to the host's one adapter, so the model itself is asked too.
        Enliterator::InHouse.check!(tendable, adapter, tier: tier)
        started = Time.current

        attrs = {
          facet:           facet,
          context:          context,
          heartbeat:        @heartbeat,
          reason:           @reason,
          status:           "running",
          model:            adapter.model_id,
          tier:             tier.to_s,
          applied:          true,                 # provisional; flipped to false if superseded
          escalation_step:  step,
          escalated_from:   escalated_from,
          prompt_version:   PROMPT_VERSION,
          started_at:       started
        }
        # v0.61.1: record whether this visit re-derived vs inherited. Guarded on the
        # column's presence — the engine ships as a bundler local override, so a host
        # may be running this code BEFORE it runs the migration; the write must tolerate
        # the column's absence (until migrated the gauge simply reads null = not-re-derived).
        attrs[:re_derived] = re_derive? if visit_has_re_derived_column?
        visit = tendable.enliterator_visits.create!(**attrs)

        begin
          state = tendable.literacy_state(facet: facet, context: context)
          # v0.76: the ids of exactly the claims that state carries — stamped
          # on the visit (input_refs.state_claim_ids), never into the prompt.
          @state_claim_ids = tendable.literacy_claim_ids(context: context)
          # Senior REVIEWS junior: hand the lower tier's draft claims up so the
          # prompt presents them explicitly (Base#build_user pulls this key out).
          state = state.merge("proposed_by_lower_tier" => proposed_by_lower) if proposed_by_lower

          neighbors = neighbors_for(adapter)
          tags      = spend_tags(tier: tier, step: step)
          # v0.75: hoisted so the finalize can stamp the warrant paper — the
          # digest of the FULL text THIS visit's reader was given. Deliberately
          # fetched inside the begin (a raising host enliterator_text still
          # gets its failure recorded on the visit row, rule 3), so the stamp
          # lands at finalize, not creation; a failed visit keeps digest nil
          # (unknown), which is the honest reading.
          text = tendable.enliterator_text(facet: facet)

          response = tend_with_optional_kwargs(
            adapter,
            text:      text,
            facet:    facet,
            state:     state,
            neighbors: neighbors,
            tags:      tags,
            contract:  contract,
            required:  required,
            candidates: candidates,
            scope_notes: scope_notes,
            holds_several: holds_several,
            source_changed: re_derive?
          )
          parsed = response.parsed || {}

          # Stamp the per-visit record. raw_response carries the model's self-
          # escalate flag (if any) so Policy#escalate? can read it back. The visit
          # stays `running`: it succeeds together with its claims, or as a junior
          # visit that hands its claims up (succeed!).
          duration_ms = ((Time.current - started) * 1000).round
          finalize_attrs = {
            raw_response:   raw_with_escalate(response, parsed),
            confidence:     parsed["confidence"],
            input_refs:     input_refs_for(visit, neighbors: neighbors, state: state),
            tokens:         tokens_of(response),
            duration_ms:    duration_ms,
            model:          resolved_model_of(response, visit.model)
          }
          merge_source_stamp!(finalize_attrs, text)
          visit.update!(**finalize_attrs)

          [ visit, parsed ]
        rescue => e
          fail_visit!(visit, e)
          raise
        end
      end

      # Apply the final tier's reconciliation and stamp the visit's reconciliation
      # summary. This is the ONLY place claims are written in the staffing path —
      # and the ONLY place v0.3 suggestions are persisted (junior visits never do).
      #
      # CONTRACT (v0.3): when the facet has an output contract, reconcile ONLY the
      # claims whose key is in the allowed vocabulary; off-list keys are dropped (the
      # schema enum should already prevent them — this is the safety net). When no
      # contract, reconcile ALL proposed claims (v0.2, byte-identical).
      def finalize_final_visit!(visit, parsed, tier, policy, contract: nil, required: nil, required_unmet: false)
        # v0.5: a still-unmet required key at the top of the climb bars `verified` —
        # we never mint a verified claim for a facet that failed to produce a
        # mandated fact. When required_unmet is false this is unchanged from v0.4.
        may_verify = policy.may_verify?(tier) && !required_unmet
        claims     = contract.nil? ? parsed["claims"] : filter_claims_to_contract(parsed["claims"], contract)

        # The gaps, the claims and the visit's success are one transaction under the
        # record's lock: all of it lands, or none.
        recon = tendable.with_claims_lock do
          write_final_claims!(visit, claims, parsed, tier, may_verify: may_verify,
                              required: required, required_unmet: required_unmet)
        end
        log_visit(visit)
        log_event("reconcile", visit_id: visit.id, facet: facet, tier: tier,
                              ops: recon_ops(recon), required_unmet: (required_unmet || nil))

        # Persist the model's proposed key additions for governance. No-op when the
        # model emitted no suggestions (so the contract-absent path never touches the
        # suggestions table). After the commit: the host's sink may be slow or raise,
        # and must neither hold the record's lock nor undo its claims.
        persist_suggestions!(parsed["suggestions"], visit: visit, tier: tier)

        recon
      end

      def write_final_claims!(visit, claims, parsed, tier, may_verify:, required:, required_unmet:)
        # v0.46: record unmet REQUIRED terms as Lacunae and evict the standing
        # empty-required parasite, so a gap is a named known-unknown rather than a
        # contentless claim. Operates on the contract-filtered `claims` local (drops
        # the blank/DELETE-on-required entries before reconcile!). Gated — off ⇒ this
        # is skipped ⇒ `claims` is unchanged ⇒ reconcile! and the visit are byte-identical.
        if Enliterator.configuration.record_lacunae && required.present?
          claims = apply_lacunae!(claims, parsed: parsed, required: required, visit: visit)
        end

        recon = reconcile!(
          claims, visit,
          attributed_to: "#{tier}:#{visit.model}",
          tier:          tier.to_s,
          may_verify:    may_verify
        )
        # Flag ONLY when truly unmet, so the contract-absent / required-absent path
        # writes the exact same reconciliation hash as v0.4 (specs assert it).
        recon[:required_unmet] = true if required_unmet
        succeed!(visit, applied: true, reconciliation: recon)
        recon
      end

      def succeed!(visit, **attrs) = visit.update!(status: "succeeded", finished_at: Time.current, **attrs)

      def log_visit(visit)
        log_event("visit", visit_id: visit.id, facet: facet, tier: visit.tier, step: visit.escalation_step,
                           confidence: visit.confidence, applied: visit.applied,
                           tokens: token_total(visit.tokens), duration_ms: visit.duration_ms,
                           status: visit.status)
      end

      # v0.46 (gated): turn unmet required terms into Lacunae and evict the standing
      # empty-required parasite. For each required term, satisfaction is judged
      # live-aware — against BOTH this visit's claims AND the live store (a prior
      # GOOD claim satisfies even if this visit returned blank, so we never open a
      # lacuna for a fact already held, nor retract that good claim). This is a NEW
      # check, deliberately NOT `required_terms_unmet?` (visit-only) — reusing that
      # would clobber a prior good claim. Returns the (possibly reduced) claim set.
      def apply_lacunae!(claims, parsed:, required:, visit:)
        # One answer may name a key more than once, so all its entries are kept, in order.
        proposed = Array(claims).grep(Hash).group_by { |c| (c["key"] || c[:key]).to_s }
        absences = absences_index(parsed)

        drop = []
        Array(required).map(&:to_s).each do |key|
          entries = proposed.fetch(key, [])
          live    = live_claim_for(key)

          # A required key must never be blanked or DELETEd by this visit: drop any
          # blank-valued or op=DELETE proposed claim for it BEFORE reconcile! —
          # UNCONDITIONALLY (not only when unmet), so a prior GOOD live claim is
          # protected from a blank/DELETE supersede even in the satisfied branch
          # (round-6 hazard: DELETE-on-good). An omitted key has nothing to drop.
          # Only the empty entry itself goes, never one with a value beside it. A
          # DELETE with a value after it is a replacement, and stays, unless the key is
          # marked: then the order of an answer's entries has no meaning.
          last_value     = entries.rindex { |c| supplies_value?(c) }
          visit_supplies = !last_value.nil?
          drop.concat(entries.reject.with_index { |c, i|
            supplies_value?(c) || (delete_op?(c) && visit_supplies && i < last_value && !holding_for(key))
          })

          live_satisfies = live && !blank_value?(live.value)

          if visit_supplies || live_satisfies
            tendable.enliterator_lacunae.open
                    .find_by(facet: facet, key: key, context_id: context&.id)
                    &.close!(by_visit: visit, reason: "supplied")
            next
          end

          # Unmet (no non-blank value in this visit or the live store): open/refresh
          # the lacuna (diagnosis from absences, else undiagnosed).
          diag      = absences[key]
          diagnosis = diag && diag[:diagnosis]
          note      = diag && diag[:note]

          # v0.71: the READER cannot answer the question v0.46.1 asks it. It is shown
          # the surrogate and never the item, so when extraction has failed it
          # truthfully reports the text is `silent` — and is wrong about the item,
          # which holds the fact. The SURVEY knows. Where a condition probe says the
          # surrogate is a damaged copy, the engine's knowledge outranks the reader's
          # inference. The reader's answer is preserved in the note rather than
          # overwritten: an override that hides what it overrode is not an
          # improvement in honesty, only a change of opinion.
          if diagnosis != "defective_surrogate" && Enliterator::Condition.surrogate_defective?(tendable)
            was      = diagnosis.presence || "undiagnosed"
            probes   = Enliterator::Condition.surrogate_defect_probe_names.join(", ")
            note     = [ note.presence, "engine override: reader said #{was}; " \
                                        "condition probe (#{probes}) reports the surrogate is defective" ]
                         .compact.join(" — ")
            diagnosis = "defective_surrogate"
          end

          Enliterator::Lacuna.open_or_refresh(
            tendable: tendable, facet: facet, key: key, context: context,
            diagnosis: diagnosis, note: note, visit: visit
          )
          # Evict the standing live blank. The record's lock is held since before
          # `live` was read, so no other writer can have put a value in it. The
          # still-current guard (superseded_by_id IS NULL) covers writes that don't
          # take the lock. Tombstone shape (status only), matching retract_claim! /
          # reconcile!'s DELETE.
          if live && !live.locked && blank_value?(live.value)
            Enliterator::Claim.where(id: live.id, superseded_by_id: nil)
                              .update_all(status: "superseded", updated_at: Time.current)
          end
        end

        return claims if drop.empty?
        Array(claims).reject { |c| drop.any? { |d| d.equal?(c) } }
      end

      def delete_op?(claim) = (claim["op"] || claim[:op]).to_s.strip.upcase == "DELETE"

      # A proposed claim that asserts a fact: a value, and not a DELETE.
      def supplies_value?(claim)
        !delete_op?(claim) && !blank_value?(claim.key?("value") ? claim["value"] : claim[:value])
      end

      # {term => {diagnosis:, note:}} parsed from a model's `absences` array (the
      # v0.46.1 diagnosis producer). Empty in the core — no adapter emits absences
      # yet — so every gap defaults to `undiagnosed`. Tolerant of symbol/string keys.
      def absences_index(parsed)
        arr = parsed && (parsed["absences"] || parsed[:absences])
        return {} unless arr.is_a?(Array)
        arr.each_with_object({}) do |a, h|
          next unless a.is_a?(Hash)
          term = (a["term"] || a[:term]).to_s
          next if term.empty?
          h[term] = { diagnosis: (a["diagnosis"] || a[:diagnosis]), note: (a["note"] || a[:note]) }
        end
      end

      # Keep only proposed claims whose key is in the contract's allowed vocabulary.
      # Preserves order; drops nothing extra. A nil/blank proposal array stays as-is.
      def filter_claims_to_contract(proposed, contract)
        return proposed if proposed.blank?
        allowed = Array(contract.keys).map(&:to_s).to_set
        proposed.select do |raw|
          key = (raw["key"] || raw[:key]).to_s
          allowed.include?(key)
        end
      end

      # Materialize each suggestion the model proposed into an Enliterator::Suggestion
      # row carrying full provenance (tendable, facet, final tier/model, final visit).
      # Fires Enliterator.configuration.suggestion_sink per row when configured.
      def persist_suggestions!(suggestions, visit:, tier:)
        return if suggestions.blank?

        sink = Enliterator.configuration.suggestion_sink
        # v0.9 convergence: a key the curator already mapped/approved/rejected must
        # NOT re-file (the queue would re-litigate forever). Suppress it and bump the
        # term's post_verdict_attempts so "the model keeps wanting this" stays visible.
        # v0.13 (rule 4): verdicts visible FROM this context — own + ancestors + root.
        # A sibling context's verdict never suppresses here.
        resolved = Enliterator::Suggestion.resolved_keys(context: context)

        Array(suggestions).each do |raw|
          next unless raw.respond_to?(:[])
          proposed_key = (raw["proposed_key"] || raw[:proposed_key]).to_s
          next if proposed_key.blank?

          if resolved.include?(proposed_key)
            Enliterator::ProposedTerm.where(proposed_key: proposed_key)
              .update_all("post_verdict_attempts = post_verdict_attempts + 1, updated_at = NOW()")
            next
          end

          attrs = {
            tendable:     tendable,
            facet:       facet,
            context:      context,
            proposed_key: proposed_key,
            rationale:    raw["rationale"] || raw[:rationale],
            tier:         tier.to_s,
            model:        visit.model,
            visit:        visit
          }
          # Only set example_value when the model provided one, so the column keeps
          # its jsonb default ({}) otherwise.
          example = raw.key?("example_value") ? raw["example_value"] : raw[:example_value]
          attrs[:example_value] = example unless example.nil?

          suggestion = Enliterator::Suggestion.create!(**attrs)

          sink.call(suggestion) if sink.respond_to?(:call)
        end
      end

      # A junior visit whose reconciliation was discarded by escalation. It stays
      # in the immutable history as provenance, but is NOT authoritative.
      def mark_superseded!(visit)
        succeed!(visit, applied: false)
        log_visit(visit)
      end

      # Clamp the policy's chosen tier into the allowed ladder. If the assigned
      # tier is disallowed (constraints), start at the first allowed tier.
      def clamp_start_tier(tier, allowed)
        tier = tier.to_s
        allowed.include?(tier) ? tier : allowed.first
      end

      # The escalation climb available from `start_tier`, restricted to the
      # allowed set, order preserved. Always begins with start_tier.
      def ladder_climb(start_tier, allowed)
        idx = allowed.index(start_tier)
        return [ start_tier ] if idx.nil?
        allowed[idx..] || [ start_tier ]
      end

      # Call #tend, passing the optional `tags:`/`contract:` keywords ONLY when the
      # adapter's #tend accepts them. `contract:` is additionally passed only when
      # non-nil, so an unconstrained facet (no contract) yields a call byte-identical
      # to v0.2 even on adapters that DO accept `contract:`. The Gateway accepts both;
      # Null/Bedrock accept `contract:` (and ignore it); per-tier stubs that accept
      # only `tags:` (escalation spec) still work — they're never handed a contract.
      def tend_with_optional_kwargs(adapter, text:, facet:, state:, neighbors:, tags:, contract:, required: nil, candidates: nil, scope_notes: nil, source_changed: false, holds_several: nil)
        kwargs = { text: text, facet: facet, state: state, neighbors: neighbors }
        kwargs[:tags]       = tags       if adapter_accepts_kwarg?(adapter, :tags)
        kwargs[:contract]   = contract   if !contract.nil?   && adapter_accepts_kwarg?(adapter, :contract)
        kwargs[:required]   = required   if !required.nil?   && adapter_accepts_kwarg?(adapter, :required)
        kwargs[:candidates] = candidates if !candidates.nil? && adapter_accepts_kwarg?(adapter, :candidates)
        kwargs[:scope_notes] = scope_notes if !scope_notes.nil? && adapter_accepts_kwarg?(adapter, :scope_notes)
        # v0.59: pass source_changed ONLY when TRUE (a re-derive visit), so a normal
        # visit or a flag-off host omits the kwarg entirely ⇒ the adapter's default
        # `source_changed: false` ⇒ byte-identical prompt.
        kwargs[:source_changed] = true   if source_changed  && adapter_accepts_kwarg?(adapter, :source_changed)
        kwargs[:holds_several] = holds_several if tell_several?(adapter, holds_several)
        adapter.tend(**kwargs)
      end

      # Can this reader be told which keys hold several values? One that can't knows only
      # the general rule and would replace a list by its one new term. So for its answer
      # those keys are written as if they had no mark (holding_for).
      def tell_several?(adapter, keys)
        told = keys.present? && adapter_accepts_kwarg?(adapter, :holds_several)
        @several_untold = keys.present? && !told
        log_event("several_not_told", facet: facet, tendable: tendable_ref, adapter: adapter.class.name, keys: keys.size) if @several_untold
        told
      end

      def adapter_accepts_kwarg?(adapter, name)
        method = adapter.method(:tend)
        method.parameters.any? { |type, pname| pname == name && %i[key keyreq].include?(type) }
      rescue NameError
        false
      end

      # True when this tend should RE-DERIVE (distrust prior claims, re-read current
      # text) rather than inherit. Two triggers feed the same `source_changed:` prompt:
      #   * v0.61 "revalidate" — a DELIBERATE drain of already-sedimented claims
      #     (Revalidation / the rake). Always re-derives: the invocation IS the opt-in,
      #     so it needs no config flag (nothing emits this reason in normal operation ⇒
      #     byte-identical).
      #   * v0.59 "source_change" — the heartbeat's automatic edit signal. Re-derives
      #     only when `config.rederive_on_source_change` is on.
      # Any other reason ⇒ false ⇒ the kwarg is omitted (byte-identical). Staffing path
      # only — the injected-llm back-compat path never sets it.
      def re_derive?
        return true if @reason.to_s == "revalidate"
        Enliterator.configuration.rederive_on_source_change && @reason.to_s == "source_change"
      end

      # v0.61.1: is the (host's) visits table migrated for `re_derived`? Guards the
      # write so a host running this override before its migration keeps tending
      # (column_names is schema-cached, so this is cheap).
      def visit_has_re_derived_column?
        return @visit_has_re_derived if defined?(@visit_has_re_derived)
        @visit_has_re_derived = Enliterator::Visit.column_names.include?("re_derived")
      end

      # v0.75: same guard discipline for the warrant-paper columns — the engine
      # ships as a bundler local override, so this code can run BEFORE the
      # host's migration; until migrated, visits simply carry no digest
      # (warrant_stale? reads that as UNKNOWN).
      def visit_has_source_digest_column?
        return @visit_has_source_digest if defined?(@visit_has_source_digest)
        @visit_has_source_digest = Enliterator::Visit.column_names.include?("source_digest")
      end

      # The warrant paper: MD5 over the FULL text this visit's reader was given
      # (the audit convention — ceilings are recorded separately, examiner.rb).
      def merge_source_stamp!(attrs, text)
        return unless text
        s = text.to_s
        merge_source_layout!(attrs, s)
        return unless visit_has_source_digest_column?
        attrs[:source_digest] = Digest::MD5.hexdigest(s)
        attrs[:source_chars]  = s.length
      end

      # v0.84: the BASIS paper beside the digest — what kind of text sat where
      # in what this visit read (catalog record, document text, AI summary,
      # the engine's reading notes). Dated at mint, so a later reader never has
      # to infer it from the text as it stands now. Stamped only when it says
      # more than "undeclared" (a host that declares nothing and has no
      # notebook keeps the pre-v0.84 input_refs exactly); Part visits are
      # document_section by type and need no stamp.
      def merge_source_layout!(attrs, s)
        return if tendable.is_a?(Enliterator::Part) || !attrs[:input_refs].is_a?(Hash)

        layout = Enliterator::SourceBasis.layout(tendable, facet: facet, source: s)
        return unless Enliterator::SourceBasis.informative?(layout)

        attrs[:input_refs] = attrs[:input_refs].merge(source_layout: layout)
      end

      # LiteLLM spend tags for one gateway request. The join key to LiteLLM's
      # authoritative dollars; also the shape Spend.by_facet approximates locally.
      def spend_tags(tier:, step:)
        [
          "enliterator",
          "host:#{host_name}",
          "facet:#{facet}",
          "tier:#{tier}",
          "esc:#{step}",
          "record:#{tendable.class.name}/#{tendable.id}"
        ]
      end

      def host_name
        if defined?(Rails) && Rails.respond_to?(:application) && Rails.application
          Rails.application.class.module_parent_name.to_s.underscore
        else
          "host"
        end
      rescue StandardError
        "host"
      end

      # ---- v0.5: silent-failure refusal + structured logging ---------------

      # Refuse to run a real tend through the inert Null adapter on the staffing
      # path. Raising HERE — before any Visit row is created — means a misconfigured
      # run (e.g. no ENLITERATOR_LLM_KEY) fails LOUDLY with ZERO phantom "succeeded"
      # Visit rows, instead of silently no-op-succeeding. Tests that legitimately
      # exercise Null set configuration.allow_null_llm = true (the suite opts in).
      def refuse_null!(adapter, tier)
        return unless adapter.is_a?(Enliterator::Adapters::LLM::Null)
        return if Enliterator.configuration.allow_null_llm

        raise Enliterator::ConfigurationError,
              "Enliterator resolved the Null LLM adapter for tier #{tier.inspect} on a real tend " \
              "(#{tendable_ref}, facet #{facet.inspect}): no gateway key and no llm_adapter are " \
              "configured, so nothing would actually run. Set ENLITERATOR_LLM_KEY (or " \
              "configuration.llm_adapter), or set configuration.allow_null_llm = true to permit the " \
              "inert adapter."
      end

      # A stable "Class/id" reference for logs and error messages.
      def tendable_ref
        "#{tendable.class.name}/#{tendable.id}"
      end

      # True when ANY required key is absent from the proposed claims, or present
      # with a blank value. The signal that forces escalation / bars verified. A
      # claim "meets" a required key when it carries a non-blank value (op-agnostic:
      # ADD/UPDATE/NOOP of a real value all assert the fact).
      def required_terms_unmet?(required, claims)
        req = Array(required).map(&:to_s)
        return false if req.empty?

        satisfied = {}
        Array(claims).each do |c|
          next unless c.is_a?(Hash)
          key = (c["key"] || c[:key]).to_s
          val = c.key?("value") ? c["value"] : c[:value]
          satisfied[key] = true unless blank_value?(val)
        end
        req.any? { |k| !satisfied[k] }
      end

      # Blank = nil, empty/whitespace string, or empty array/hash.
      # v0.72: delegates to the shared definition — the reader and the
      # measurement stack must agree on what "empty" means.
      def blank_value?(value) = Enliterator::Claim.blank_value?(value)

      # Emit one structured log line for a tending event, nil-safe (no logger → no-op).
      # Shape: "[enliterator] event=<event> k=v k=v ...". Whitespace values are quoted;
      # nils dropped. Cheap; never raises. This is the active layer the silent failure
      # lacked — the `resolve` event names the adapter class + model_id every tend.
      def log_event(event, **fields)
        logger = Enliterator.logger
        return unless logger

        pairs = fields.compact.map { |k, v| "#{k}=#{log_val(v)}" }
        logger.info("[enliterator] event=#{event} #{pairs.join(' ')}".strip)
      rescue StandardError
        nil
      end

      def log_val(value)
        s = value.to_s
        s.match?(/\s/) ? s.inspect : s
      end

      # Total tokens out of a Visit.tokens jsonb, tolerant of string/symbol keys.
      def token_total(tokens)
        return 0 unless tokens.is_a?(Hash)
        (tokens["total"] || tokens[:total] || 0).to_i
      end

      # Op-count summary "+a ~u -d =n" from a reconciliation hash, for one-line logs.
      def recon_ops(recon)
        r = recon || {}
        "+#{Array(r[:added] || r['added']).size}" \
        " ~#{Array(r[:updated] || r['updated']).size}" \
        " -#{Array(r[:deleted] || r['deleted']).size}" \
        " =#{Array(r[:noop] || r['noop']).size}"
      end

      # v0.68: a visit records BOTH identities. `tier` is the alias we ROUTED by
      # ("enliterator-deep"); `model` is the backend that actually ANSWERED
      # ("bedrock_mantle/openai.gpt-5.6-sol"). They were the same string until a
      # gateway alias was repointed to a different vendor underneath us and every
      # row on both sides of the swap read identically — provenance that cannot
      # survive a backend change is not provenance. Adapters reporting no resolved
      # model keep the alias, so pre-v0.68 behavior is unchanged.
      def resolved_model_of(response, fallback)
        reported = response.respond_to?(:model) ? response.model : nil
        reported.presence || fallback
      end

      # ---- visit finalization ----------------------------------------------

      # The back-compat path's record of the call. run_tier_visit stamps its own.
      def stamp_response!(visit, response, parsed, started, neighbors:, state:, source_text: nil)
        attrs = {
          raw_response:   response.respond_to?(:raw) ? (response.raw || {}) : {},
          confidence:     parsed["confidence"],
          input_refs:     input_refs_for(visit, neighbors: neighbors, state: state),
          tokens:         tokens_of(response),
          duration_ms:    ((Time.current - started) * 1000).round,
          model:          resolved_model_of(response, visit.model)
        }
        merge_source_stamp!(attrs, source_text)
        visit.update!(**attrs)
      end

      # v0.90.1: a transient backend outage is recorded as `deferred`, not
      # `failed` — the heartbeat already defers the work (v0.41.1), and a
      # `failed` row would put the record in the planner's 24h failure backoff,
      # so a 4-hour gateway outage cost two nights (HSDL, 2026-10-08).
      def fail_visit!(visit, error)
        status = Enliterator::Adapters::LLM::Bedrock.unavailable?(error) ? "deferred" : "failed"
        visit.update_columns(
          status:      status,
          error:       error_text(error),
          finished_at: Time.current,
          updated_at:  Time.current
        )
        Enliterator::GatewayBudget.note_refusal!(error)
        log_event("fail", visit_id: visit.id, facet: facet, tier: visit.tier,
                          status: status, error: Enliterator.log_message(error))
      end

      # With what was behind it, where the error doesn't say: "Connection error." alone
      # can be an outage, a wrong address or a certificate. Kept short, and always text the
      # database takes: the visit has to end, whatever the error can say.
      def error_text(error)
        said  = message_of(error)
        cause = error.cause && message_of(error.cause)
        text  = said.truncate(1_500)
        cause.nil? || said.include?(cause) ? text : "#{text} (#{error.cause.class}: #{cause.truncate(300)})"
      end

      def message_of(error)
        error.message.to_s.encode("UTF-8", invalid: :replace, undef: :replace).delete("\0")
      rescue StandardError
        error.class.name.to_s
      end

      def input_refs_for(visit, neighbors:, state:)
        refs = {
          prior_visit_ids: prior_visit_ids(visit),
          neighbor_ids:    neighbors.map { |n| neighbor_id(n) }.compact,
          claim_keys:      Array(state[:claims]).map { |c| c[:key] }.compact
        }
        # v0.76: the implicit derivation channel's substrate — which CLAIMS
        # (ids, not just keys) were in the state this visit read. Stamped
        # cheap now, walked by a later version (the v0.75 digest lesson).
        refs[:state_claim_ids] = @state_claim_ids if @state_claim_ids
        # v0.67.1: present only when a context cap actually skipped a tier, so a
        # host that declares none keeps the pre-v0.67 provenance shape exactly.
        refs[:context_cap] = @context_cap_note if @context_cap_note
        refs
      end

      def tokens_of(response)
        response.respond_to?(:tokens) ? (response.tokens || {}) : {}
      end

      # Merge the parsed self-escalate flag into the raw response hash so
      # Policy#escalate? (which reads visit.raw_response) can see it. Leaves the
      # raw provider payload otherwise intact.
      def raw_with_escalate(response, parsed)
        raw = response.respond_to?(:raw) ? (response.raw || {}) : {}
        raw = raw.is_a?(Hash) ? raw.dup : {}
        flag = parsed.is_a?(Hash) ? (parsed["escalate"] || parsed[:escalate]) : nil
        raw["escalate"] = !!flag unless flag.nil?
        raw
      end

      # ---- reconcile helpers (shared) --------------------------------------

      # A created/updated claim may be `verified` only when the tier is permitted
      # AND the model asserted it — a high per-claim confidence or an explicit
      # verified/asserted flag. Otherwise it stays `draft`. Below the verify floor,
      # may_verify is false and claims are always draft (no cheap pass poisons the well).
      def claim_status(may_verify:, confidence:, raw:)
        return "draft" unless may_verify
        return model_mint_status if model_asserts_verified?(raw, confidence)
        "draft"
      end

      # v0.60: a MODEL self-confident claim is minted `asserted` (honest reconcile
      # status) when config.audit_warrant is on, reserving `verified` for a human
      # standing behind the claim (assert_claim! seed / correct_claim!). Flag off ⇒
      # `verified`, byte-identical. The `live` scope includes both.
      def model_mint_status
        Enliterator.configuration.audit_warrant ? "asserted" : "verified"
      end

      def model_asserts_verified?(raw, confidence)
        return true if truthy?(raw["verified"] || raw[:verified])
        asserted = raw["status"] || raw[:status]
        return true if asserted.to_s.downcase == "verified"
        confidence.to_f >= Enliterator.configuration.escalation_threshold &&
          confidence.to_f >= 0.6
      end

      def truthy?(value)
        value == true || value == "true" || value == 1 || value == "1"
      end

      # Resolve the proposed op, defaulting based on whether a live claim exists.
      def normalize_op(op, existing)
        normalized = op.to_s.strip.upcase
        return normalized if %w[ADD UPDATE DELETE NOOP].include?(normalized)

        existing ? "UPDATE" : "ADD"
      end

      # The live claim a proposed claim reconciles AGAINST — scoped to the tending
      # context (v0.13, fork A's chokepoint). The same key in a sibling or ancestor
      # context is a DIFFERENT claim: reconcile never crosses contexts; ancestors
      # are read-only context in literacy_state, never supersession targets.
      # context nil ⇒ NULL scope = root = the entire pre-v0.13 universe.
      # v0.2 declared `context_cap tier, tokens` — "inputs over it must
      # escalate/chunk" — and left it unwired (zero callers) until now. A tier
      # whose context window cannot hold this record is not ELIGIBLE, so the
      # ladder starts, and climbs, at one that can. Deliberately NOT truncation:
      # silently amputating the input is the degradation this engine exists to
      # refuse, and it contradicts the knob's own stated intent.
      #
      # No cap declared ⇒ returns the ladder untouched WITHOUT reading the
      # record's text — byte-identical to every host that has never declared one.
      def clamp_to_context_caps(policy, allowed)
        return allowed unless policy.context_caps_declared?
        return allowed if allowed.empty?

        text    = tendable.enliterator_text(facet: facet)
        fitting = policy.tiers_fitting(allowed, text)

        if fitting.any?
          # Skipping a tier changes which model reads the record and what it costs.
          # With a multi-tier ladder the oversized record simply starts higher, so
          # nothing FAILS — and an unexplained start tier is indistinguishable from
          # an assigned one on the ledger. Name the decision in both places an
          # operator looks: the log tail and the visit's own provenance.
          skipped = allowed - fitting
          if skipped.any?
            @context_cap_note = {
              "skipped"    => skipped,
              "est_tokens" => policy.estimated_tokens(text),
              "caps"       => skipped.to_h { |t| [ t, policy.context_cap_for(t) ] }
            }
            @context_cap_event = { skipped: skipped.join(","), est_tokens: @context_cap_note["est_tokens"],
                                   started_at_tier: fitting.first }
          end
          return fitting
        end

        largest = allowed.filter_map { |t| policy.context_cap_for(t) }.max
        raise Enliterator::NoReader,
              "No staffing tier can hold #{tendable.class.name}/#{tendable.id} on facet " \
              "#{facet.inspect}: the input is ~#{policy.estimated_tokens(text)} tokens and the " \
              "largest cap in its ladder admits #{largest}. Raise the cap, add a larger tier to " \
              "the ladder, or read the record in parts (Tending::Reading)."
      end

      # Is the key marked, and how? A key that holds several counts as unmarked while the
      # reader could not be told (tell_several?).
      def holding_for(key)
        holding = Enliterator::Vocabulary.holding_for(key, context: context)
        holding unless holding == :several && @several_untold
      end

      def live_claim_for(key)
        tendable.enliterator_claims.live.find_by(key: key, context_id: context&.id)
      end

      # v0.74: the resolved-path backstop — a key both REQUIRED and
      # precondition-bearing gets the precondition DROPPED, loudly. The ingest
      # guard catches same-declaration conflicts; this catches the cross-
      # context shape (root-required + context-precondition'd). Exclusions
      # (`not`) always survive — they never contradict an obligation.
      def scope_notes_minus_required(notes, required)
        return notes if notes.blank? || required.blank?

        req = Array(required).map(&:to_s)
        out = {}
        notes.each do |key, note|
          if req.include?(key.to_s) && note["applies_only_when"]
            log_event("scope_note_precondition_dropped", facet: facet, key: key,
                                                         tendable: tendable_ref,
                                                         reason: "key is required here — required wins")
            trimmed = note.except("applies_only_when")
            out[key] = trimmed if trimmed.any?
          else
            out[key] = note
          end
        end
        out.presence
      end

      # v0.73: required terms minus the ADJUDICATED ones — keys where a live
      # LOCKED BLANK claim stands (a curator ruled the key empty). ONE batched
      # indexed read (the v0.24 [key, context_id] index), never a query per
      # key; locked in SQL, blank in Ruby (jsonb blankness has three shapes).
      # nil in, nil out; `.presence` so full adjudication yields nil, not [].
      def effective_required(required, context)
        return required if required.blank?

        keys = Array(required).map(&:to_s)
        adjudicated = tendable.enliterator_claims.live
                              .where(key: keys, context_id: context&.id, locked: true)
                              .select { |c| Enliterator::Claim.blank_value?(c.value) }
                              .map(&:key)
        return required if adjudicated.empty?

        Array(required).reject { |k| adjudicated.include?(k.to_s) }.presence
      end

      # The prior AUTHORITATIVE visits this pass read for context (same facet, the
      # 5 most recent applied visits preceding this one — matching literacy_state,
      # including its v0.13 context scoping).
      def prior_visit_ids(visit)
        scope = tendable.enliterator_visits
          .applied
          .where(facet: facet)
          .where.not(id: visit.id)
        scope = scope.where(context_id: context.scope_ids) if context
        scope.order(created_at: :desc).limit(5).pluck(:id)
      end

      def create_claim(key:, value:, confidence:, visit:, attributed_to:, tier:, status: "draft", derived_from: [])
        tendable.enliterator_claims.create!(
          key:           key,
          context:       context,    # v0.13: write-down — claims land in the tending context
          value:         value,
          confidence:    confidence,
          status:        status,
          visit:         visit,
          attributed_to: attributed_to,
          tier:          tier,
          derived_from:  Array(derived_from) + basis_refs
        )
      end

      # v0.76: the taint-carrying edge entries appended to every claim this
      # visitor mints (empty for ordinary tends — byte-identical derived_from).
      def basis_refs
        @basis_refs ||= Array(@basis).map { |id| { "type" => "claim", "id" => id, "role" => "basis" } }
      end

      # An Embedding row's stable identity for input_refs provenance.
      def neighbor_id(neighbor)
        neighbor.respond_to?(:id) ? neighbor.id : nil
      end
    end
  end
end
