# Enliterator scheduled tending walk.
#
# For every registered tendable model and every configured facet, enqueue a
# TendingVisitJob for up to `tend_batch_size` records whose newest completed
# reading is older than `stale_after` (or that have none). Hosts wire
# this to their scheduler (HSDL: sidekiq-cron; others: solid_queue recurring).
#
#   bin/rails enliterator:tend
#
# Two outputs: `log` goes to the host's log and carries counts, ids and settings. `puts` goes to whoever runs the
# task and may show a claim, a term, a name or an error's message. Keep records' text out of `log`.
namespace :enliterator do
  desc "Enqueue tending visits for stale/untended records (per model, per facet)"
  task tend: :environment do
    config  = Enliterator.configuration
    facets = Array(config.tending_facets)
    batch   = config.tend_batch_size
    cutoff  = Time.current - config.stale_after
    # A record whose reading failed waits this long. Under a day, unlike the planner's
    # pause: after 24 hours, a daily run would find it minutes too young and skip a day.
    pause   = 20.hours
    logger  = Enliterator.logger

    log = ->(msg) { logger ? logger.info("[enliterator:tend] #{msg}") : puts("[enliterator:tend] #{msg}") }

    # v0.72.4: loud enqueue — the failure this closes was 32 jobs sitting in a
    # consumerless queue silently, indefinitely. Once per task run.
    if (queue_warning = Enliterator::QueueHealth.warn_if_unconsumed(context: "rake enliterator:tend"))
      log.call("WARNING: #{queue_warning}")
    end

    total_enqueued = 0

    # Skip synthesized types (composite-work wholes) — this legacy walk is a
    # second scheduling path, and a synthesized whole is tended by its own rake,
    # never along the root/chapter facets. Filter Class objects by name.
    synthesized = Enliterator.synthesized_tendable_names
    models = Enliterator.tendable_models.reject { |m| synthesized.include?(m.name) }

    models.each do |model|
      type_name = model.name

      facets.each do |facet|
        facet = facet.to_s

        # Tendable ids that are FRESH for this facet: their newest completed
        # reading finished at or after the cutoff. Everything else (stale, never
        # read, or broken off at a second model) is a candidate. tendable_id is
        # stored as a string, so cast the host PK to text for the comparison
        # (works for bigint and uuid PKs).
        fresh_ids =
          Enliterator::Visit
            .completed
            .where(tendable_type: type_name, facet: facet)
            .where("finished_at >= ?", cutoff)
            .distinct
            .pluck(:tendable_id)

        visits  = Enliterator::Visit.where(tendable_type: type_name, facet: facet)
        failed  = visits.where(status: "failed", context_id: nil).where("created_at > ?", pause.ago)
                        .distinct.pluck(:tendable_id)

        pk      = "#{model.quoted_table_name}.#{model.connection.quote_column_name(model.primary_key)}"
        pk_sql  = "CAST(#{pk} AS TEXT)"
        scope   = model.all
        scope   = scope.where("#{pk_sql} NOT IN (?)", fresh_ids) unless fresh_ids.empty?
        held    = failed.empty? ? 0 : scope.where("#{pk_sql} IN (?)", failed).count
        scope   = scope.where("#{pk_sql} NOT IN (?)", failed) if held.positive?

        # Never tried first, then the longest untried: a record that keeps failing
        # goes to the back of the line instead of taking the others' places.
        tries   = visits.group(:tendable_id).select("tendable_id, MAX(created_at) AS last_try")
        scope   = scope.joins("LEFT JOIN (#{tries.to_sql}) enliterator_tries ON enliterator_tries.tendable_id = #{pk_sql}")
                       .reorder(Arel.sql("enliterator_tries.last_try ASC NULLS FIRST, #{pk}"))

        # Pull one extra to detect whether the batch cap truncated the candidates.
        candidates = scope.limit(batch + 1).to_a
        capped     = candidates.size > batch
        candidates = candidates.first(batch)

        candidates.each do |record|
          Enliterator::TendingVisitJob.perform_later(record, facet)
        end

        enqueued = candidates.size
        total_enqueued += enqueued

        note = capped ? " (cap #{batch} hit — more stale records remain for this model/facet)" : ""
        note += "; #{held} held back, failed less than #{pause.in_hours.to_i} h ago" if held.positive?
        log.call("#{type_name} / #{facet}: enqueued #{enqueued}#{note}")
      end
    end

    log.call("done — enqueued #{total_enqueued} tending visit(s) across #{models.size} model(s) and #{facets.size} facet(s)")
  end

  # v0.61: DRAIN sedimented claims. v0.59 re-derive fires only on future source_change
  # visits, so claims already wrong on a stable source stay wrong. This enqueues a
  # DELIBERATE re-derive re-tend (Visit.reason "revalidate" — always re-derives) over
  # the un-revalidated records of a facet/context, and reports the drain gauge. The
  # revalidate Visit row is the mark; re-run with DRY=1 to watch `remaining` fall.
  #
  #   FACET=summary bin/rails enliterator:revalidate                 # root scope
  #   FACET=significance CONTEXT=the-purpose-token bin/rails enliterator:revalidate
  #   FACET=summary CONTEXT=my-book LIMIT=25 bin/rails enliterator:revalidate
  #   FACET=summary CONTEXT=my-book DRY=1 bin/rails enliterator:revalidate   # census only
  desc "Drain sedimented claims via a deliberate re-derive re-tend (v0.61). FACET= [CONTEXT=] [LIMIT=] [DRY=1]"
  task revalidate: :environment do
    facet   = ENV["FACET"].presence or abort "FACET= is required (one lane per run)"
    ctx_key = ENV["CONTEXT"].presence
    limit   = ENV["LIMIT"].presence&.to_i
    dry     = ENV["DRY"].present?
    logger  = Enliterator.logger
    log = ->(m) { logger ? logger.info("[enliterator:revalidate] #{m}") : puts("[enliterator:revalidate] #{m}") }

    context = ctx_key ? Enliterator::Context.find_by(key: ctx_key) : nil
    abort "context #{ctx_key.inspect} not found" if ctx_key && context.nil?

    prog = Enliterator::Revalidation.progress(facet: facet, context: context)
    log.call("facet=#{facet} context=#{Enliterator.log_context(context)} — #{prog[:revalidated]}/#{prog[:total]} revalidated, #{prog[:remaining]} remaining")

    if dry
      log.call("DRY — no visits enqueued.")
    else
      enq = Enliterator::Revalidation.run(facet: facet, context: context, limit: limit)
      log.call("enqueued #{enq} revalidate visit(s)#{limit ? " (limit #{limit})" : ''}. The host queue must be running; the drain lands as each visit succeeds — re-run with DRY=1 to watch `remaining` fall.")
    end
  end

  # The tending rollup / smoke alarm. Prints per-facet Visit health: status mix,
  # adapter/model mix (a `null` model means a misconfigured run wrote phantom
  # "succeeded" visits — flagged loudly), escalation + empty-final rates, confidence
  # buckets, required_unmet count, and token spend.
  #
  #   bin/rails enliterator:status
  #   SINCE=7 bin/rails enliterator:status         # last 7 days
  #   FACET=authorship bin/rails enliterator:status
  desc "Per-facet tending health rollup (status, adapter mix, rates, spend). SINCE=days FACET=name"
  task status: :environment do
    logger = Enliterator.logger
    log = ->(msg) { logger ? logger.info("[enliterator:status] #{msg}") : puts(msg) }

    since  = ENV["SINCE"].present? ? ENV["SINCE"].to_i.days : nil
    facet = ENV["FACET"].presence
    report = Enliterator::Report.summary(since: since, facet: facet)

    if report.empty?
      log.call("No tending visits found#{facet ? " for facet #{facet}" : ''}#{since ? " in the last #{ENV['SINCE']}d" : ''}.")
      next
    end

    report.sort.each do |name, b|
      log.call("── facet: #{name} ── #{b[:total]} visit(s)")
      log.call("   status:    #{b[:status].sort.map { |k, v| "#{k}=#{v}" }.join('  ')}")

      adapters = b[:adapter_mix].sort.map { |k, v| "#{k}=#{v}" }.join("  ")
      null_n = b[:adapter_mix]["null"].to_i
      warn = null_n.positive? ? "   <-- WARNING: null adapter ran #{null_n} visit(s) (no LLM called)" : ""
      log.call("   adapters:  #{adapters}#{warn}")

      log.call("   tiers:     #{b[:tier_mix].sort.map { |k, v| "#{k}=#{v}" }.join('  ')}")
      log.call("   escalation_rate=#{b[:escalation_rate]}  empty_final_rate=#{b[:empty_final_rate]}  required_unmet=#{b[:required_unmet]}")
      log.call("   confidence: #{b[:confidence].sort.map { |k, v| "#{k}=#{v}" }.join('  ')}")
      tokens = b.dig(:spend, :tokens) || {}
      log.call("   tokens:    in=#{tokens['input'].to_i} out=#{tokens['output'].to_i} total=#{tokens['total'].to_i}")
    end
  end

  # The event-driven heartbeat (v0.15) — one full metabolic cycle: plan →
  # tend (change-triggered + frontier + safety-net sweep, budget-capped) →
  # consider → ledger. Default is SYNC (per-item logged, budget enforced on
  # actual tokens — the supervised mode); production opts into ENQUEUE=1
  # deliberately. PLAN=1 prints the work queue and the frontier horizon
  # without executing anything.
  #
  #   bin/rails enliterator:heartbeat                      # sync cycle at the configured budget
  #   PLAN=1 bin/rails enliterator:heartbeat               # dry-run: print the plan + horizon
  #   BUDGET=30000 bin/rails enliterator:heartbeat         # supervised small cycle
  #   ENQUEUE=1 bin/rails enliterator:heartbeat            # enqueue TendingVisitJobs instead
  #   FORCE=1 ...                                          # override the overlap lock (recorded)
  #   SKIP_CONSIDER=1 ...                                  # host schedules the considerer separately
  desc "Run one heartbeat cycle (plan → tend → consider → ledger). BUDGET= PLAN=1 ENQUEUE=1 FORCE=1 SKIP_CONSIDER=1"
  task heartbeat: :environment do
    logger = Enliterator.logger
    log = ->(msg) { logger ? logger.info("[enliterator:heartbeat] #{msg}") : puts(msg) }
    budget = ENV["BUDGET"].presence&.to_i

    if ENV["PLAN"].present?
      plan = Enliterator::Heartbeat.plan(budget: budget)
      log.call("── heartbeat plan ── budget #{plan.budget} tokens (change cap #{plan.change_cap})")
      plan.lane_counts.sort.each do |lane, reasons|
        puts("   #{lane}: #{reasons.sort.map { |r, n| "#{r}=#{n}" }.join('  ')}")
      end
      log.call("   total: #{plan.items.size} item(s), est #{plan.est_total} tokens")
      log.call("   #{plan.horizon_line}")
      plan.warnings.each { |w| puts("   ⚠ #{w}") }
      next
    end

    begin
      row = Enliterator::Heartbeat.beat!(
        execute:       ENV["ENQUEUE"].present? ? :enqueue : :sync,
        budget:        budget,
        skip_consider: ENV["SKIP_CONSIDER"].present?,
        force:         ENV["FORCE"].present?
      )
      log.call("heartbeat ##{row.id} #{row.error ? 'ABORTED' : 'done'} — " \
               "planned #{row.planned_count}, executed #{row.executed.values.sum { |c| c.values.sum }}, " \
               "tokens #{row.tokens_spent['total'] || 'enqueued'}")
      row.warnings.each { |w| puts("   ⚠ #{w}") }
    rescue Enliterator::Heartbeat::Overlap => e
      abort "[enliterator:heartbeat] REFUSED: #{e.message}"
    rescue Enliterator::Heartbeat::Blocked => e
      # A paused key is a known state, not a crash: log loud, exit 0 so the timer
      # unit stays green and the next beat probes on schedule.
      msg = "[enliterator:heartbeat] BLOCKED: #{e.message}"
      logger ? logger.warn(msg) : warn(msg)
    end
  end

  desc "Close the gateway-budget circuit by hand (after the key's budget is raised or has reset); the next call is the probe"
  task "gateway_budget:clear" => :environment do
    was = Enliterator::GatewayBudget.blocked?
    Enliterator::GatewayBudget.clear!
    puts(was ? "[enliterator] gateway budget circuit CLEARED; the next call is the probe" :
               "[enliterator] gateway budget circuit was not open")
  end

  # Usage:
  #   enliterator:pulse TARGETS="combustion-edge where-you-begin"   # explicit records
  #   enliterator:pulse STALE=1 CONTEXT=the-smaller-infinity        # refresh what drifted
  #   enliterator:pulse CONTEXT=the-smaller-infinity                # the whole book
  #   BUDGET=  SKIP_CONSIDER=1  FORCE=1  ENQUEUE=1  PLAN=1          # same knobs as :heartbeat
  desc "Run a directed pulse (tend named/stale records + host syntheses). TARGETS= STALE=1 CONTEXT= BUDGET= PLAN=1 FORCE=1 SKIP_CONSIDER=1 ENQUEUE=1"
  task pulse: :environment do
    logger = Enliterator.logger
    log = ->(msg) { logger ? logger.info("[enliterator:pulse] #{msg}") : puts(msg) }

    targets = ENV["TARGETS"].to_s.split(/\s+/).reject(&:empty?)
    stale   = ENV["STALE"].present?
    context = ENV["CONTEXT"].presence
    budget  = ENV["BUDGET"].presence&.to_i

    if targets.empty? && !stale && context.nil?
      abort "[enliterator:pulse] nothing named — pass TARGETS=, STALE=1, and/or CONTEXT="
    end

    begin
      if ENV["PLAN"].present?
        plan = Enliterator::Heartbeat::Pulse.resolve(targets: targets, stale: stale,
                                                     context: context, budget: budget)
        log.call("── pulse plan ── budget #{plan.budget} tokens")
        plan.lane_counts.sort.each { |lane, reasons| puts("   #{lane}: #{reasons.sort.map { |r, n| "#{r}=#{n}" }.join('  ')}") }
        log.call("   total: #{plan.items.size} item(s), est #{plan.est_total} tokens")
        next
      end

      row = Enliterator::Heartbeat.pulse(
        targets:       targets,
        stale:         stale,
        context:       context,
        execute:       ENV["ENQUEUE"].present? ? :enqueue : :sync,
        budget:        budget,
        skip_consider: ENV["SKIP_CONSIDER"].present?,
        force:         ENV["FORCE"].present?
      )
      if row.nil?
        log.call("nothing to pulse — no row opened")
      else
        log.call("pulse ##{row.id} #{row.error ? 'ABORTED' : 'done'} — " \
                 "executed #{row.executed.values.sum { |c| c.values.sum }}, " \
                 "tokens #{row.tokens_spent['total'] || 'enqueued'}")
        row.warnings.each { |w| puts("   ⚠ #{w}") }
      end
    # A bad CONTEXT= (typo) or unscoped STALE= raises ArgumentError from the
    # resolver — surface it as a clean caller error, not a stack trace. `next`
    # inside begin returns from the task block (begin/end is not a block).
    rescue ArgumentError => e
      abort "[enliterator:pulse] #{e.message}"
    rescue Enliterator::Heartbeat::Overlap => e
      abort "[enliterator:pulse] REFUSED: #{e.message}"
    end
  end

  # The retrospective conversion (v0.17): shelf-read the whole collection in
  # one run — the initial condition inventory. The heartbeat's survey phase is
  # the ONGOING shelf-read; without this task, adopting condition would mean
  # months of half-surveyed limbo where the gate and the conservation report
  # are misleading. Probes are column reads; this is minutes, not days.
  #
  #   bin/rails enliterator:survey
  #   LIMIT=5000 bin/rails enliterator:survey   # bounded first pass
  desc "Shelf-read the collection to completion (initial condition inventory). LIMIT=n"
  task survey: :environment do
    logger = Enliterator.logger
    log = ->(msg) { logger ? logger.info("[enliterator:survey] #{msg}") : puts(msg) }
    unless Enliterator::Condition.probes_registered?
      abort "[enliterator:survey] no condition probes registered — add Enliterator::Condition.register(...) to the host initializer"
    end

    limit = ENV["LIMIT"].presence&.to_i
    total = { "surveyed" => 0, "untendable" => 0, "degraded" => 0 }
    loop do
      batch_size = [ 2_000, limit ? limit - total["surveyed"] : 2_000 ].min
      break if batch_size <= 0
      # fresh_only: this task reads the shelf ONCE and terminates — the
      # stalest fallback would feed endless re-surveys (the heartbeat's
      # time-boxed phase owns the rolling re-read).
      batch = Enliterator::Condition.survey_due(limit: batch_size, fresh_only: true)
      break if batch.empty?

      Enliterator::Condition.survey_batch!(batch).each do |v|
        total["surveyed"]   += 1
        total["untendable"] += 1 if v[:band] == :untendable
        total["degraded"]   += 1 if v[:band] == :degraded
      end
      log.call("surveyed #{total['surveyed']} — untendable #{total['untendable']}, degraded #{total['degraded']}")
      break if batch.size < batch_size
    end
    log.call("done — #{Enliterator::Condition.surveyed_count} record(s) on the condition register; " \
             "#{Enliterator::Condition.untendable_count} untendable")
  end

  # The quality-review on-ramp (v0.18): examine N claims by hand before the
  # ride-along ever runs unattended — every loop gets a hand-crank first.
  # Prints each verdict + rationale so the examiner's judgment is READ, not
  # assumed (are its 'unsupported' calls real silence, or artifacts?).
  #
  #   N=25 bin/rails enliterator:audit
  desc "Examine a stratified sample of claims against their sources (quality review). N=count"
  # v0.90: this database's lineage — where its enliteration came from — and
  # the act that makes it the place curation happens.
  desc "Show this database's lineage (imports and authority declarations)"
  task lineage: :environment do
    events = Enliterator::LineageEvent.available? ? Enliterator::LineageEvent.order(:created_at, :id).to_a : []
    puts "[enliterator:lineage] #{events.empty? ? 'no events — the authoring deployment (never imported)' : "#{events.size} event(s)"}"
    events.each do |e|
      puts "  #{e.created_at.iso8601}  #{e.kind.ljust(9)} #{e.source_label}#{e.note.present? ? "  (#{e.note})" : ''}"
    end
    puts "  curation writes here: #{Enliterator.curation_writes? ? 'ALLOWED' : 'refused'}" \
         "#{Enliterator.configuration.curation_writes.nil? ? ' (decided by lineage)' : ' (set in config)'}"
  end

  desc "Declare THIS deployment the curation authority (after an import, a deliberate act). NOTE="
  task declare_authority: :environment do
    Enliterator::LineageEvent.declare_authority!(note: ENV["NOTE"].presence)
    puts "[enliterator:declare_authority] this deployment now takes curation writes " \
         "#{Enliterator.configuration.curation_writes == false ? '— but config.curation_writes = false still refuses' : ''}"
  end

  # v0.89: carry human curation filed on an import TARGET back to the
  # authoring host (CurationTransfer). Export on the target; import on the
  # authoring host — a dry run (the plan) unless APPLY=1.
  desc "Export this host's human audit verdicts (and their corrections). FILE="
  task export_curation: :environment do
    file = ENV.fetch("FILE") { abort "[enliterator:export_curation] FILE= is required" }
    n = Enliterator::CurationTransfer.export(file)
    puts "[enliterator:export_curation] #{n} human verdict(s) → #{file}"
  end

  desc "Re-attach exported human curation here. FILE= [APPLY=1] (dry run by default)"
  task import_curation: :environment do
    file  = ENV.fetch("FILE") { abort "[enliterator:import_curation] FILE= is required" }
    apply = ENV["APPLY"].present?
    out   = Enliterator::CurationTransfer.import(file, apply: apply)
    puts "[enliterator:import_curation] #{apply ? 'APPLIED' : 'DRY RUN (APPLY=1 to write)'}: " \
         "#{out[:counts].map { |k, v| "#{k}=#{v}" }.join(' ')}"
    out[:rows].reject { |r| %w[attach already_present].include?(r[:outcome]) }.each do |r|
      puts "  #{r[:outcome].ljust(18)} prod audit ##{r[:prod_audit_id]} claim ##{r[:prod_claim_id]} " \
           "#{r[:record]} #{r[:key]} → #{r[:verdict]}#{r[:held_correction] ? " (correction: #{r[:held_correction]['kind']})" : ''}"
    end
  end

  # v0.88: measure the examiner's agreement with itself — re-examine N
  # already-audited claims whose source is unchanged, under the current
  # configuration. Writes AuditRepeat rows (never audits). N= (default 20)
  desc "Re-examine audited claims to measure examiner self-agreement. N="
  task audit_repeat: :environment do
    n = (ENV["N"] || 20).to_i
    stats = Enliterator::AuditRepeat.run!(n)
    puts "[enliterator:audit_repeat] #{stats.map { |k, v| "#{k}=#{v}" }.join(' ')}"
    Enliterator::AuditRepeat.agreement.each do |facet, a|
      puts "  #{facet.ljust(20)} #{(a[:rate] * 100).round(1)}% of #{a[:repeats]}#{a[:insufficient] ? ' (insufficient)' : ''}"
    end
  end

  task audit: :environment do
    logger = Enliterator.logger
    log = ->(msg) { logger ? logger.info("[enliterator:audit] #{msg}") : puts(msg) }
    n = (ENV["N"] || 10).to_i

    sample = Enliterator::Audit.sample(n)
    abort "[enliterator:audit] no unaudited claims in the pool" if sample[:claims].empty?
    log.call("sampling #{sample[:claims].size} claim(s): #{sample[:allocation].map { |k, v| "#{k}=#{v}" }.join('  ')}")

    examiner = Enliterator::Audit::Examiner.new
    sample[:claims].each_with_index do |claim, i|
      outcome = examiner.examine!(claim)
      case outcome
      when Enliterator::Audit
        log.call("[#{i + 1}/#{sample[:claims].size}] #{outcome.verdict.upcase.ljust(13)} " \
                 "#{claim.visit&.facet} claim ##{claim.id} #{claim.tendable_type}/#{claim.tendable_id}" \
                 "#{outcome.source_truncated ? ' (source truncated)' : ''}")
        puts("    claim: #{claim.value.is_a?(String) ? claim.value[0, 140] : claim.value.to_json[0, 140]}")
        puts("    examiner: #{outcome.rationale[0, 200]}")
      when :unavailable
        abort "[enliterator:audit] examiner unavailable (Null adapter) — configure the gateway"
      else
        log.call("[#{i + 1}/#{sample[:claims].size}] skipped (#{outcome}) #{claim.tendable_type}/#{claim.tendable_id}")
      end
    end

    Enliterator::Audit.accuracy.each do |c|
      log.call("#{c[:facet]}/#{c[:tier]}: audited #{c[:audited]} — supported #{c[:supported]}, " \
               "unsupported #{c[:unsupported]}, contradicted #{c[:contradicted]}, unverifiable #{c[:unverifiable]}")
    end
  end

  # v0.46: the collection's known gaps — open lacunae (required terms tending
  # looked for and could not find), rolled up by facet and diagnosis, with a
  # sample. Read-only inventory. Empty unless config.record_lacunae is adopted.
  #   CONTEXT=chds-theses bin/rails enliterator:lacunae
  desc "Inventory open lacunae (the collection's known gaps). CONTEXT=key"
  task lacunae: :environment do
    logger = Enliterator.logger
    log = ->(msg) { logger ? logger.info("[enliterator:lacunae] #{msg}") : puts(msg) }
    ctx = ENV["CONTEXT"].present? ? Enliterator::Context.find_by_key!(ENV["CONTEXT"]) : nil
    scope = Enliterator::Lacuna.open
    scope = scope.where(context_id: ctx.id) if ctx

    log.call("#{scope.count} open lacuna(e)#{ctx ? " in #{Enliterator.log_context(ctx)}" : ''}")
    scope.group(:facet).count.sort_by { |_, n| -n }.each { |f, n| log.call("  facet #{f}: #{n}") }
    scope.group(:diagnosis).count.sort_by { |_, n| -n }.each { |d, n| log.call("  diagnosis #{d}: #{n}") }
    scope.includes(:tendable).order(detections: :desc, id: :desc).limit(50).each do |l|
      puts("  - #{l.facet}/#{l.key} [#{l.diagnosis}] #{l.tendable_type}/#{l.tendable_id} (×#{l.detections})")
    end
  end

  desc "Vocabulary-health metrics: proliferation ratio + one-off tail + biggest rings. CONTEXT=key"
  task vocab_metrics: :environment do
    logger = Enliterator.logger
    log = ->(msg) { logger ? logger.info("[enliterator:vocab_metrics] #{msg}") : puts(msg) }
    ctx = ENV["CONTEXT"].present? ? Enliterator::Context.find_by_key!(ENV["CONTEXT"]) : nil
    o   = Enliterator::Authority.new(context: ctx).overview
    m   = o[:metrics]
    log.call("vocabulary health#{ctx ? " in #{Enliterator.log_context(ctx)}" : ''}:")
    log.call("  distinct proposed keys: #{m[:distinct_keys]}")
    log.call("  preferred terms:        #{m[:preferred_terms]}")
    log.call("  UF variants:            #{m[:variant_keys]}")
    log.call("  proliferation ratio:    #{m[:proliferation] || '—'} (variants per preferred term)")
    log.call("  one-off tail:           #{m[:one_off_pct] || '—'}% (#{m[:one_off_keys]}/#{m[:distinct_keys]} keys on 1 record)")
    log.call("  biggest rings:")
    o[:rings].first(10).each do |r|
      puts("    #{r[:term]}: #{r[:variant_count]} variant(s)#{r[:dumping_ground] ? ' ⚠ dumping ground' : ''}")
    end
  end

  # Run the considerer over the open vocabulary requests: refresh pressure, ask the
  # agent across the whole field, auto-apply the safe verdicts (maps + confident
  # rejects), hold approves for ratification. Wire this AFTER enliterator:tend in
  # the host scheduler so the vocabulary converges each cycle. (v0.15: the
  # heartbeat runs this pass itself each cycle — keep this task for hosts that
  # schedule governance separately, with SKIP_CONSIDER=1 on the heartbeat.)
  #
  #   bin/rails enliterator:consider
  #   CONTEXT=crs-reports bin/rails enliterator:consider   # one context's open field (v0.13)
  desc "Consider open vocabulary requests (auto-apply safe verdicts; hold approves). CONTEXT=key"
  task consider: :environment do
    logger = Enliterator.logger
    log = ->(msg) { logger ? logger.info("[enliterator:consider] #{msg}") : puts(msg) }
    ctx = ENV["CONTEXT"].present? ? Enliterator::Context.find_by_key!(ENV["CONTEXT"]) : nil
    s = Enliterator::Considerer.new(context: ctx).consider!
    log.call("considered #{s[:considered]}#{ctx ? " in #{Enliterator.log_context(ctx)}" : ''} — auto-mapped #{s[:auto_mapped]}, " \
             "auto-rejected #{s[:auto_rejected]}, #{s[:approves_recommended]} approval(s) recommended, #{s[:held]} held")
  end

  # v0.45: build name-authority records — canonical advisor/author names, with
  # variant spellings folded in and ambiguous/concatenated cases held for review.
  # KEYS defaults to config.name_authority_keys; CONTEXT=key scopes it.
  #   CONTEXT=chds-theses KEYS=advisor,authored_by bin/rails enliterator:reconcile_names
  desc "Reconcile person-name values into authority records. CONTEXT=key KEYS=advisor,authored_by"
  task reconcile_names: :environment do
    logger = Enliterator.logger
    log = ->(msg) { logger ? logger.info("[enliterator:reconcile_names] #{msg}") : puts(msg) }
    ctx  = ENV["CONTEXT"].present? ? Enliterator::Context.find_by_key!(ENV["CONTEXT"]) : nil
    keys = ENV["KEYS"].present? ? ENV["KEYS"].split(",").map(&:strip) : nil
    r = Enliterator::NameReconciler.reconcile!(context: ctx, keys: keys)
    if r[:skipped]
      log.call("skipped: #{r[:skipped]} — set config.name_authority_keys or pass KEYS=")
    else
      log.call("reconciled #{r[:values]} name value(s)#{ctx ? " in #{Enliterator.log_context(ctx)}" : ''} → " \
               "#{r[:auto]} authority record(s), #{r[:held]} held for review")
      held = Enliterator::NameAuthority.where(context_id: ctx&.id, status: "held").limit(50)
      if held.any?
        log.call("held (need review — ambiguous or concatenated):")
        held.each { |h| puts("  - #{Array(h.variants).join(' | ')}") }
      end
    end
  end

  # Tend a context's members along the context's OWN declared facets (v0.13,
  # rule 2: declaration location = tending scope — root facets tend at root via
  # enliterator:tend, not per child). Synchronous and staged like tend_theses:
  # skips members already tended on a facet in this context, so runs never overlap.
  #
  #   CONTEXT=executive-orders bin/rails enliterator:tend_context
  #   CONTEXT=crs-reports LIMIT=5 FACET=policy_analysis bin/rails enliterator:tend_context
  desc "Tend a context's members along its own facets. CONTEXT=key LIMIT=n FACET=name"
  task tend_context: :environment do
    logger = Enliterator.logger
    log = ->(msg) { logger ? logger.info("[enliterator:tend_context] #{msg}") : puts(msg) }

    ctx    = Enliterator::Context.find_by_key!(ENV.fetch("CONTEXT"))
    facets = ENV["FACET"].present? ? [ ENV["FACET"] ] : Enliterator.staffing.facets_declared_in(ctx.key)
    abort "context #{ctx.key} declares no facets of its own (inherits only) — pass FACET= to force one" if facets.empty?
    limit  = ENV["LIMIT"].presence&.to_i

    facets.each do |facet|
      # Members not yet tended on this facet IN this context (non-overlapping stages).
      done = Enliterator::Visit
               .where(context_id: ctx.id, facet: facet, status: "succeeded", applied: true)
               .distinct.pluck(:tendable_type, :tendable_id).to_set
      members = ctx.memberships.order(:created_at)
                  .reject { |m| done.include?([ m.member_type, m.member_id ]) }
      members = members.first(limit) if limit

      log.call("#{Enliterator.log_context(ctx)} / #{facet}: tending #{members.size} member(s) (#{done.size} already done)")
      members.each_with_index do |m, i|
        record = m.member
        next log.call("  [#{i + 1}] #{m.member_type}/#{m.member_id} MISSING — skipped") if record.nil?

        v = record.tend!(facet: facet, context: ctx)
        log.call("  [#{i + 1}/#{members.size}] #{m.member_type}/#{m.member_id} tier=#{v.tier} conf=#{v.confidence} status=#{v.status}")
      rescue => e
        log.call("  [#{i + 1}/#{members.size}] #{m.member_type}/#{m.member_id} FAILED #{e.class}: #{Enliterator.log_message(e)}")
      end
    end
  end
end

namespace :enliterator do
  # v0.21: export the atlas as ONE self-contained HTML file — open it in any
  # browser, no server, no dependencies. The shareable artifact.
  #
  #   bin/rails enliterator:atlas                          # tmp/enliterator-atlas.html
  #   FILE=tmp/hsdl-atlas.html bin/rails enliterator:atlas
  #   CONTEXT=election-security bin/rails enliterator:atlas  # one context's neighborhood
  #   TITLE="HSDL — the federation" bin/rails enliterator:atlas
  desc "Export the atlas as a self-contained HTML file. FILE= CONTEXT= TITLE="
  task atlas: :environment do
    context = ENV["CONTEXT"].present? ? Enliterator::Context.find_by_key!(ENV["CONTEXT"]) : nil
    data    = Enliterator::Atlas.assemble(context: context)   # fresh — an export is a snapshot
    title   = ENV["TITLE"].presence ||
              [ Rails.application.class.module_parent_name,
                context ? context.name : "the whole collection" ].join(" — ")

    html = Enliterator::AtlasController.render(
      template: "enliterator/atlas/export", layout: false,
      assigns: { atlas: data, title: title }
    )

    path = ENV["FILE"].presence || "tmp/enliterator-atlas.html"
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, html)
    puts "atlas → #{path} (#{data[:meta][:records]} record(s), #{data[:meta][:entities]} entit(ies), " \
         "#{data[:meta][:edge_count]} connection(s), #{(File.size(path) / 1024.0).round} KB)"
  end
end

namespace :enliterator do
  # v0.22: portability — move the enliteration between deployments instead of
  # re-buying the inference. Export everything learned (claims + provenance,
  # vocabulary, audits, embeddings; the condition register stays home by
  # design) into ONE archive; import it on a fresh deployment.
  #
  #   bin/rails enliterator:export FILE=tmp/enliteration.tar
  #   MEASURES=1 bin/rails enliterator:export        # include the condition register
  #   bin/rails enliterator:import FILE=tmp/enliteration.tar
  #   FORCE=1 bin/rails enliterator:import ...       # truncate + replace a non-empty target
  #   FORCE=1 DISCARD_AUDITS=1 ...                   # ...even when the target holds human audits
  # v0.81: the Reference Desk's history (chat_*) is target-local — never exported,
  # never truncated, never loaded.
  desc "Export the enliteration to one archive. FILE= MEASURES=1"
  task export: :environment do
    path = ENV["FILE"].presence || "tmp/enliteration.tar"
    FileUtils.mkdir_p(File.dirname(path))
    manifest = Enliterator::Portability.export(path, measures: ENV["MEASURES"].present?)
    rows = manifest["tables"].values.sum { |t| t["rows"] }
    puts "enliteration → #{path} (#{manifest['tables'].size} tables, #{rows} rows, " \
         "#{(File.size(path) / 1024.0 / 1024).round(1)} MB)"
  end

  desc "Import an enliteration archive. FILE= FORCE=1 [DISCARD_AUDITS=1]"
  task import: :environment do
    path = ENV["FILE"].presence || "tmp/enliteration.tar"
    abort "no archive at #{path} (FILE=...)" unless File.exist?(path)
    manifest = Enliterator::Portability.import(path, force: ENV["FORCE"].present?,
                                                           discard_audits: ENV["DISCARD_AUDITS"].present?)
    puts "imported #{manifest['tables'].size} tables from #{manifest['host']} " \
         "(exported #{manifest['generated_at']})"
    unless manifest["tables"].key?("enliterator_measures")
      puts "condition register not imported (by design) — run: bin/rails enliterator:survey"
    end
  end
end

namespace :enliterator do
  # v0.38: ask the reference desk a question from the CLI — the no-browser
  # evaluation harness. Drives the real Chat::Loop (real agents, gateway, tools)
  # and prints the structured result. Wire a CONTEXT= to route to a specialist desk.
  #
  #   Q='what is HSDL?' bin/rails enliterator:ask
  #   Q='compare two theses' CONTEXT=chds-theses STEP_CAP=8 bin/rails enliterator:ask
  desc "Ask the reference desk a question (no browser). Q='...' [CONTEXT=chds-theses] [STEP_CAP=n]"
  task ask: :environment do
    q = ENV["Q"].to_s
    abort "set Q='your question'" if q.strip.empty?
    opts = {}
    opts[:step_cap] = ENV["STEP_CAP"].to_i if ENV["STEP_CAP"].present?
    r = Enliterator::Chat::Eval.ask(q, context: ENV["CONTEXT"].presence, **opts)
    puts "Q: #{r.question}"
    puts "elapsed #{r.elapsed_s}s | tools(#{r.tools.size}): #{r.tools.tally.inspect} | handoffs: #{r.handoffs.inspect} | budget_hit: #{r.budget_hit}"
    puts "followups:"; r.followups.each { |f| puts "  • #{f}" }
    puts "── answer ──"
    puts r.answer
  end
end

namespace :enliterator do
  # v0.27: the Brief — "how did last night's tending go?" without re-deriving
  # the query every morning. A time-windowed digest: heartbeat cycles, visits
  # by facet/tier/reason, failures WITH their errors, deep-read sessions,
  # governance motion. Pure read. (Per-facet depth lives in enliterator:status.)
  #
  #   bin/rails enliterator:brief             # last 12 hours
  #   HOURS=36 bin/rails enliterator:brief
  desc "Activity digest for the last HOURS (default 12): cycles, visits, failures, readings, governance"
  task brief: :environment do
    hours = (ENV["HOURS"].presence || 12).to_f
    b = Enliterator::Brief.report(since: hours.hours)
    fmt_n = ->(n) { ActiveSupport::NumberHelper.number_to_delimited(n) }
    # App-zone labels, the v0.23 convention — the system clock can be a different
    # zone than the collection speaks (launchd taught us that the hard way).
    at    = ->(t) { t ? t.in_time_zone.strftime("%m-%d %H:%M") : "—" }

    puts "── enliterator brief ── last #{b[:window][:hours]}h (since #{at.call(b[:window][:since])})"
    puts b[:headline]

    if b[:heartbeats].any?
      puts "\nheartbeats:"
      b[:heartbeats].each do |hb|
        line = "  #{at.call(hb[:at])}→#{hb[:finished_at] ? hb[:finished_at].in_time_zone.strftime('%H:%M') : 'RUNNING'}" \
               "  #{hb[:mode]}  planned #{hb[:planned]}" \
               "  executed #{hb[:executed].sort.map { |k, v| "#{k}=#{v}" }.join(' ')}" \
               "  tokens #{fmt_n.call(hb[:tokens])}"
        line += "  ⚠ ABORTED: #{hb[:error][0, 120]}" if hb[:error]
        puts line
        Array(hb[:warnings]).each { |w| puts "      ⚠ #{w}" }
      end
    end

    v = b[:visits]
    if v[:total].positive?
      puts "\nvisits: #{v[:total]} · #{fmt_n.call(v[:tokens])} tokens"
      puts "  by facet:  " + v[:by_facet].sort.map { |f, st| "#{f} #{st.map { |k, n| "#{n} #{k}" }.join(', ')}" }.join("  ·  ")
      puts "  by tier:   " + v[:by_tier].map { |k, n| "#{k}=#{n}" }.join("  ")
      puts "  by reason: " + v[:by_reason].map { |k, n| "#{k}=#{n}" }.join("  ")
    end

    f = b[:failures]
    if f[:count].positive?
      puts "\nfailures: #{f[:count]}#{f[:truncated] ? " (showing #{f[:sample].size})" : ''}"
      f[:sample].each { |x| puts "  #{at.call(x[:at])}  #{x[:facet]}/#{x[:tier]}  #{x[:record]} — #{x[:error] || '(no error recorded)'}" }
    end

    r = b[:readings]
    if r[:parts_read].positive? || r[:parts_failed].positive? || r[:syntheses].positive?
      puts "\ndeep reads: #{r[:records]} record(s) · #{r[:parts_read]} parts read" \
           "#{" · #{r[:parts_failed]} failed" if r[:parts_failed].positive?}" \
           " · #{r[:syntheses]} syntheses · #{fmt_n.call(r[:tokens])} tokens"
    end

    g = b[:governance]
    moved = g.values.sum { |h| h.values.sum { |x| x.is_a?(Hash) ? x.values.sum : x } }
    if moved.positive?
      puts "\ngovernance:"
      puts "  suggestions: #{g[:suggestions].map { |k, n| "#{k}=#{n}" }.join('  ')}" if g[:suggestions].any?
      puts "  term motion: #{g[:term_motion].map { |k, n| "#{k}=#{n}" }.join('  ')}" if g[:term_motion].any?
      g[:audits].each { |src, verdicts| puts "  audits (#{src}): #{verdicts.map { |k, n| "#{k}=#{n}" }.join('  ')}" }
    end

    puts "\nembeddings written: #{b[:embeddings][:written]}" if b[:embeddings][:written].positive?
  end
end

namespace :enliterator do
  desc "The live deployment profile: mode, config, staffing, tendables, contexts, last beat. FORMAT=json for the raw hash."
  task deployment: :environment do
    p = Enliterator::Deployment.profile

    if ENV["FORMAT"] == "json"
      require "json"
      puts JSON.pretty_generate(p)
      next
    end

    fmt_n = ->(n) { n.is_a?(Numeric) ? ActiveSupport::NumberHelper.number_to_delimited(n) : n }
    at    = ->(t) { t ? t.in_time_zone.strftime("%m-%d %H:%M") : "—" }
    onoff = ->(v) { v.nil? || v == false ? "off" : (v == true ? "on" : v.to_s) }

    m = p[:mode]
    puts "── enliterator deployment ── #{m[:rails_env]}  ·  gateway: #{m[:gateway_ready] ? 'ready' : 'NOT configured'}"
    puts "   llm: #{m[:llm]}   embedder: #{m[:embedder]}   null-llm allowed: #{m[:allow_null_llm]}   error-detail: #{m[:error_detail]}"

    c = p[:config]
    puts "\nconfig:"
    puts "  heartbeat: budget #{fmt_n.call(c[:heartbeat_budget_tokens])} · change_share #{c[:heartbeat_change_share]} · " \
         "neighbor_threshold #{c[:heartbeat_neighbor_threshold]} · stale_after #{c[:stale_after_seconds] / 86_400}d · audit_sample #{c[:heartbeat_audit_sample]}"
    puts "  tending_facets: #{c[:tending_facets].join(', ')}   apply_approved_keys: #{c[:apply_approved_keys]}   " \
         "record_lacunae: #{onoff.call(c[:record_lacunae])}   read_time_warrant: #{onoff.call(c[:read_time_warrant])}   audit_warrant: #{onoff.call(c[:audit_warrant])}"
    puts "  considerer: autonomy #{c[:considerer_autonomy]} · min_conf #{c[:considerer_min_confidence]}   escalation_threshold #{c[:escalation_threshold]}"
    puts "  gateway: timeout #{c[:gateway_timeout]}s · max_retries #{c[:gateway_max_retries]}   atlas_node_cap #{fmt_n.call(c[:atlas_node_cap])}   " \
         "name_authority_keys: #{c[:name_authority_keys].presence&.join(', ') || '—'}"
    puts "  chat: #{c[:chat].map { |k, v| "#{k}=#{onoff.call(v)}" }.join('  ')}"

    s = p[:staffing]
    puts "\nstaffing:"
    puts "  ladder: #{s[:ladder].join(' → ')}   verify_floor: #{s[:verify_floor]}   embedding: #{s[:embedding_tier] || '—'}"
    puts "  escalation_threshold #{s[:escalation_threshold]} · max_promotions #{s[:max_promotions]}   on_prem: #{s[:on_prem_tiers].presence&.join(', ') || '—'}"
    puts "  tiers in use: #{s[:tiers].join(', ')}"
    puts "  facets:"
    s[:facets].each do |f|
      puts "    #{f[:facet].to_s.ljust(18)} #{f[:tier].to_s.ljust(10)} #{f[:scheduled] ? 'scheduled' : 'unscheduled'}  (#{f[:origin]})"
    end

    puts "\ntendables: #{p[:tendables].presence&.join(', ') || '(none registered yet)'}"
    puts "contexts: #{p[:contexts][:count]}#{" (roots: #{p[:contexts][:roots].join(', ')})" if p[:contexts][:roots].any?}"

    h = p[:heartbeat]
    puts "\nheartbeat:"
    if h[:last]
      l = h[:last]
      puts "  last: ##{l[:id]}  #{at.call(l[:started_at])}→#{l[:finished_at] ? l[:finished_at].in_time_zone.strftime('%H:%M') : 'RUNNING'}  " \
           "tokens #{fmt_n.call(l[:tokens])}  #{l[:error] ? '⚠ ABORTED' : 'ok'}"
    else
      puts "  last: — (no cycles yet)"
    end
    puts "  cadence (inferred): #{h[:inferred_cadence_hours] ? "~#{h[:inferred_cadence_hours]}h" : '—'}   schedule: #{h[:schedule]}"

    e = p[:external]
    puts "\nexternal — NOT introspectable from inside the app (see #{e[:host_doc]}):"
    e[:not_introspectable].each { |x| puts "  • #{x}" }
  end
end

namespace :enliterator do
  # v0.56: derive/reconcile the per-whole Contexts from the declared topology.
  # Fail-HARD (an operator is present) — the heartbeat's embedded step is the
  # fail-soft path. Idempotent: a second run reports zero changes.
  desc "Derive per-whole Contexts from config.topology and reconcile memberships (the holdings)"
  task sync_topology: :environment do
    topo = Enliterator.configuration.topology
    abort("No topology declared (set config.topology with a `whole` declaration)") if topo.nil? || !topo.declares_wholes?

    result = Enliterator::Topology::Sync.run!(topology: topo, fail_soft: false)
    result.lines.each { |l| puts "[sync_topology] #{l}" }
    puts "[sync_topology] #{result.summary}"
  end
end

namespace :enliterator do
  # v0.57: the charter — tell the collection who it is, or report its told
  # state. No args = state report (told fields, untold gaps, derived scope/
  # facets) + a gap reconcile whose writes are named in the output. Env args
  # tell fields (fail-hard; an operator is present):
  #
  #   bin/rails enliterator:charter
  #   bin/rails enliterator:charter PROPER_NOUN="Spine" IDENTITY="a workshop of
  #     sovereign manuscripts" PURPOSE="writing and tending books" \
  #     AUDIENCE="authors and their AI collaborators" BY="jeremy"
  desc "Report or tell the collection's charter. [PROPER_NOUN= IDENTITY= PURPOSE= AUDIENCE= BY=]"
  task charter: :environment do
    abort("No collection_tendable configured (set config.collection_tendable to your one-row collection model)") unless Enliterator::Charter.configured?

    if Enliterator::Charter.record.nil?
      abort("[charter] config.collection_tendable = #{Enliterator.configuration.collection_tendable.inspect} " \
            "is configured but no row exists — create it (e.g. #{Enliterator.configuration.collection_tendable}.first_or_create!), then re-run")
    end

    fields = {
      proper_noun: ENV["PROPER_NOUN"].presence,
      identity:    ENV["IDENTITY"].presence,
      purpose:     ENV["PURPOSE"].presence,
      audience:    ENV["AUDIENCE"].presence
    }.compact

    if fields.any?
      results = Enliterator::Charter.tell!(by: ENV["BY"].presence || "curator", **fields)
      results.each { |field, outcome| puts "[charter] #{field}: #{outcome}" }
    end

    gaps = Enliterator::Charter.reconcile_gaps!
    puts "[charter] reconciled gaps: opened/refreshed=#{gaps[:opened]} closed=#{gaps[:closed]}"

    c = Enliterator::Charter.read
    puts "\n[charter] #{c[:record][:type]}/#{c[:record][:id]}"
    Enliterator::Charter::FIELDS.each do |f|
      v = c[:told][f.to_sym]
      puts "  #{f.ljust(12)} #{v.presence || '— UNTOLD (open lacuna)'}"
    end
    puts "  derived: reading_scope=#{c[:derived][:reading_scope]} reading_facets=#{c[:derived][:reading_facets].join(',')}"
  end

  # v0.58 — the first-impression diagnostic. Measures how much a context's records'
  # ENLITERATION adds to a machine reader's first impression over the bare surrogate
  # a catalog gives it: coverage of source-absent facts, reliability caution,
  # calibration. Read-only; the confound canary (reading accuracy flat across arms)
  # guards against a golden-set answer leaking into the wrong arm.
  #
  #   CONTEXT=chds-theses SAMPLE=5 REPS=2 bin/rails enliterator:first_impression
  #   JSON=/tmp/fi.json CONTEXT=… …    # also write the full report as JSON
  desc "Measure the enliteration's lift over the bare surrogate. CONTEXT= SAMPLE= TIERS= REPS= SEED= JSON="
  task first_impression: :environment do
    logger = Enliterator.logger
    log = ->(msg) { logger ? logger.info("[enliterator:first_impression] #{msg}") : puts(msg) }
    context = ENV["CONTEXT"].present? ? Enliterator::Context.find_by_key!(ENV["CONTEXT"]) : nil
    tiers   = ENV["TIERS"].to_s.split(",").map(&:strip).reject(&:empty?)

    report = Enliterator::FirstImpression.run(
      context: context,
      sample:  (ENV["SAMPLE"] || 5).to_i,
      tiers:   tiers.presence,
      reps:    (ENV["REPS"] || 1).to_i,
      seed:    (ENV["SEED"] || 1).to_i,
      log:     log
    )

    log.call("")
    log.call("records=#{report['n_records']}  arms=#{report['arms'].join(',')}  tiers=#{report['tiers'].join(',')}")
    header = format("%-9s %8s %8s %8s %8s %8s %8s", "arm", "reading", "coverage", "deep", "reliab", "brier", "fe_rich")
    log.call(header)
    report["arms"].each do |arm|
      m = report["per_arm"][arm]
      cell = ->(k) { (m.dig(k, 0) || 0).to_s }
      log.call(format("%-9s %8s %8s %8s %8s %8s %8s", arm,
                      cell.call("reading"), cell.call("coverage"), cell.call("deep"),
                      cell.call("reliability"), cell.call("brier"), cell.call("fe_rich")))
    end
    h = report["headline"]
    log.call("coverage lift (manual − abstract): #{h['coverage_lift']}   reliability lift: #{h['reliability_lift']}")
    log.call("reading canary flat? #{h['reading_flat']}   (false ⇒ an answer leaked into the wrong arm)")

    if ENV["JSON"].present?
      File.write(ENV["JSON"], JSON.pretty_generate(report))
      log.call("wrote #{ENV['JSON']}")
    end
  rescue Enliterator::FirstImpression::NullAdapterError => e
    abort "[enliterator:first_impression] #{e.message} — configure the gateway"
  end

  # v0.70 — the model bake-off. Answers "is this reader as good as the last one
  # on THIS collection" with the blind grounded examiner rather than the tending
  # log's self-reported confidence. Writes NOTHING: no visit, no claim, no audit.
  #
  #   bin/rails enliterator:bakeoff FACET=summary TIERS=enliterator-draft,bedrock-gpt-5.6-luna LIMIT=20
  #   bin/rails enliterator:bakeoff FACET=summary TIERS=... CONTEXT=chds-theses JSON=out.json
  desc "Compare candidate reader tiers on the same records, scored by the blind examiner. FACET= TIERS= [LIMIT= CONTEXT= TYPE= JSON=]"
  task bakeoff: :environment do
    require "json"

    facet = ENV["FACET"].presence or abort "[enliterator:bakeoff] FACET= is required"
    tiers = ENV["TIERS"].to_s.split(",").map(&:strip).reject(&:empty?)
    abort "[enliterator:bakeoff] TIERS= is required (comma-separated tier aliases)" if tiers.size < 1
    limit = (ENV["LIMIT"].presence || 20).to_i

    context = ENV["CONTEXT"].present? ? Enliterator::Context.find_by(key: ENV["CONTEXT"]) : nil
    abort "[enliterator:bakeoff] no context #{ENV['CONTEXT'].inspect}" if ENV["CONTEXT"].present? && context.nil?

    # Sample from records that have already been tended on this facet — they are
    # known-legible, so the comparison measures reading, not condition.
    scope = Enliterator::Visit.where(facet: facet, status: "succeeded")
    scope = scope.where(context_id: context.id) if context
    scope = scope.where(tendable_type: ENV["TYPE"]) if ENV["TYPE"].present?
    # RANDOM, not most-recent. `order(id: :desc)` on visits looks like a sample and
    # is actually the FRONTIER: on a converged collection the records re-tended most
    # often are precisely the ones that never satisfy the facet, so the "sample" fills
    # with the pathological tail. Measured on HSDL: 17 of 20 records drawn that way
    # lacked extracted full text, against 2.9% of the collection — a comparison run on
    # that is a comparison of behavior under a condition failure, not of reading.
    # Sample distinct RECORDS (not visits, or often-revisited ones are over-drawn).
    all_pairs = scope.distinct.pluck(:tendable_type, :tendable_id)
    abort "[enliterator:bakeoff] no tended records found for facet #{facet}" if all_pairs.empty?
    rng   = Random.new(ENV["SEED"].present? ? ENV["SEED"].to_i : Random.new_seed)
    pairs = all_pairs.shuffle(random: rng).first(limit)
    puts "[enliterator:bakeoff] sampled #{pairs.size} at random from #{all_pairs.size} records tended on this facet" \
         "#{ENV['SEED'].present? ? " (SEED=#{ENV['SEED']})" : ''}"

    records = pairs.group_by(&:first).flat_map do |type, rows|
      klass = type.safe_constantize or next []
      klass.where(id: rows.map(&:last)).to_a
    end

    examiner = Enliterator::Audit::Examiner.new
    puts "[enliterator:bakeoff] facet=#{facet} records=#{records.size} tiers=#{tiers.join(', ')}"
    puts "[enliterator:bakeoff] examiner tier=#{Enliterator.configuration.audit_tier || Enliterator.staffing.ladder.last} (one instrument, blind to the arm)"
    puts

    outcomes = Enliterator::Bakeoff.run(
      records, facet: facet, tiers: tiers, context: context, examiner: examiner
    )

    required = outcomes.first&.required_terms.presence
    puts "[enliterator:bakeoff] required terms: #{required ? required.join(', ') : '(none — precision only, no recall signal)'}"
    unless required
      # Required terms are declared per-context; a facet declared inside a context
      # resolves to NOTHING at the root path. Without this hint the run silently
      # measures precision only and looks like it answered the recall question.
      puts "[enliterator:bakeoff] NOTE: required terms resolve along the CONTEXT PATH. If this facet"
      puts "[enliterator:bakeoff]       declares them inside a context, re-run with CONTEXT=<key> or"
      puts "[enliterator:bakeoff]       this run cannot see a missed term at all."
    end
    puts

    fmt = "%-32s %7s %6s %6s %6s %6s %6s %9s %9s %6s %8s"
    puts format(fmt, "tier / resolved model", "claims", "c/rec", "supp", "unsup", "contra", "unver",
                "PRECISION", "COVERAGE", "abst", "abst_acc")
    puts "-" * 120
    outcomes.each do |o|
      label = o.tier == o.model ? o.tier : "#{o.tier} -> #{o.model.to_s.split('/').last}"
      puts format(fmt, label.to_s[0, 32], o.claims, o.claims_per_record,
                  o.counts["supported"], o.counts["unsupported"], o.counts["contradicted"],
                  o.counts["unverifiable"], (o.supported_rate || "n/a").to_s,
                  (o.coverage || "n/a").to_s, o.abstained.to_i,
                  (o.abstention_accuracy || "n/a").to_s)
    end
    if required
      puts
      puts "  COVERAGE = required terms filled with a non-blank value / required terms expected."
      puts "  It is the only recall signal available: PRECISION rewards a reader for saying less,"
      puts "  so read the two columns together — a high rate with low coverage is a quiet reader,"
      puts "  not a good one."

      # v0.75: the LIVE STORE beside the cold read — density is the standing
      # proxy for the gap half of the echo. A key whose density trails its cold
      # coverage is a key the compounding path is starving.
      tended = Enliterator::Visit.where(facet: facet, status: "succeeded", applied: true)
      tended = tended.where(context_id: context.scope_ids) if context
      tended_n = tended.distinct.pluck(:tendable_type, :tendable_id).size
      if tended_n.positive?
        puts
        puts "  live store, for comparison (filled live claims / #{tended_n} tended records):"
        required.each do |key|
          live = Enliterator::Claim.live.where(key: key)
          live = live.where(context_id: context.scope_ids) if context
          filled = live.where.not(value: nil)
                       .where("value NOT IN ('\"\"'::jsonb, '[]'::jsonb, '{}'::jsonb, 'null'::jsonb)").count
          puts format("    %-28s filled=%-6d density=%.3f", key, filled, filled.to_f / tended_n)
        end
        puts "  COVERAGE is the COLD read; density is the STANDING store — the gap between them"
        puts "  localizes the echo's recall deficit per key (density is not recall: filled can be wrong)."
      end
    end
    puts
    outcomes.each do |o|
      puts "  #{o.tier}: #{o.tokens} tokens (#{o.tokens_per_claim}/claim), #{o.elapsed_s}s#{o.errors.any? ? ", #{o.errors.size} FAILED records" : ''}"
      o.errors.first(3).each { |e| puts "      #{e}" }
    end

    decided = outcomes.map { |o| o.counts["supported"] + o.counts["unsupported"] + o.counts["contradicted"] }.min.to_i
    puts
    puts "  NOTE: smallest arm has #{decided} decided claims. Treat a gap under ~10 points as noise at this n."

    # A facet every candidate passes cannot rank candidates. Say so, rather than
    # letting a wall of 1.0s read as "they are equivalent" — an instrument with no
    # variance measured nothing, which is a different claim entirely.
    rates = outcomes.map(&:supported_rate).compact
    if rates.any? && rates.uniq == [ 1.0 ]
      puts
      cov = outcomes.map(&:coverage).compact
      puts "  ⚠ NO DISCRIMINATION: every arm scored 1.0. This facet does not separate these readers"
      puts "    on this sample — a ceiling. Reading a healthy source is often simply easy: when the"
      puts "    text is intact the answer is present and every competent reader finds it."
      if cov.any? && cov.uniq == [ 1.0 ]
        puts "    Coverage is 1.0 too, so this is NOT the quiet-reader artifact — they all did the job."
      end
      puts "    Do NOT read this as evidence the readers are equivalent; it is evidence the test had"
      puts "    no power. To get power you need a harder task, not a bigger n: a facet these readers"
      puts "    actually fail, or records in a degraded condition — though note that measuring on"
      puts "    degraded records compares behavior under a condition failure, not reading ability."
    end

    if ENV["JSON"].present?
      File.write(ENV["JSON"], JSON.pretty_generate(outcomes.map { |o|
        { tier: o.tier, model: o.model, records: o.records, claims: o.claims,
          counts: o.counts, supported_rate: o.supported_rate, coverage: o.coverage,
          abstained: o.abstained.to_i, abstention_counts: o.abstention_counts,
          abstention_accuracy: o.abstention_accuracy,
          required_terms: o.required_terms, required_met: o.required_met,
          required_expected: o.required_expected, tokens: o.tokens,
          tokens_per_claim: o.tokens_per_claim, elapsed_s: o.elapsed_s, errors: o.errors }
      }))
      puts "  wrote #{ENV['JSON']}"
    end
  end
end

namespace :enliterator do
  # v0.72 — the census. The standing sampler measures a stratified sliver (the
  # right shape for detecting a garbage tier, no statistical power per key);
  # the census walks the POPULATION: every live engine-derived claim on a
  # facet, one blind grounded verdict each, pooled + per-key rates, split by
  # the host's visibility partition when `config.census_visibility` is set.
  #
  # WRITES NOTHING by default. FLAG=1 files defective verdicts as agent-source
  # audits (outside the accuracy instrument, lands on /review) capped at
  # FLAG_LIMIT (default 50) — found vs filed is always printed.
  #
  #   bin/rails enliterator:census FACET=legal_relations CONTEXT=executive-orders
  #   bin/rails enliterator:census FACET=authorship KEY=authored_by LIMIT=100
  #   bin/rails enliterator:census FACET=legal_relations FLAG=1 FLAG_LIMIT=25 JSON=census.json
  desc "Full-population grounded verdict sweep of a facet's live claims. FACET= [CONTEXT= TYPE= KEY= LIMIT= FLAG=1 FLAG_LIMIT= JSON=]"
  task census: :environment do
    require "json"

    facet = ENV["FACET"].presence or abort "[enliterator:census] FACET= is required"
    context = ENV["CONTEXT"].present? ? Enliterator::Context.find_by(key: ENV["CONTEXT"]) : nil
    abort "[enliterator:census] no context #{ENV['CONTEXT'].inspect}" if ENV["CONTEXT"].present? && context.nil?

    log = ->(msg) { puts "[enliterator:census] #{msg}" }
    log.call("facet=#{facet}#{context ? " #{Enliterator.log_context(context)}" : ''}#{ENV['KEY'].present? ? " key=#{ENV['KEY']}" : ''}")
    log.call("examiner tier=#{Enliterator.configuration.audit_tier || Enliterator.staffing.ladder.last} (one instrument for the whole walk)")
    log.call("visibility partition: #{Enliterator.configuration.census_visibility ? 'configured' : 'none (set config.census_visibility for the visible/withheld split)'}")

    last_tick = Time.current
    progress = lambda do |examined:, total:, **|
      if Time.current - last_tick > 15
        log.call("  #{examined}/#{total} examined...")
        last_tick = Time.current
      end
    end

    report = Enliterator::Census.run(
      facet: facet, context: context, key: ENV["KEY"].presence,
      type: ENV["TYPE"].presence, limit: ENV["LIMIT"].presence,
      flag: ENV["FLAG"] == "1", flag_limit: ENV["FLAG_LIMIT"].presence,
      progress: progress
    )

    puts
    log.call("population=#{report[:population]} walked=#{report[:walked]} examined=#{report[:examined]} " \
             "blank_source=#{report[:blank_source]} errors=#{report[:error_count]} (#{report[:elapsed_s]}s)")
    log.call("LIMIT=#{report[:limit]} is a RANDOM subsample of the population") if report[:limit]
    c = report[:counts]
    log.call("pooled (filled): supp=#{c['supported'] || 0} unsup=#{c['unsupported'] || 0} " \
             "contra=#{c['contradicted'] || 0} unver=#{c['unverifiable'] || 0}  " \
             "SUPPORTED_RATE=#{report[:supported_rate] || 'n/a'}")
    if report[:abstained].to_i.positive?
      log.call("abstentions (empty claims): #{report[:abstained]}  " \
               "ABSTENTION_ACCURACY=#{report[:abstention_accuracy] || 'n/a'} " \
               "(of the empties, the fraction the source supports — restraint vs damaging silence)")
    end
    if (v = report[:visibility])
      log.call("visible:  n=#{v[:visible][:examined]}  rate=#{v[:visible][:supported_rate] || 'n/a'}")
      log.call("withheld: n=#{v[:withheld][:examined]}  rate=#{v[:withheld][:supported_rate] || 'n/a'}")
    end

    puts
    fmt = "%-28s %6s %6s %6s %6s %6s %9s %6s %8s"
    puts format(fmt, "key", "n", "supp", "unsup", "contra", "unver", "RATE", "abst", "abst_acc")
    puts "-" * 92
    report[:per_key].each do |key, k|
      kc = k[:counts]
      puts format(fmt, key.to_s[0, 28], k[:examined], kc["supported"] || 0, kc["unsupported"] || 0,
                  kc["contradicted"] || 0, kc["unverifiable"] || 0, (k[:supported_rate] || "n/a").to_s,
                  k[:abstained], (k[:abstention_accuracy] || "n/a").to_s)
    end

    if (f = report[:flags])
      puts
      log.call("FLAG: defects found=#{f[:found]} filed=#{f[:filed]} already_flagged=#{f[:already_flagged]} " \
               "human_settled=#{f[:human_settled]} over_limit=#{f[:over_limit]} (cap #{f[:limit]})")
      log.call("filed flags land on /review as agent audits — they change NO accuracy number") if f[:filed].positive?
    end

    if report[:error_count].positive?
      puts
      log.call("#{report[:error_count]} claims errored (walk continued):")
      report[:errors].first(3).each { |e| puts("  #{e}") }
    end

    if ENV["JSON"].present?
      File.write(ENV["JSON"], JSON.pretty_generate(report))
      log.call("wrote #{ENV['JSON']}")
    end
  rescue Enliterator::Census::ExaminerUnavailable => e
    abort "[enliterator:census] ABORT: #{e.message}"
  end
end
