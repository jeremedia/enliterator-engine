module Enliterator
  module Staffing
    # The org chart for enliteration.
    #
    # Enliteration is the allocation of cognitive capacity to records — deciding
    # how much mind to bring to a record in a given state IS the curatorial act.
    # A tending **facet is a ROLE**; a LiteLLM **alias is a capability TIER**;
    # this policy is the **org chart** that maps roles to tiers, defines the
    # escalation ladder, and enforces the constraints (on-prem, context window,
    # verification floor) that keep a cheap pass from poisoning the well.
    #
    # Built with a block DSL:
    #
    #   Enliterator::Staffing::Policy.new do
    #     assign :summary, tier: "cheap"
    #     embedding_tier "embed"
    #     ladder ["cheap", "quality"]
    #     escalation_threshold 0.6
    #     max_promotions 1
    #     verify_floor "quality"
    #     on_prem_tiers ["cheap"]
    #     context_cap "instant", 4096
    #   end
    #
    # API consumed by the Visitor:
    #   tier_for(facet)              -> the alias for a role
    #   ladder_from(tier)            -> tiers at/after `tier` in ladder order
    #   escalate?(visit)             -> low confidence OR model flagged escalate
    #   may_verify?(tier)            -> tier at/above verify_floor
    #   allowed_tiers(tendable, facet) -> ladder clamped by constraints
    #   validate!(available_aliases) -> raise on unknown alias (fail fast at boot)
    class Policy
      DEFAULT_ESCALATION_THRESHOLD = 0.6
      DEFAULT_MAX_PROMOTIONS = 1

      attr_reader :assignments, :ladder_tiers, :embedding_alias, :on_prem_tier_list,
                  :context_caps, :term_lists, :required_term_map

      def initialize(&block)
        @assignments       = {}
        @ladder_tiers      = []
        @embedding_alias   = nil
        @escalation_threshold = DEFAULT_ESCALATION_THRESHOLD
        @escalate_when     = nil
        @max_promotions    = DEFAULT_MAX_PROMOTIONS
        @verify_floor      = nil
        @on_prem_tier_list = []
        @context_caps      = {}
        @term_lists     = {}
        @required_term_map  = {}
        # v0.74: SKOS-style scope notes, split from rich term declarations at
        # ingest ({facet => {key => {"not" => [...], "applies_only_when" => s}}}).
        # A PARALLEL channel: term_lists stays {key => String} forever, so the
        # eight consumers that interpolate descriptions never see a Hash.
        @scope_note_map = {}
        # v0.13: facet declarations scoped to a named collection context
        # ({context_key => {assignments:, term_lists:, required:}}). Declarations
        # OUTSIDE any `context` block land in the flat root registries above —
        # so a contextless policy is byte-identical to v0.12.
        @context_facets    = {}
        @current_context_key = nil
        # v0.25: facets declared `scheduled: false` — fully staffed (tier,
        # vocabulary, required terms all resolve) but excluded from heartbeat
        # lane planning. For orchestrated/manual tending (the deep read).
        @unscheduled_root  = Set.new
        # {context_key or nil => {default: :one or nil, keys: {key => :one/:several}}}
        @key_holdings      = {}

        instance_eval(&block) if block
      end

      # ---- DSL -------------------------------------------------------------

      # v0.13: scope facet declarations to a named COLLECTION CONTEXT (a node in
      # the Enliterator::Context tree, joined by key). Facets declared inside the
      # block belong to that context and are tended within it (declaration
      # location = tending scope); a context inherits every ancestor's facets and
      # its own declarations win on a name conflict. NOT related to #context_cap,
      # which bounds a tier's LLM context WINDOW — two concepts sharing a word.
      #
      #   context "executive-orders" do
      #     facet :directive, tier: "cheap", terms: { eo_number: "..." }
      #   end
      def context(key, &block)
        raise ArgumentError, "Policy context blocks cannot nest" if @current_context_key
        @current_context_key = key.to_s
        instance_eval(&block) if block
        self
      ensure
        @current_context_key = nil
      end

      # Map a facet (role) to a capability tier (alias) — in the current context
      # block's registry, or the root registry outside any block.
      def assign(facet, tier:)
        bucket[:assignments][facet.to_s] = tier.to_s
        self
      end

      # Map a facet (role) to a tier AND bind its output contract: the controlled
      # vocabulary of claim keys the model may assert on this facet. `terms` is a
      # `{ term_sym => "description" }` hash. Sets the tier exactly as #assign does,
      # then records the contract so the Visitor can constrain the prompt/schema and
      # route off-list observations into `suggestions`. Facets declared with #assign
      # (no contract) remain unconstrained — open terms, back-compat.
      # +required+ (v0.5, optional): a subset of `terms` the model MUST assert a
      # non-blank claim for. When a required term comes back absent or empty, the
      # Visitor forces escalation regardless of confidence, and the top tier refuses
      # to mint `verified` while a required term is unmet. nil/omitted ⇒ no required
      # terms ⇒ byte-identical to v0.3/v0.4.
      # +scheduled+ (v0.25, optional): `false` keeps the facet OUT of heartbeat
      # lane planning while leaving it fully staffed — tier, vocabulary, and
      # required terms still resolve for orchestrated or manual tending (the
      # deep read runs by deliberate invocation, never by the pacemaker).
      # Omitted ⇒ scheduled, byte-identical to v0.24.
      # v0.74: a term's value may be a rich Hash — `{ scope: "…", not: [...],
      # applies_only_when: "…" }` — SPLIT here, at the stringification site
      # (thesaurus scope notes: "here, not there" + "use only when…"; SKOS
      # skos:scopeNote, two renderings of one concept). The `scope` string
      # lands in term_lists so every existing consumer keeps the plain-String
      # shape; `not` (value exclusions) and `applies_only_when` (a key
      # precondition) land in the parallel scope_note_map. A term may carry
      # BOTH — they fix disjoint failure populations on the same key (the
      # precondition gates the key on documents where it does not apply; the
      # exclusion constrains values where it does). Plain-string terms:
      # byte-identical storage.
      #
      # `required` × `applies_only_when` on one key is FORBIDDEN: the REQUIRED
      # block says "these facts are present; find and assert them" while a
      # precondition says "emit nothing unless X" — the contradictory-
      # instruction shape v0.46.1 resolved by swap-not-append, except here
      # neither can win. Fail-fast at registration (house style).
      def facet(name, tier:, terms:, required: nil, scheduled: true)
        assign(name, tier: tier)
        req = Array(required).map(&:to_s).reject(&:empty?)

        lists = {}
        notes = {}
        terms.each do |k, v|
          key = k.to_s
          unless v.is_a?(Hash)
            lists[key] = v.to_s
            next
          end
          rich = v.transform_keys(&:to_s)
          lists[key] = rich["scope"].to_s
          note = {}
          exclusions = Array(rich["not"]).map(&:to_s).reject(&:empty?)
          note["not"] = exclusions if exclusions.any?
          cond = rich["applies_only_when"].to_s
          if cond.strip.length.positive?
            if req.include?(key)
              raise Enliterator::ConfigurationError,
                    "facet #{name}: term #{key} is REQUIRED and carries applies_only_when — " \
                    "'find and assert this' contradicts 'emit nothing unless…'; declare one or the other " \
                    "(conditionally-required is not yet modeled)"
            end
            note["applies_only_when"] = cond
          end
          notes[key] = note if note.any?
        end

        bucket[:term_lists][name.to_s] = lists
        bucket[:scope_notes][name.to_s] = notes if notes.any?
        bucket[:required][name.to_s] = req unless req.empty?
        bucket[:unscheduled] << name.to_s unless scheduled
        self
      end

      # Which claim keys hold ONE value and which hold SEVERAL, in the current context
      # block or at the root:
      #
      #   keys_hold default: :one, several: %w[index_terms cited_works]
      #
      # A key has at most one live claim per record and context; several values are a
      # list inside it (MARC's repeatable and non-repeatable fields, with the list in
      # place of repeated fields). The mark belongs to the key, not to a facet's term:
      # several facets may write one key, and an approved term has no line in code.
      # `default:` covers the keys that no line names, and can only be `:one`.
      # A key without a mark is told and written exactly as before.
      def keys_hold(default: nil, one: [], several: [])
        unless [ nil, "one" ].include?(default&.to_s)
          raise Enliterator::ConfigurationError, "keys_hold default: can only be :one (a key that holds several has to be named)"
        end

        here = (@key_holdings[@current_context_key] ||= { default: nil, keys: {} })
        here[:default] = :one if default
        { one: one, several: several }.each do |holding, keys|
          Array(keys).map(&:to_s).each do |key|
            if here[:keys].fetch(key, holding) != holding
              raise Enliterator::ConfigurationError, "keys_hold: #{key} is named both `one` and `several`"
            end
            here[:keys][key] = holding
          end
        end
        self
      end

      # The alias used for embedding calls (the embed role).
      def embedding_tier(tier = :__read__)
        return @embedding_alias if tier == :__read__
        @embedding_alias = tier&.to_s
        self
      end

      # Ordered tiers for escalation, junior -> senior, e.g. ["cheap", "quality"].
      def ladder(tiers = :__read__)
        return @ladder_tiers if tiers == :__read__
        @ladder_tiers = Array(tiers).map(&:to_s)
        self
      end

      # Confidence below which a visit escalates (default 0.6).
      def escalation_threshold(value = :__read__)
        return @escalation_threshold if value == :__read__
        @escalation_threshold = value.to_f
        self
      end

      # Override the escalation predicate entirely with a callable (visit) -> Bool.
      # When set, it composes with the model's recorded escalate flag in #escalate?.
      def escalate_when(callable = :__read__, &block)
        return @escalate_when if callable == :__read__ && block.nil?
        @escalate_when = block || callable
        self
      end

      # Bound the climb: how many promotions a single tending may make.
      def max_promotions(value = :__read__)
        return @max_promotions if value == :__read__
        @max_promotions = value.to_i
        self
      end

      # Minimum tier permitted to mint `verified` claims. Below the floor, claims
      # stay `draft` regardless of model assertion. Defaults to the top configured
      # tier (so a single-tier policy can verify).
      def verify_floor(tier = :__read__)
        return effective_verify_floor if tier == :__read__
        @verify_floor = tier&.to_s
        self
      end

      # Tiers that run on-prem (never routed off-prem, even on escalation).
      def on_prem_tiers(tiers = :__read__)
        return @on_prem_tier_list if tiers == :__read__
        @on_prem_tier_list = Array(tiers).map(&:to_s)
        self
      end

      # Set a context-window cap for a tier (inputs over it must escalate/chunk).
      def context_cap(tier, tokens)
        @context_caps[tier.to_s] = tokens.to_i
        self
      end

      # ---- Query API -------------------------------------------------------
      # v0.13: every facet lookup takes an optional `path:` — the ordered context
      # keys root → self (from Context#path_keys). Resolution walks the path
      # DESCENDANT-FIRST (a child's declaration wins), falling through to the
      # root registries. `path: nil` ⇒ root only — byte-identical to v0.12.

      # The capability tier assigned to a facet. Falls back to the ladder head
      # (or the embedding alias as a last resort) so an unmapped facet still runs.
      def tier_for(facet, path: nil)
        facet = facet.to_s
        Array(path).reverse_each do |key|
          tier = @context_facets.dig(key.to_s, :assignments, facet)
          return tier if tier
        end
        @assignments.fetch(facet) { @ladder_tiers.first || @embedding_alias }
      end

      # The output contract for a facet: a `{ term => description }` hash of the
      # terms the model may assert, or nil when the facet is unconstrained
      # (declared via #assign or not at all). nil ⇒ open terms (v0.2 behavior).
      def terms_for(facet, path: nil)
        facet = facet.to_s
        Array(path).reverse_each do |key|
          lists = @context_facets.dig(key.to_s, :term_lists)
          return lists[facet] if lists&.key?(facet)
        end
        @term_lists[facet]
      end

      # The allowed terms for a facet as a `[String]`, or nil when the facet
      # is unconstrained. nil (not []) signals "no contract" so callers can branch
      # on presence without confusing it with an empty allow-list.
      def allowed_terms(facet, path: nil)
        contract = terms_for(facet, path: path)
        return nil if contract.nil?
        contract.keys
      end

      # v0.74: the scope notes for a facet — `{key => {"not" => [...],
      # "applies_only_when" => "..."}}` — or nil when none declared. Resolves
      # descendant-first exactly like terms_for (declaration location = tending
      # scope; the deepest declaration wins).
      def scope_notes_for(facet, path: nil)
        facet = facet.to_s
        Array(path).reverse_each do |key|
          notes = @context_facets.dig(key.to_s, :scope_notes)
          return notes[facet] if notes&.key?(facet)
        end
        @scope_note_map[facet]
      end

      # :one, :several, or nil for a key without a mark. The deepest line on the path
      # that NAMES the key wins; only then does a default on the path count.
      def holding_for(key, path: nil)
        return nil if @key_holdings.empty?

        lines = holding_lines(path)
        lines.filter_map { |line| line[:keys][key.to_s] }.first || lines.filter_map { |line| line[:default] }.first
      end

      # Every key that holds several along the path.
      def several_keys(path: nil)
        holding_lines(path).flat_map { |line| line[:keys].keys }.uniq.select { |key| holding_for(key, path: path) == :several }
      end

      # Does the key hold several anywhere? For readers that look across contexts.
      def several_somewhere?(key) = @key_holdings.each_value.any? { |line| line[:keys][key.to_s] == :several }

      # The required terms for a facet as a `[String]`, or nil when the facet
      # declares none. nil (not []) signals "no required terms" so callers branch on
      # presence. Always a subset of allowed_terms(facet).
      def required_terms(facet, path: nil)
        facet = facet.to_s
        Array(path).reverse_each do |key|
          req = @context_facets.dig(key.to_s, :required)
          return req[facet] if req&.key?(facet)
        end
        @required_term_map[facet]
      end

      # The EFFECTIVE facet set along a context path: an ordered
      # `{facet_name => declaring_context_key}` ("root" for root declarations;
      # the deepest declaration wins). With no path: the root facets — v0.12's
      # `assignments.keys` view.
      def facets_for(path = nil)
        out = {}
        @assignments.each_key { |f| out[f] = "root" }
        Array(path).each do |key|
          (@context_facets.dig(key.to_s, :assignments) || {}).each_key { |f| out[f] = key.to_s }
        end
        out
      end

      # The facets a context DECLARES ITSELF (rule 2: declaration location =
      # tending scope — `tend_context` runs exactly these). nil/"root" ⇒ the
      # root-declared facets.
      def facets_declared_in(context_key)
        return @assignments.keys if context_key.nil? || context_key.to_s == "root"
        (@context_facets.dig(context_key.to_s, :assignments) || {}).keys
      end

      # v0.48: the context keys this policy declares facets in. Lets
      # introspection (Deployment.profile) enumerate the FULL facet set —
      # root-declared plus every context block — not just the root facets.
      def declared_context_keys
        @context_facets.keys
      end

      # v0.25: is the facet schedulable (not declared `scheduled: false`) in
      # the given declaration scope?
      def scheduled?(facet, context_key = nil)
        set =
          if context_key.nil? || context_key.to_s == "root"
            @unscheduled_root
          else
            @context_facets.dig(context_key.to_s, :unscheduled) || Set.new
          end
        !set.include?(facet.to_s)
      end

      # v0.25: what the heartbeat planner enumerates — declared facets MINUS
      # the unscheduled ones. `facets_declared_in` keeps the full set (manual
      # tend_context still reaches unscheduled facets deliberately).
      def schedulable_facets_declared_in(context_key)
        facets_declared_in(context_key).select { |f| scheduled?(f, context_key) }
      end

      # Tiers at/after `tier` in ladder order (the remaining climb). If `tier`
      # is not on the ladder, returns just [tier] (nowhere to climb).
      def ladder_from(tier)
        tier = tier.to_s
        idx = @ladder_tiers.index(tier)
        return [ tier ] if idx.nil?
        @ladder_tiers[idx..] || [ tier ]
      end

      # Should this visit escalate? True when confidence is below threshold OR the
      # model's recorded output asked to escalate. A custom escalate_when callable,
      # if set, replaces the confidence test but still composes with the flag.
      def escalate?(visit)
        return false if visit.nil?
        confidence_trips =
          if @escalate_when
            !!@escalate_when.call(visit)
          else
            visit.confidence.to_f < @escalation_threshold
          end
        confidence_trips || visit_escalate_flag?(visit)
      end

      # Is `tier` permitted to mint verified claims? (at/above the verify floor)
      def may_verify?(tier)
        floor = effective_verify_floor
        return true if floor.nil?
        tier = tier.to_s
        floor_idx = @ladder_tiers.index(floor)
        tier_idx  = @ladder_tiers.index(tier)
        # If either tier is off-ladder, fall back to exact-match permission.
        return tier == floor if floor_idx.nil? || tier_idx.nil?
        tier_idx >= floor_idx
      end

      # The escalation ladder a record/facet may actually traverse, after applying
      # constraints: on-prem-only records are clamped to the on-prem tiers (order
      # preserved). Always returns at least the assigned tier when allowed.
      def allowed_tiers(tendable, facet, path: nil)
        base = ladder_from(tier_for(facet, path: path))

        if on_prem_only?(tendable)
          allowed = base & @on_prem_tier_list
          return allowed unless allowed.empty?
          # Record demands on-prem but none of its ladder is on-prem: restrict to
          # the intersection of the whole on-prem set with the ladder; if still
          # empty, return [] (nothing may legally run rather than route off-prem).
          return @ladder_tiers & @on_prem_tier_list
        end

        base
      end

      # Largest input (in tokens) a tier may receive, or nil if uncapped.
      def context_cap_for(tier)
        @context_caps[tier.to_s]
      end

      # True when ANY tier declares a cap. The Visitor's routing fast path: with
      # nothing declared it never weighs the record at all (a host's
      # to_enliterator_text can be expensive to build), so an uncapped policy is
      # byte-identical to the pre-wiring behavior.
      def context_caps_declared? = @context_caps.any?

      # Rough token estimate for routing: ~4 characters per token, the standard
      # English/code approximation. Deliberately an ESTIMATE — routing only needs
      # to know whether an input is plainly too large for a tier, and a real
      # tokenizer would bind the engine to one model family's vocabulary.
      CHARS_PER_TOKEN = 4

      def estimated_tokens(text)
        (text.to_s.length / CHARS_PER_TOKEN.to_f).ceil
      end

      # Does this tier's context window admit `text`? An uncapped tier always
      # fits — a cap is a declaration, never an inferred default.
      def tier_fits?(tier, text)
        cap = context_cap_for(tier)
        cap.nil? || estimated_tokens(text) <= cap
      end

      # The subset of `tiers` whose windows admit `text`, in the order given.
      # Rejection (not drop-while): a mid-ladder tier too small for this record
      # is an escalation step that would be spent and wasted.
      def tiers_fitting(tiers, text)
        Array(tiers).select { |t| tier_fits?(t, text) }
      end

      # Fail fast at boot: every tier this policy names must exist in the gateway's
      # advertised aliases (from GET /v1/models). Raises ConfigurationError listing
      # the unknown tiers.
      def validate!(available_aliases)
        available = Array(available_aliases).map(&:to_s).to_set
        named = referenced_tiers
        unknown = named.reject { |t| available.include?(t) }
        unless unknown.empty?
          raise Enliterator::ConfigurationError,
                "Staffing policy references unknown LiteLLM aliases: " \
                "#{unknown.sort.join(', ')}. Available: #{available.to_a.sort.join(', ')}."
        end
        self
      end

      # Every tier this policy names (assignments — root AND context blocks —
      # ladder, embedding, on-prem, verify floor, context caps) — deduped, for
      # validation and introspection.
      def referenced_tiers
        tiers = []
        tiers.concat(@assignments.values)
        @context_facets.each_value { |b| tiers.concat(b[:assignments].values) }
        tiers.concat(@ladder_tiers)
        tiers << @embedding_alias if @embedding_alias
        tiers.concat(@on_prem_tier_list)
        tiers << effective_verify_floor if effective_verify_floor
        tiers.concat(@context_caps.keys)
        tiers.compact.uniq
      end

      # A safe default policy: all facets route to the single available alias,
      # the ladder is just that tier, and that tier may verify. Lets the engine
      # run when the host configures no staffing at all.
      def self.default(default_tier = "cheap")
        tier = default_tier.to_s
        new do
          ladder [ tier ]
          embedding_tier tier
          verify_floor tier
        end
      end

      private

      # The keys_hold lines on a path, deepest first, the root's last.
      def holding_lines(path) = [ *Array(path).map(&:to_s).reverse, nil ].filter_map { |key| @key_holdings[key] }

      # Where DSL writes land: the current `context` block's registries, or the
      # flat root registries outside any block (the v0.12 shape, untouched).
      def bucket
        if @current_context_key
          @context_facets[@current_context_key] ||=
            { assignments: {}, term_lists: {}, required: {}, unscheduled: Set.new,
              scope_notes: {} }
        else
          { assignments: @assignments, term_lists: @term_lists,
            required: @required_term_map, unscheduled: @unscheduled_root,
            scope_notes: @scope_note_map }
        end
      end

      # Defaults to the top configured tier (last on the ladder) when unset, so a
      # single-tier policy can mint verified claims.
      def effective_verify_floor
        @verify_floor || @ladder_tiers.last
      end

      def on_prem_only?(tendable)
        tendable.respond_to?(:enliterator_on_prem_only?) &&
          !!tendable.enliterator_on_prem_only?
      end

      # The model may flag a need to escalate in its structured output. The Visitor
      # records the parsed payload on the Visit; read the flag defensively from the
      # common locations without assuming a specific column.
      def visit_escalate_flag?(visit)
        if visit.respond_to?(:escalate) && !visit.respond_to?(:escalations)
          # A literal #escalate attribute (only if it isn't the association reader).
          return true if truthy?(visit.escalate)
        end
        payload = visit.respond_to?(:raw_response) ? visit.raw_response : nil
        parsed  = visit.respond_to?(:parsed) ? visit.parsed : nil
        [ payload, parsed ].compact.any? { |h| flag_in?(h) }
      end

      def flag_in?(hash)
        return false unless hash.respond_to?(:[])
        truthy?(hash["escalate"]) || truthy?(hash[:escalate]) ||
          truthy?(hash["needs_review"]) || truthy?(hash[:needs_review])
      end

      def truthy?(value)
        value == true || value == "true" || value == 1 || value == "1"
      end
    end
  end
end
