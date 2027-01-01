require "enliterator/version"
require "enliterator/topology"
require "enliterator/engine"

# Enliterator — confer literacy on data.
#
# Mount the engine, `include Enliterator::Tendable` on any host model, and that
# record gains embeddings, a provenance-tracked claim store, quality measures, and
# a tending loop where each visit reads the record's accumulated history plus its
# corpus neighbors and reconciles its understanding. Understanding compounds.
#
# Configure once (host initializer):
#
#   Enliterator.configure do |c|
#     c.llm_adapter      = Enliterator::Adapters::LLM::Bedrock.new(model_id: "...")
#     c.embedder_adapter = Enliterator::Adapters::Embedder::OpenAI.new
#     c.default_embedding_dimensions = 1536
#     c.tend_batch_size  = 50
#   end
module Enliterator
  # Raised when an adapter is invoked but the host has not configured/bundled it.
  class ConfigurationError < StandardError; end

  # No model the staffing allows may read this record on this facet. Its message holds
  # a class, an id, a facet and sizes, nothing of the record's content.
  class NoReader < ConfigurationError
    def for_log = message
  end

  # A vocabulary decision was asked of a deployment that takes no curation (see `curation_writes?`).
  class CurationRefused < StandardError
    def for_log = message   # names the deployment, nothing of a record
  end

  class Configuration
    # Adapters (see app/services/enliterator/adapters). When nil, the corresponding
    # Null adapter is used — safe for tests, inert in production (raises on real calls).
    attr_accessor :llm_adapter, :embedder_adapter

    # Vector width for the embeddings table / neighbor index.
    attr_accessor :default_embedding_dimensions

    # How many least-recently-tended records the scheduled walk enqueues per run.
    attr_accessor :tend_batch_size

    # Named tending lanes a record is visited along (each its own prompt/cadence).
    attr_accessor :tending_facets

    # Re-tend a record whose newest visit is older than this (confidence/staleness decay).
    attr_accessor :stale_after

    # ActiveJob queue used by TendingVisitJob.
    attr_accessor :queue_name

    # ---- v0.2 Staffing & Routing -----------------------------------------

    # LiteLLM gateway (OpenAI-compatible) the tier adapters target. The engine
    # names intent (a tier alias) and tags the call; it NEVER names a provider.
    attr_accessor :gateway_base_url

    # LiteLLM project key. From ENV — never committed. nil leaves Gateway tiers
    # unconfigured, in which case Enliterator.llm(tier:) falls back to the v0.1 path.
    attr_accessor :gateway_api_key

    # An Enliterator::Staffing::Policy (the org chart). nil → a safe default
    # policy (all facets → first available tier) is used at call time.
    attr_accessor :staffing

    # Confidence below which a visit escalates. Mirrors the Policy default; exposed
    # here so a host can tune escalation without rebuilding the whole policy block.
    attr_accessor :escalation_threshold

    # ---- v0.3 Governed Suggestion Loop -----------------------------------

    # A callable (default nil) invoked with each newly-created Enliterator::Suggestion
    # when the model proposes a claim key outside a facet's contract. The hook lets a
    # host forward proposals to a shared vocabulary tracker (KN, a review queue, etc.).
    # nil ⇒ suggestions are persisted locally only (no forwarding) — the default path.
    attr_accessor :suggestion_sink

    # ---- v0.6 Conversation -----------------------------------------------

    # The capability tier (LiteLLM alias) the conversation UI uses for free-form
    # answers. nil ⇒ resolve at call time to the staffing ladder's top tier, else
    # "quality" — conversation wants capability. A host can pin it explicitly.
    attr_accessor :conversation_tier

    # ---- v0.8 Considerer (the vocabulary tends itself) -------------------

    # Tier the considerer agent reasons with (nil ⇒ ladder top, else "quality").
    attr_accessor :considerer_tier
    # Autonomy: :auto_safe (auto-apply maps/rejects, hold approves for ratification)
    # or :recommend_only (hold everything as a recommendation).
    attr_accessor :considerer_autonomy
    # Min confidence for the considerer to AUTO-APPLY a map/reject (else held).
    attr_accessor :considerer_min_confidence
    # Max terms per decide() call. Default 25 keeps each call well under the
    # 180s gateway_timeout even at scale (was: one call over the whole field).
    attr_accessor :considerer_batch_size

    # ---- v0.9 Convergence -------------------------------------------------

    # When true (default), an APPROVED proposed key joins the effective contract
    # (Enliterator::Vocabulary.for) the model sees — so it's emitted as a claim and
    # stops being re-proposed. Set false to keep the contract code-only (approvals
    # stay advisory, surfaced as a diff to codify by hand).
    attr_accessor :apply_approved_keys

    # ---- v0.15 Heartbeat (event-driven tending) ---------------------------

    # The per-cycle token budget (Visit.tokens.total summed). Sync mode enforces
    # this on ACTUALS — the cycle cannot exceed its appropriation. Tier-blind:
    # a free on-prem token counts the same as a paid one (dollars stay derivable
    # from the ledger's by_tier + Spend's price_map).
    attr_accessor :heartbeat_budget_tokens

    # v0.90.2: optional callable, told when the gateway refuses a call because the
    # key's budget is spent, and again at each refused probe (every 6 hours), so that
    # a lost alert is retried (see Enliterator::GatewayBudget). Receives a message
    # String. The host decides where it goes (Slack, a ticket, a log line). nil = log only.
    attr_accessor :on_gateway_blocked

    # Optional callable, told once when calls succeed again after such a refusal. A
    # host that keeps one alert per condition closes it here, or notes that it can be
    # closed: if it stays open, the next time may reach nobody. nil = log only.
    attr_accessor :on_gateway_recovered

    # The fraction of the budget reserved for CHANGE-TRIGGERED re-tends
    # (source-change → neighborhood → vocabulary, in that order). Unused change
    # budget spills to the frontier; the stale sweep gets only what's left.
    attr_accessor :heartbeat_change_share

    # How many tokens the sweep (rereading records older than stale_after, changed
    # or not) may use in one calendar month, UTC. nil (default) = no limit beyond
    # the cycle's budget; 0 = no sweep. New and changed text is never held back by
    # it. When it is used up the plan says so, and the readings wait for the next
    # month. A cycle stops at it on the tokens really used; readings in the job queue
    # count by estimate until they have run (see the README for what can go over).
    attr_accessor :heartbeat_sweep_monthly_tokens

    # How many context-mates must have been tended since a record's last visit
    # in a lane before the neighborhood trigger fires (v0.14's measured signal).
    attr_accessor :heartbeat_neighbor_threshold

    # Optional host override for the source-change test: a callable
    # `(record, last_started_at) -> bool`, or (v0.59) a facet-aware
    # `(record, facet, last_started_at) -> bool` — arity decides which the planner
    # calls, so a legacy 2-arg callable keeps working. Pass the facet form to signal
    # change PER FACET (an edit touching only the body need not re-tend the metadata
    # facet). nil ⇒ the default comparison `record.updated_at > last_started_at` —
    # approximate (touch chains, host backfills also move updated_at); hosts with a
    # real content timestamp or digest should point this at it. This matters more
    # under `rederive_on_source_change`: a spurious signal now costs a full
    # re-derivation, not a cheap NOOP — key the test on genuine content change.
    attr_accessor :heartbeat_source_changed

    # ---- v-next: directed pulse (a definable, targeted heartbeat) ----------

    # Optional callable mapping a human target token to a host record, so a
    # pulse can name records in the host's own vocabulary (a Chapter slug, a
    # DocMetum id): ->(token) { Chapter.find_by(slug: token) }. nil ⇒ explicit
    # targets must be canonical "Type/id" form. The host owns its identifier
    # space; the engine never guesses it.
    attr_accessor :pulse_resolver

    # Optional callable that re-derives a touched context's syntheses at the end
    # of a pulse: ->(context:, heartbeat:) { ... }. Syntheses (thesis/arc/
    # structure) are declared-but-unscheduled facets produced by deliberate
    # reading invocation, NOT pacemaker Items — so only the host knows how to
    # re-derive them. Called once per touched context on a pulse; nil ⇒ skipped
    # (byte-identical). The return value is folded into the ledger row's
    # `considerer` jsonb under "pulse_synthesis".
    attr_accessor :pulse_synthesis

    # ---- v0.17 Condition (the collection shelf-reads itself) ---------------

    # Wall-clock budget (ms) for the per-cycle survey phase: probes are
    # column-reads, so the bound is time, not tokens.
    attr_accessor :heartbeat_survey_budget_ms

    # When the survey asserts the locked `source_status` claim: :untendable
    # (default — only records the engine cannot read get a catalog note) or
    # :all (degraded records too — the dead-link-with-surrogate note enters
    # literacy_state/Chat, at a prompt-token cost on every future visit).
    attr_accessor :condition_claim_scope

    # ---- v0.18 Audit (accuracy, measured) ----------------------------------

    # Claims examined per heartbeat cycle. DEFAULT 0 = OFF: setting it non-zero
    # IS the adoption act (quality-tier spend must never start on a gem
    # upgrade). Count-bounded; audit spend is outside the tending token budget.
    attr_accessor :heartbeat_audit_sample

    # Tier the examiner reasons with (nil ⇒ ladder top, else "quality").
    attr_accessor :audit_tier

    # Ceiling on the source text handed to the examiner. Generous by design:
    # the tend read the FULL text, and a snippet-bound examiner yields false
    # "unsupported" for deep-grounded claims. Truncation is stamped on the row.
    attr_accessor :audit_source_chars

    # v0.87: when set, the examiner must quote the source passage that decides
    # its verdict; the engine checks the quote against the source and records
    # it on the Audit (evidence / evidence_found / evidence_basis). nil (default)
    # ⇒ the pre-v0.87 prompt and schema, byte-identical. Turning it on changes
    # the instrument: rates before and after are not one series.
    attr_accessor :audit_evidence

    # v0.88: how many already-audited claims each heartbeat re-examines to
    # measure the examiner's agreement with itself (AuditRepeat). 0 (default)
    # ⇒ no repeats, byte-identical.
    attr_accessor :audit_repeat_sample

    # ---- v0.89 Where curation happens ----------------------------------------

    # false ⇒ this deployment is NOT where curation happens (an import target:
    # its enliteration is replaced wholesale by the next import). Review
    # verdicts, vocabulary decisions, suggestion verdicts and the MCP
    # propose_term / flag_claim tools refuse; their controls are hidden. nil
    # (default) or true ⇒ curation allowed, byte-identical.
    attr_accessor :curation_writes

    # Optional: where curation DOES happen (a URL or a short label), named in
    # the refusal and the read-only banner.
    attr_accessor :curation_home

    # v0.90: this deployment's name in exported archives (`exported_from`), so
    # a copy can say what it is a copy of. Default: "<HostApp>:<Rails.env>".
    attr_accessor :deployment_label

    # ---- v0.21 The Atlas ---------------------------------------------------

    # Node ceiling for the atlas graph. Over it, the most-connected nodes are
    # kept and the meta says so (an honest cap, never a silent one).
    attr_accessor :atlas_node_cap

    # v0.86: which edge indexes (Atlas.edges_for, v0.85) to rebuild when a
    # heartbeat cycle or an import finishes, so the next reader doesn't pay the
    # cold build (~10 s on HSDL). Context keys, "root" for the whole
    # collection, or :all (root + every context). nil (default) ⇒ no warm step
    # — the cycle trace and import are byte-identical.
    attr_accessor :atlas_warm_contexts

    # ---- v0.23 Bounded gateway calls ----------------------------------------

    # Per-request timeout (seconds) and retry count for the gateway + embedder
    # clients. The openai gem's defaults (600s × retries) let one wedged call
    # stall a heartbeat phase for tens of minutes with no sign of life; a
    # bounded call becomes a COUNTED failure instead of a hung cycle.
    attr_accessor :gateway_timeout, :gateway_max_retries

    # v0.57.1: optional explicit max_tokens on the forced-tool tend call. nil
    # (default) sends NO max_tokens — the request is byte-identical to before.
    # Setting it makes a REAL truncation (finish_reason=length) distinguishable
    # from the provider-serialization quirk, at a generous ceiling of the
    # host's choosing.
    attr_accessor :gateway_max_tokens

    # v0.68.1: resolve tier aliases to the backend actually standing behind them.
    #
    # v0.68 read the resolved model from the chat response body. LiteLLM ECHOES
    # the requested alias there ("enliterator-draft" in, "enliterator-draft" out),
    # so the fallback fired on every call and the provenance kept recording the
    # alias — the exact gap v0.68 existed to close. The mapping lives instead at
    # GET {gateway_base_url}/model/info.
    #
    # nil/false (default) ⇒ no lookup, no network, provenance behaves exactly as
    # v0.68. Setting it makes the engine consult (and cache) the deployment map.
    attr_accessor :resolve_model_backends

    # v0.72: optional visibility partition for the census — a callable
    # (record) → boolean, true when the record surfaces publicly (e.g. in the
    # host's catalog). When set, `enliterator:census` reports rates split
    # visible/withheld beside the pooled number; the split is where population
    # structure hides (measured on HSDL: .708 visible vs .591 withheld under a
    # .695 pooled average). nil (default) ⇒ no partition, pooled + per-key only.
    attr_accessor :census_visibility

    # ---- v0.28 Agentic Reference Desk ------------------------------------

    # Gate for the agentic federation. nil/false ⇒ /enliterator/chat is the
    # byte-identical single-shot RAG. true ⇒ the controller drives Chat::Loop,
    # routing through the Chat::Agent registry.
    attr_accessor :chat_federation

    # v0.35 Stage C. nil/false ⇒ no follow-up directive is injected and no
    # :followups event is emitted (byte-identical to v0.34). true ⇒ the Loop asks
    # the model for an inline %%FOLLOWUPS%% block, parses it, emits :followups, and
    # logs the outcome. Nests under chat_federation (the Loop only runs when that is on).
    attr_accessor :chat_followups

    # v0.36: the engine-owned reference REGISTER (the desk's voice). nil/false ⇒
    # not injected (byte-identical to v0.35). true ⇒ the built-in
    # Enliterator::Chat::Register::DEFAULT (institution-formal LIS voice) is
    # prepended to every answering desk's system prompt. A String ⇒ that custom
    # register text instead. Nests under chat_federation (only the Loop applies it).
    attr_accessor :chat_register

    # v0.37: gates the /enliterator/desks persona-editing surface. nil/false ⇒
    # the controller 404s (and no nav link). A write surface that changes desk
    # behavior, so opt-in. The persona STORE resolution is always live (inert when
    # empty); this gates only the editing UI.
    attr_accessor :chat_persona_editing

    # v0.37: optional auth-agnostic editor-identity seam. nil ⇒ editors recorded as
    # nil (dev). A callable ->(request) { "identity" } lets a host behind auth record
    # who edited a persona without the engine imposing an auth model.
    attr_accessor :chat_editor

    # v0.39: gates chat retention. nil/false ⇒ no capture, replay/browse 404, no
    # nav link (byte-identical to v0.38, stateless desk). true ⇒ federation turns
    # persist (the dev/demo backend) and can be re-streamed.
    attr_accessor :chat_retention

    # v0.44: gates the structured :sources event. nil/false ⇒ the loop emits no
    # :sources (byte-identical — existing consumers ignore an unknown event
    # anyway). true ⇒ after each record-bearing tool call, the loop emits the
    # consulted records as {type, id, label} so a federated host (the Slack desk)
    # can resolve catalog links and deliver files. The rendered widget HTML hides
    # the ids; this event carries them. Host-agnostic — never a URL. Nests under
    # chat_federation (only the Loop runs when that is on).
    attr_accessor :chat_sources

    # v0.79: attribution discipline at the desk. nil/false ⇒ byte-identical (no
    # directive, tool payloads and descriptions unchanged). true ⇒ (1) the Loop
    # appends Chat::Attribution::DIRECTIVE after the persona: claim values are the
    # catalog's description, not the author's words; only a verbatim source passage
    # may be quoted; no added nuance; accuracy figures only when reliability is asked
    # about; (2) claim cards carry `nature:` (catalog_claim / charter / curator_assertion
    # / host_assertion); (3) `quote` returns `catalog_claim` + `source_passage` +
    # `verbatim:` so the two texts cannot blend; (4) the `accuracy` tool stops telling
    # the agent to "say them out loud"; (5) `collection_overview` omits its accuracy
    # rows (one `accuracy` call away). Found by the 2026-09-21 desk A/B: the desk
    # restated verified claims as the author's words and fabricated 2.5x more than a
    # raw-search agent on the same model.
    attr_accessor :chat_attribution

    # ---- Stage 1: read-time warrant accrual ------------------------------

    # Gate for stage 1 of two-stage authority control. nil/false ⇒ readers see only the ESTABLISHED vocabulary
    # (byte-identical to today). true ⇒ each tend on a contracted facet also threads
    # the CANDIDATE vocabulary (live `Suggestion.gaps` for the facet/context) into
    # the prompt, so readers AFFIRM an existing candidate instead of coining a
    # synonym — turning pressure into true literary warrant. Reader-side only; the
    # considerer (stage 2) is unchanged.
    attr_accessor :read_time_warrant

    # ---- v0.45 Name authority control ------------------------------------

    # The claim keys whose VALUES are person names subject to authority control
    # (advisor, authored_by, …). Default [] ⇒ the reconciler is a no-op and the
    # read-time resolver finds nothing ⇒ byte-identical. A host opts in by naming
    # its name-bearing keys; the Catalog/Atlas then resolve those values to their
    # canonical (preferred) form via NameAuthority.
    attr_accessor :name_authority_keys

    # ---- v0.46 Lacunae (record-level known-unknowns) ---------------------

    # When true, tending records an expected-but-absent REQUIRED term as a
    # first-class Lacuna (open → refresh → close) instead of writing a contentless
    # empty claim — the engine enumerates its own gaps. nil/false ⇒ the visitor's
    # lacuna block never runs, no empty-required claim is dropped, the adapter
    # schema/prompt are unchanged ⇒ byte-identical. A host opts in per collection.
    attr_accessor :record_lacunae

    # ---- v0.59 Re-derive on source change --------------------------------

    # When true, a heartbeat re-tend triggered by a SOURCE CHANGE (Visit.reason
    # "source_change") threads `source_changed: true` into the tend prompt, SWAPPING
    # the "Understanding must COMPOUND / don't discard prior understanding" clause for
    # a RE-DERIVE instruction: a prior claim is a hypothesis to VERIFY against the
    # CURRENT text, not to inherit. Fixes the "fresh-but-wrong" case (a source-change
    # visit reproducing a prior inference the edited text no longer supports). nil/false
    # ⇒ the kwarg is never threaded and every prompt is byte-identical. Only the
    # staffing/heartbeat path re-derives (the injected-llm back-compat path is untouched).
    #
    # COST NOTE for adopters: re-derivation costs MORE than NOOP-inheritance, so a
    # SPURIOUS source-change signal is now more expensive — key the signal on genuine
    # content change (e.g. a body-digest / last_body_change_at), not any `updated_at`
    # bump, before enabling. See `heartbeat_source_changed` for the per-lane override.
    attr_accessor :rederive_on_source_change

    # ---- v0.60 Warrant (split reconcile-status from audit-status) ---------

    # When true, a model self-confident claim is minted `asserted` (a reconcile
    # status meaning "a capable tier asserted this") instead of `verified` — which
    # is reserved for a HUMAN standing behind the claim (curator seed / correction).
    # And every claim exposes a derived `warrant` — its honest epistemic state:
    # asserted / examiner_supported / contradicted / human_verified / draft — combining
    # reconcile-status with the latest audit verdict (Audit.effective_verdict_pairs) and
    # human authorship. `to_state` and the agent/record surfaces surface it. nil/false ⇒
    # the model still mints `verified`, `warrant` is never surfaced, `to_state` is
    # unchanged ⇒ byte-identical. Fixes "verified overstates warrant" (verified was a
    # confidence gate, never an audit). Staleness stays a SEPARATE axis (host display /
    # v0.59 re-derive) — warrant does not duplicate it.
    attr_accessor :audit_warrant

    # ---- First-impression diagnostic (v0.58) -----------------------------
    #
    # Knobs read ONLY by the `enliterator:first_impression` rake/service, which
    # measures how much a record's enliteration adds to a machine reader's first
    # impression over the bare surrogate. nil ⇒ defaults (the staffing ladder's
    # strong tier for generation/judging; no fulltext arm). Nothing here touches a
    # tending path — leaving them unset is byte-identical.
    attr_accessor :first_impression_generate_tier
    attr_accessor :first_impression_judge_tier
    # A callable `->(record){ String }` supplying a FULLER source for the optional
    # `fulltext` arm (e.g. HSDL passes truncated docling). nil ⇒ 3-arm diagnostic
    # (many hosts' surrogate already IS the full text).
    attr_accessor :first_impression_full_text

    # ---- Composite work: synthesized tendables ---------------------------

    # Host tendable TYPE names (e.g. %w[Manuscript]) that are SYNTHESIZED —
    # tended only by deliberate invocation (a rake), and masked out of the
    # pacemaker's scheduling + the type-census rollups, while remaining real
    # tendables (tendable_type? stays true → drill-down still works). A
    # LOAD-INDEPENDENT config name list (set at boot from the initializer),
    # congruent with the DB-backed Visit.host_tendable_types — so the mask is
    # reliable even in a cold process (a class-body hook would be autoload-
    # dependent and reintroduce the v0.25 re-entry race). Default [] ⇒ every
    # mask is a no-op ⇒ byte-identical.
    attr_accessor :synthesized_tendables

    # ---- The charter: the collection's told identity (v0.57) -------------

    # The TYPE NAME (string) of the host's ONE-ROW collection record — the
    # tendable that carries the collection's CHARTER (proper noun, one-line
    # identity, purpose, audience) as human-attributed claims. Default nil ⇒
    # no charter surfaces anywhere ⇒ byte-identical. Setting it IMPLIES the
    # synthesized mask (synthesized_tendable_names folds it in): a collection
    # tendable is BY DEFINITION synthesized — unlike a topology whole, where
    # whole-and-not-synthesized is a legal state and Sync only warns.
    # Implication where the combination is illegal, warning where it's legal.
    attr_accessor :collection_tendable

    # ---- Topology: the collection's declared part-whole structure --------

    # An Enliterator::Topology (lib/enliterator/topology.rb) declaring the host
    # grouping that composes records into wholes (a book of chapters). From it the
    # engine derives one Context per whole (Topology::Sync — the read-surface
    # scopes) and the grouping-direct tend-time neighbor scope (below). Default
    # nil ⇒ the corpus topology ⇒ byte-identical. Orthogonal to
    # synthesized_tendables (neither implies the other).
    attr_accessor :topology

    # The collection's DEFAULT READING SCOPE — which rung of the part-whole ladder
    # is the default cross-record reading neighborhood at tend time. This is the
    # charter's operational knob ("The Shape of a Collection" §6: an archive of
    # sovereign works reads whole-scoped; a subject library reads collection-wide);
    # until charter onboarding owns it, this config accessor is its interim home.
    #   nil    = collection-wide (today's behavior; byte-identical)
    #   :whole = a member record's tend-time neighbor pool restricts to its own
    #            whole's members, resolved GROUPING-DIRECT (the host FK — never
    #            the derived membership, which could lag or be unseeded)
    # Coherence rule (§6): :whole requires a topology that declares wholes — read
    # through Enliterator.reading_scope, which raises ConfigurationError otherwise.
    attr_accessor :default_reading_scope

    # ---- v0.30 Actionable error reporting --------------------------------

    # 3-state switch for surfacing ACTIONABLE error detail (exception
    # class/message, where, a remediation hint) to the chat frontend:
    #   nil   = auto (on in dev — see error_detail_auto)
    #   true  = force on
    #   false = force off
    # Read through error_detail?, never directly. The auto predicate is
    # host-overridable via error_detail_auto= (below) for a host that keeps its
    # error policy strictly env-free.
    attr_accessor :error_detail

    # Off by default: an error reaches the log by class and place only. A host that has to find a cause no row keeps
    # turns this on for a while; from then on messages are logged as they are, with whatever they quote. It is
    # separate from error_detail on purpose: showing a reader why their question failed must not write it down.
    attr_accessor :log_error_messages

    # Optional host override for the auto predicate (a callable returning truthy
    # when detail should show). nil ⇒ the default env guard (Rails.env.development?).
    attr_writer :error_detail_auto

    # ---- v0.5 Silent-failure hardening -----------------------------------

    # When false (the default), a real tend that resolves to the inert Null LLM
    # adapter on the STAFFING path RAISES instead of writing a phantom "succeeded"
    # Visit with zero claims. This is the difference between a misconfiguration
    # failing LOUDLY and silently no-op-succeeding (the engine's own docstring
    # already promises Null "raises on real calls"). Tests that legitimately run
    # the Null adapter set this true (the engine's spec suite opts in suite-wide).
    attr_accessor :allow_null_llm

    attr_writer :logger

    def initialize
      @llm_adapter = nil
      @embedder_adapter = nil
      @default_embedding_dimensions = 1536
      @tend_batch_size = 50
      @tending_facets = [ :summary ]
      @stale_after = 90.days
      @queue_name = :enliterator
      @gateway_base_url = "https://llm.example.com/v1"
      @gateway_api_key = nil
      @staffing = nil
      @escalation_threshold = 0.6
      @suggestion_sink = nil
      @chat_federation = nil
      @chat_followups = nil
      @chat_register = nil
      @chat_persona_editing = nil
      @chat_editor = nil
      @chat_retention = nil
      @chat_sources = nil
      @chat_attribution = nil
      @error_detail = nil
      @log_error_messages = false
      @allow_null_llm = false
      @conversation_tier = nil
      @considerer_tier = nil
      @considerer_autonomy = :auto_safe
      @considerer_min_confidence = 0.75
      @considerer_batch_size = 25
      @apply_approved_keys = true
      @read_time_warrant = nil
      @name_authority_keys = []
      @record_lacunae = nil
      @rederive_on_source_change = nil
      @audit_warrant = nil
      @first_impression_generate_tier = nil
      @first_impression_judge_tier = nil
      @first_impression_full_text = nil
      @synthesized_tendables = []
      @collection_tendable = nil
      @topology = nil
      @default_reading_scope = nil
      @heartbeat_budget_tokens = 200_000
      @heartbeat_change_share = 0.2
      @heartbeat_sweep_monthly_tokens = nil
      @heartbeat_neighbor_threshold = 3
      @heartbeat_source_changed = nil
      @pulse_resolver = nil
      @pulse_synthesis = nil
      @heartbeat_survey_budget_ms = 10_000
      @condition_claim_scope = :untendable
      @heartbeat_audit_sample = 0
      @audit_tier = nil
      @audit_source_chars = 24_000
      @audit_repeat_sample = 0
      @atlas_node_cap = 1_500
      @gateway_timeout = 180
      @gateway_max_retries = 1
      @gateway_max_tokens = nil
      @resolve_model_backends = nil
      @census_visibility = nil
    end

    def logger
      @logger || (defined?(Rails) && Rails.respond_to?(:logger) ? Rails.logger : nil)
    end

    # Whether to surface ACTIONABLE error detail (exception class/message, where, a
    # remediation hint) to the chat frontend. 3-state: nil = auto (on in dev), true =
    # force on, false = force off. The auto predicate is host-overridable via
    # error_detail_auto= so a strictly env-policy-free host can replace it.
    def error_detail?
      return !!@error_detail unless @error_detail.nil?
      !!error_detail_auto.call
    end

    def error_detail_auto
      @error_detail_auto || -> { defined?(Rails) && Rails.respond_to?(:env) && Rails.env.development? }
    end
  end

  class << self
    def configuration
      @configuration ||= Configuration.new
    end

    def configure
      yield(configuration)
      configuration
    end

    def reset_configuration!
      @configuration = Configuration.new
      @gateway_adapters = nil
    end

    # The active LLM adapter.
    #
    # v0.1 path (no tier requested): the configured llm_adapter, or a Null adapter
    # that no-ops in tests and raises in prod. PRESERVED exactly — existing callers
    # and specs that inject `llm:` or rely on Enliterator.llm see no change.
    #
    # v0.2 path (tier requested AND gateway configured): build/memoize an
    # Adapters::LLM::Gateway for that tier, pointed at the LiteLLM gateway. The
    # Visitor requests the tier the staffing policy returns. If the gateway is not
    # configured (no api_key), fall back to the v0.1 adapter so the engine still
    # runs and existing specs stay green.
    def llm(tier: nil)
      return configuration.llm_adapter || Adapters::LLM::Null.new if tier.nil?

      if gateway_configured?
        gateway_adapters[tier.to_s] ||= Adapters::LLM::Gateway.new(
          tier:     tier.to_s,
          base_url: configuration.gateway_base_url,
          api_key:  configuration.gateway_api_key
        )
      else
        configuration.llm_adapter || Adapters::LLM::Null.new
      end
    end

    # The active staffing policy (the org chart). The host's configured policy, or
    # a safe default that routes every facet to a single tier so the engine runs
    # even when no staffing is configured.
    def staffing(default_tier: nil)
      configuration.staffing || default_staffing_policy(default_tier)
    end

    # The active embedder adapter, or a Null adapter.
    def embedder
      configuration.embedder_adapter || Adapters::Embedder::Null.new
    end

    # What a log line may say about an error: where it was raised, not its message. A message can quote anything the
    # code was handling (a database error quotes the statement, a tool's error its arguments), and a host's log is
    # read by other people than its records. An error that knows what is safe to say answers for_log. A host that
    # has to know more turns log_error_messages on for a while.
    # Called inside rescue blocks, so it never raises.
    def log_message(error)
      return error.message.to_s if configuration.log_error_messages
      return error.for_log.to_s if error.respond_to?(:for_log)

      place = error.backtrace_locations&.first
      place ? "at #{File.basename(place.path)}:#{place.lineno}" : "no backtrace"
    rescue StandardError
      "no description"
    end

    # A context for the log: its key can be a record's own title or slug, so the log gets the id.
    def log_context(context) = context ? "context ##{context.id}" : "root"

    def logger
      configuration.logger
    end

    # Host models that have `include Enliterator::Tendable` register here so the
    # scheduled walk knows what to tend.
    def tendable_models
      @tendable_models ||= []
    end

    def register_tendable(model)
      tendable_models << model unless tendable_models.include?(model)
    end

    # v0.25: is this class a legitimate tendable TYPE for the drill-down
    # surfaces (status#show, the catalog's type filter)? Registered host
    # models plus the engine's own Part — parts carry claims and deserve an
    # entry page, but they are deliberately NOT in the registry (no root
    # lanes, no corpus census).
    # v0.89/v0.90: may this deployment take curation writes? An explicit
    # `config.curation_writes` (true/false) decides. Unset, the data decides:
    # a COPY — a database whose latest lineage event is an import — refuses;
    # the authoring deployment (never imported, or declared authoritative
    # since) does not. A host that never imports is byte-identical.
    def curation_writes?
      explicit = configuration.curation_writes
      return explicit != false unless explicit.nil?

      !Enliterator::LineageEvent.copy?
    end

    def curation_refusal
      imported = Enliterator::LineageEvent.copy? ? Enliterator::LineageEvent.last_import : nil
      home = configuration.curation_home.presence || imported&.source_label.presence
      copy = imported ? " This deployment is a copy#{imported.source_label.present? ? " of #{imported.source_label}" : ''}, " \
                        "imported #{imported.created_at.to_date.iso8601}." : ""
      "Curation is read-only here: review, vocabulary and term decisions are made " \
        "#{home ? "at #{home}" : 'on the authoring deployment'} — anything filed here would be " \
        "replaced by the next import.#{copy}"
    end

    # v0.90: this deployment's name in exported archives.
    def deployment_label
      configuration.deployment_label.presence ||
        [ (defined?(Rails) ? Rails.application.class.module_parent_name : nil), (defined?(Rails) ? Rails.env : nil) ].compact.join(":")
    end

    def tendable_type?(klass)
      return false if klass.nil?
      klass == Enliterator::Part || tendable_models.include?(klass)
    end

    # v0.83: run the block with only the records in +relations+ visible —
    # the audience scope (Enliterator::MemberScope). A host serving readers of
    # different entitlements wraps each tool call; counts, ranking and edges
    # are computed over the visible set only. No block ⇒ nothing changes.
    def with_member_scope(relations, &block)
      Enliterator::MemberScope.with(relations, &block)
    end

    # The host TYPE names declared SYNTHESIZED (see Configuration#synthesized_tendables).
    # A load-independent config name list — nil-safe, string-normalized. The
    # collection tendable (v0.57) is folded in: it is by definition synthesized
    # (tended by deliberate invocation, never the pacemaker), so declaring it
    # implies the mask — the host cannot forget it.
    def synthesized_tendable_names
      (Array(configuration.synthesized_tendables) | Array(configuration.collection_tendable)).map(&:to_s)
    end

    # Subtract the synthesized type names from a list of tendable-type NAMES.
    # Every scheduling/census consumer applies this to its OWN base (registry-only,
    # union, or host_types||registry). A pure name-subtraction: no constantize, no
    # side effect, order-preserving; when the config list is [] it returns `names`
    # unchanged ⇒ byte-identical. Consumers holding Class objects filter by `m.name`
    # instead (see the enliterator:tend rake).
    def mask_synthesized(names)
      Array(names) - synthesized_tendable_names
    end

    # The validated default reading scope (nil or :whole). The ONE read path for
    # config.default_reading_scope — consumers must come through here so a
    # misconfiguration fails LOUDLY at first use (rule 3), never silently reads as
    # collection-wide: an unknown value raises, and :whole without a wholes-declaring
    # topology violates the coherence rule ("the charter may only name a rung the
    # topology declares" — The Shape of a Collection §6) and raises too.
    def reading_scope
      scope = configuration.default_reading_scope
      return nil if scope.nil?

      unless scope == :whole
        raise ConfigurationError,
              "default_reading_scope must be nil (collection-wide) or :whole, got #{scope.inspect}"
      end
      unless configuration.topology&.declares_wholes?
        raise ConfigurationError,
              "default_reading_scope = :whole requires a topology that declares wholes " \
              "(set config.topology with at least one `whole` declaration)"
      end
      scope
    end

    # True when the LiteLLM gateway has enough config to build tier adapters.
    # Public (v0.48): the single source of truth for "gateway ready", consumed
    # by the Settings surface and Deployment.profile.
    def gateway_configured?
      configuration.gateway_api_key.present? &&
        configuration.gateway_base_url.present?
    end

    private

    # Per-tier memoized Gateway adapters. Cleared by reset_configuration!.
    def gateway_adapters
      @gateway_adapters ||= {}
    end

    # The default org chart used when the host configures no staffing. Routes every
    # facet to a single tier (the caller-supplied one, else the on-prem/free
    # "cheap" alias) so the engine still runs.
    def default_staffing_policy(default_tier)
      Staffing::Policy.default(default_tier || "cheap")
    end
  end
end
