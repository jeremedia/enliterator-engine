require "rubygems/package"
require "zlib"

module Enliterator
  # v0.22: PORTABILITY — the enliteration is a movable asset.
  #
  # Everything the engine has learned (claims with their provenance chains,
  # visits, the ratified vocabulary, audits, embeddings) is spent inference
  # and irreplaceable curation; a fresh deployment should INHERIT it, not
  # re-buy it. Export writes ONE tar archive: manifest.json + one gzipped
  # PostgreSQL binary-COPY stream per table (binary COPY round-trips vector/
  # jsonb/tsvector exactly — the host's prod_clone precedent). Import loads
  # it verbatim — ids preserved, so every provenance chain survives — then
  # resets the sequences so new rows number after the imported history.
  #
  # The condition register (enliterator_measures) is EXCLUDED by default and
  # deliberately: it is free to re-derive (no LLM) and must describe the
  # TARGET's own files — a record's url_status on prod is not its url_status
  # on dev. Import says so. `measures: true` overrides for full clones.
  module Portability
    module_function

    # FK-safe load order. Self-references within a table (claim→superseded_by,
    # visit→escalated_from) are safe inside one COPY statement (non-deferrable
    # FK checks queue to statement end); CROSS-table order is what matters.
    TABLE_ORDER = %w[
      enliterator_contexts
      enliterator_heartbeats
      enliterator_visits
      enliterator_claims
      enliterator_audits
      enliterator_suggestions
      enliterator_proposed_terms
      enliterator_context_memberships
      enliterator_embeddings
      enliterator_treatments
      enliterator_measures
    ].freeze

    MANIFEST = "manifest.json"

    # v0.81: TARGET-LOCAL tables — what a deployment does with the engine, as
    # opposed to what the engine learned. The Reference Desk's conversations,
    # turns, and curator persona edits belong to the deployment that hosted
    # them; they are never exported, never truncated by a forced import, and
    # never loaded from an archive (an older archive that carries them has
    # them skipped by name). The v0.22 importer treated every enliterator_*
    # table as transferable, so a forced import replaced HSDL prod's desk
    # history with dev's (HSDL held its sync on it). Self-contained by
    # schema: chat_turns references chat_conversations only, so leaving the
    # set out of the TRUNCATE cannot break a foreign key.
    TARGET_LOCAL = %w[
      enliterator_chat_conversations
      enliterator_chat_turns
      enliterator_chat_personas
      enliterator_lineage_events
    ].freeze

    # v0.81: raised when a forced import would discard human audit verdicts
    # filed on the target, or rulings a person made there without one. Audits ride the claims they judge (ids preserved
    # from the source), so a target's own human verdicts cannot survive a
    # replace — merging them is a different operation the engine does not
    # offer. Refusing by count, with an explicit override, keeps the loss a
    # decision instead of a side effect.
    class TargetCurationAtRisk < ArgumentError; end

    def export(path, measures: false)
      conn   = ActiveRecord::Base.connection
      tables = exportable_tables(conn, measures: measures)
      manifest = {
        "generated_at" => Time.current.iso8601,
        "host"         => (defined?(Rails) ? Rails.application.class.module_parent_name : nil),
        "exported_from" => Enliterator.deployment_label,   # v0.90: a copy can say what it copies
        "tables"       => tables.each_with_object({}) do |t, h|
          h[t] = { "rows" => conn.select_value("SELECT COUNT(*) FROM #{t}").to_i,
                   "columns" => conn.columns(t).map(&:name) }
        end,
        "excluded"     => (measures ? [] : [ "enliterator_measures" ]),
        "target_local" => TARGET_LOCAL
      }

      File.open(path, "wb") do |file|
        Gem::Package::TarWriter.new(file) do |tar|
          json = JSON.pretty_generate(manifest)
          tar.add_file_simple(MANIFEST, 0o644, json.bytesize) { |io| io.write(json) }
          without_statement_timeout(conn) do
            tables.each do |t|
              log "export: #{t} (#{manifest['tables'][t]['rows']} rows)"
              payload = dump_table(conn, t)   # gzipped binary COPY, in memory
              tar.add_file_simple("#{t}.bin.gz", 0o644, payload.bytesize) { |io| io.write(payload) }
            end
          end
        end
      end
      log "export: wrote #{path} (#{(File.size(path) / 1024.0 / 1024).round(1)} MB)"
      manifest
    end

    # Whole-archive import. `force:` truncates every TRANSFERABLE enliterator
    # table first (ONE multi-table TRUNCATE, no CASCADE — cascading outside the
    # engine's tables must be impossible). v0.81: TARGET_LOCAL tables are never
    # truncated and never loaded; `discard_audits:` must be passed to replace a
    # target that holds its own human audit verdicts.
    def import(path, force: false, discard_audits: false)
      conn     = ActiveRecord::Base.connection
      manifest = read_manifest(path)
      assert_compatible!(conn, manifest)
      started_at = Time.current
      assert_importable!(conn, force: force, discard_audits: discard_audits)

      # A host app may cap its Rails connections with a statement_timeout
      # (HSDL: 60s on staging/prod). A multi-million-row binary COPY is a
      # single statement and legitimately exceeds any web-tier cap, so the
      # importer owns its timeout envelope for this session.
      without_statement_timeout(conn) do
        importable_tables(manifest).each do |t|
          import_table(path, t, columns: manifest.dig("tables", t, "columns"), skip_guard: true)
        end
      end
      log "import: complete — #{summary_line(manifest)}"
      unless manifest["tables"].key?("enliterator_measures")
        log "import: the condition register was not imported (by design — it must describe " \
            "THIS host's files). Run `bin/rails enliterator:survey` for an honest local register."
      end
      log "import: note — the first heartbeat here may carry a source_change wave (this host's " \
          "records may genuinely differ from the ones the imported visits read)."
      # v0.90: this database is now a copy — record where it came from.
      record_import!(manifest, started_at: started_at)
      # v0.86: the import replaced every claim, so the edge indexes are cold.
      warmed = Enliterator::Atlas.warm!.values
      log "import: atlas warm: #{warmed.grep(Numeric).size} context(s), #{warmed.grep(String).size} failed"
      manifest
    end

    # One table — the maintenance-task entry point (the task iterates the
    # manifest's tables so its UI shows per-table progress). The empty-target
    # guard is the CALLER's job when importing piecemeal (skip_guard).
    #
    # `columns:` is the MANIFEST's list for this table — the COPY column list
    # on both export and import. Binary COPY is positional, and the physical
    # column order of a migration-built database differs from a
    # schema.rb-built one (the dry run caught this on real data): an explicit
    # column list makes the archive order-independent.
    def import_table(path, table, columns: nil, skip_guard: false)
      # v0.81: the per-table entry point is guarded too — a host task that
      # iterates an OLDER archive's manifest must not load another
      # deployment's desk history. Skipped by name, never silently.
      if TARGET_LOCAL.include?(table)
        log "import: #{table} skipped — target-local (this deployment's own desk history stays)"
        return 0
      end
      conn = ActiveRecord::Base.connection
      unless skip_guard
        manifest = read_manifest(path)
        assert_compatible!(conn, manifest)
        columns ||= manifest.dig("tables", table, "columns")
      end
      columns ||= read_manifest(path).dig("tables", table, "columns")
      raise ArgumentError, "#{table}: not in the archive manifest" unless columns

      rows = 0
      without_statement_timeout(conn) do
        each_entry(path) do |entry|
          next unless entry.full_name == "#{table}.bin.gz"
          gz = Zlib::GzipReader.new(StringIO.new(entry.read))
          rc = conn.raw_connection
          cols = columns.map { |c| conn.quote_column_name(c) }.join(", ")
          rc.copy_data("COPY #{conn.quote_table_name(table)} (#{cols}) FROM STDIN (FORMAT binary)") do
            while (chunk = gz.read(65_536))
              rc.put_copy_data(chunk)
            end
          end
          rows = conn.select_value("SELECT COUNT(*) FROM #{table}").to_i
        end
      end
      reset_sequence(conn, table)
      log "import: #{table} → #{rows} rows"
      rows
    end

    # Lift the session's statement_timeout for the duration of a bulk COPY,
    # restoring the prior value after (nested calls are no-op re-entries: the
    # inner lift sees "0" and restores "0"). Session-scoped, not LOCAL — the
    # COPY stream is not inside a wrapping transaction.
    def without_statement_timeout(conn)
      prior = conn.select_value("SHOW statement_timeout")
      conn.execute("SET statement_timeout = 0")
      yield
    ensure
      conn.execute("SET statement_timeout = #{conn.quote(prior)}") if prior
    end

    def read_manifest(path)
      manifest = nil
      each_entry(path) do |entry|
        manifest = JSON.parse(entry.read) if entry.full_name == MANIFEST
        break if manifest
      end
      raise ArgumentError, "#{path}: no #{MANIFEST} found — not an enliteration archive" unless manifest
      manifest
    end

    # ---- guards ------------------------------------------------------------

    # The archive's column SET must match the target's — COPY carries an
    # explicit column list, so physical ORDER is free to differ (a
    # schema.rb-built database orders columns differently than a
    # migration-built one), but a missing/extra column is version skew and
    # must abort by name, never load crooked data.
    def assert_compatible!(conn, manifest)
      manifest["tables"].each do |t, info|
        unless conn.table_exists?(t)
          raise ArgumentError, "archive has #{t} but this database does not — " \
                               "engine version skew (run the engine migrations first)"
        end
        target = conn.columns(t).map(&:name)
        next if target.sort == info["columns"].sort
        raise ArgumentError, "#{t}: column mismatch between archive and this database " \
                             "(archive: #{info['columns'].sort.join(',')} | here: #{target.sort.join(',')}) — " \
                             "engine version skew"
      end
    end

    def assert_importable!(conn, force: false, discard_audits: false)
      counts = transferable_tables(conn).each_with_object({}) do |t, h|
        n = conn.select_value("SELECT COUNT(*) FROM #{t}").to_i
        h[t] = n if n.positive?
      end
      if counts.any? && !force
        raise ArgumentError, "target is not empty (#{counts.map { |t, n| "#{t}: #{n}" }.join(', ')}) — " \
                             "pass force to truncate and replace"
      end
      return if counts.empty?

      # v0.90: only verdicts filed HERE count — those created after this
      # database's last recorded import. Verdicts that arrived WITH an import
      # came from the source and go back in with the next one (HSDL prod's 45
      # were dev's own; v0.81 refused over them). No recorded import ⇒ count
      # them all, as v0.81 did.
      since = Enliterator::LineageEvent.last_import&.created_at
      human = if counts.key?("enliterator_audits")
                Enliterator::CurationTransfer.made_here(Enliterator::Audit.human).count
              else
                0
              end
      # A person also rules without a verdict: from a console, through the charter, in a
      # host's import. A correction from the review page counts once, as its verdict.
      rulings = counts.key?("enliterator_claims") ? Enliterator::CurationTransfer.unaudited_rulings : Enliterator::Claim.none
      rulings = Enliterator::CurationTransfer.made_here(rulings)
      at_risk = { "human audit verdict(s)" => human, "ruling(s) of a person without a verdict" => rulings.count }
                  .filter_map { |what, n| "#{n} #{what}" if n.positive? }.join(" and ")
      if at_risk.present? && !discard_audits
        raise TargetCurationAtRisk,
              "target holds #{at_risk}#{since ? " filed since its last import (#{since.to_date.iso8601})" : ''} " \
              "that a replace would discard — " \
              "they ride the claims they judge, so they cannot be kept across a replace. " \
              "Export them first if they matter (rake enliterator:export_curation), then pass discard_audits (DISCARD_AUDITS=1) to proceed"
      end
      log "import: FORCE — truncating #{counts.keys.size} non-empty enliterator table(s)" \
          "#{at_risk.present? ? " (discarding #{at_risk}, as requested)" : ''}; " \
          "target-local tables kept: #{(TARGET_LOCAL & engine_tables(conn)).join(', ').presence || 'none'}"
      conn.execute("TRUNCATE #{transferable_tables(conn).join(', ')} RESTART IDENTITY")
    end

    # v0.90: record that this database now holds an imported enliteration. The
    # engine's `import` calls it; a host importing table by table (HSDL's
    # maintenance task) calls it once the last table is in, with the time it began:
    # what a person decides here while it loads came after the import, not with it.
    def record_import!(manifest, started_at: Time.current)
      event = Enliterator::LineageEvent.record_import!(manifest, started_at)
      log "import: lineage — this deployment is now a copy of #{event.source_label || 'an unlabelled source'}" if event
      event
    end

    # v0.81: the manifest's tables in FK-safe load order, minus target-local
    # ones (an older archive may still carry them). Host tasks that load
    # table-by-table should iterate THIS rather than the raw manifest.
    def importable_tables(manifest)
      (manifest["tables"].keys - TARGET_LOCAL).sort_by { |t| [ TABLE_ORDER.index(t) || 99, t ] }
    end

    # ---- internals ---------------------------------------------------------

    def exportable_tables(conn, measures:)
      tables = transferable_tables(conn)
      tables -= [ "enliterator_measures" ] unless measures
      # Known order first; any future engine table not yet listed still ships
      # (appended, logged) rather than silently dropped.
      (TABLE_ORDER & tables) + (tables - TABLE_ORDER).sort.each { |t| log "export: #{t} not in TABLE_ORDER — appended last" }
    end

    def engine_tables(conn)
      conn.tables.grep(/\Aenliterator_/).sort
    end

    # v0.81: what an archive moves between deployments — every engine table
    # except the target-local ones.
    def transferable_tables(conn)
      engine_tables(conn) - TARGET_LOCAL
    end

    def dump_table(conn, table)
      out  = StringIO.new
      gz   = Zlib::GzipWriter.new(out)
      rc   = conn.raw_connection
      cols = conn.columns(table).map { |c| conn.quote_column_name(c.name) }.join(", ")
      rc.copy_data("COPY #{conn.quote_table_name(table)} (#{cols}) TO STDOUT (FORMAT binary)") do
        while (chunk = rc.get_copy_data)
          gz.write(chunk)
        end
      end
      gz.finish
      out.string
    end

    def each_entry(path)
      File.open(path, "rb") do |file|
        Gem::Package::TarReader.new(file) do |tar|
          tar.each { |entry| yield entry }
        end
      end
    end

    def reset_sequence(conn, table)
      seq = conn.select_value("SELECT pg_get_serial_sequence('#{table}', 'id')")
      return unless seq
      conn.execute("SELECT setval('#{seq}', COALESCE((SELECT MAX(id) FROM #{table}), 0) + 1, false)")
    end

    def summary_line(manifest)
      manifest["tables"].map { |t, i| "#{t.sub('enliterator_', '')} #{i['rows']}" }.join(" · ")
    end

    def log(msg)
      Enliterator.logger&.info("[enliterator:portability] #{msg}")
    end
  end
end
