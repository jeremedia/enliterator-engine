# frozen_string_literal: true

require "json"
require "digest"

module Enliterator
  # v0.89 — CARRY CURATION HOME. An enliteration moves one way (Portability:
  # export from the authoring host, full-replace import on the target). Human
  # curation filed on the TARGET — /review verdicts, corrections, retractions —
  # would die at the next import (v0.81 refuses rather than discard). This
  # carries it back to the authoring host, so the next export brings it home.
  #
  #   target:    rake enliterator:export_curation FILE=curation.json
  #   authoring: rake enliterator:import_curation FILE=curation.json          # dry run: the plan
  #              rake enliterator:import_curation FILE=curation.json APPLY=1  # write it
  #
  # A verdict re-attaches only to the SAME claim: same id with the same record,
  # key and value — or, failing the id, a claim of that record and key whose
  # value matches (ids diverge once both sides mint). A correction or
  # retraction is re-minted only if that claim is still live here; if the
  # authoring host re-tended it since, the verdict is still recorded (it was
  # true of that claim) and the correction is REPORTED for a human decision —
  # never replayed onto a successor it never saw. Nothing is guessed: every
  # row lands in exactly one outcome bucket.
  #
  # Where a person's decision stands here and it isn't the claim that was corrected,
  # nothing is written, not even the verdict: it was about another claim. The
  # correction is reported at every run until somebody has settled it.
  #
  # A person also rules without a verdict: with correct_claim! or adjudicate_absent! on a
  # console, through the charter, or in a host's import. Such rulings travel in the same
  # file. One is made again only where what it replaced still stands, or where nothing
  # stood and nothing does; otherwise it is reported and held. A person's decision that
  # stands here gives way only if the ruling replaced that very decision: the same value
  # decided anew is a disagreement, and a person settles it.
  #
  # A copy sends only what was decided on it, since its last import. What the import
  # brought was decided here, and may have been taken back since.
  module CurationTransfer
    FORMAT = "enliterator-curation/1"
    # With rulings in it. An engine that knows only /1 refuses the file; it would not
    # have mentioned them.
    FORMAT_WITH_RULINGS = "enliterator-curation/2"

    module_function

    def export(path)
      audits = made_here(Enliterator::Audit.human).includes(:claim, :corrected_claim).order(:created_at).map do |a|
        {
          "id" => a.id, "claim_id" => a.claim_id, "verdict" => a.verdict, "rationale" => a.rationale,
          "auditor" => a.auditor, "created_at" => a.created_at.utc.iso8601(6),
          "claim" => fingerprint(a.claim),
          "correction" => correction_of(a)
        }
      end
      rulings = made_here(unaudited_rulings).includes(:context).order(:created_at, :id).map { |c| ruling_row(c) }
      payload = { "format" => rulings.any? ? FORMAT_WITH_RULINGS : FORMAT,
                  "exported_at" => Time.current.utc.iso8601, "audits" => audits }
      payload["rulings"] = rulings if rulings.any?
      File.write(path, JSON.pretty_generate(payload))
      audits.size + rulings.size
    end

    # Of these audits or claims, those made since this database's last import. All of
    # them where nothing was ever imported.
    def made_here(scope)
      since = Enliterator::LineageEvent.last_import&.created_at
      since ? scope.where(scope.klass.arel_table[:created_at].gt(since)) : scope
    end

    # Rulings that stand and that no verdict accounts for.
    def unaudited_rulings
      Enliterator::Claim.rulings.where.not(
        id: Enliterator::Audit.human.where.not(corrected_claim_id: nil).select(:corrected_claim_id)
      )
    end

    # Returns { counts:, rows: } — rows carry one outcome each:
    #   attach            verdict re-attached (plain)
    #   attach_correction verdict re-attached + correction/retraction re-minted
    #   correction_held   verdict re-attached; the claim was re-tended here, so
    #                     the correction needs a human decision (reported). Or a
    #                     person has decided here too: reported, nothing written
    #   already_present   an identical human verdict is already here
    #   unmatched         no claim here matches — reported, nothing written
    # and for a ruling without a verdict: already_present, unmatched, or
    #   rule              the ruling is made here
    #   ruling_held       something else stands here by now, or nothing does any more,
    #                     so it needs a human decision (reported)
    # A held row can carry a reason:. Where a correction of a marked key takes other locked
    # claims with it, its row names them (replaces_locked:).
    def import(path, apply: false)
      payload = JSON.parse(File.read(path))
      unless Enliterator.curation_writes?
        raise ArgumentError, "#{Enliterator.curation_refusal} If this is the authoring deployment after all (an old import, " \
                             "a restored backup), say so: rake enliterator:declare_authority NOTE=\"why\", or config.curation_writes = true"
      end
      raise ArgumentError, "not an #{FORMAT} file" unless [ FORMAT, FORMAT_WITH_RULINGS ].include?(payload["format"])

      rows   = []
      minted = []   # claims here that decisions in this file have made, now or in an earlier
                    # run: a later decision in the file may replace them
      Enliterator::Audit.transaction do
        payload["audits"].each do |a|
          rows << in_turn(a["claim"], apply) { plan_and_apply(a, apply: apply, minted: minted) }
        end
        Array(payload["rulings"]).each do |r|
          rows << in_turn(r["claim"], apply) { plan_and_rule(r, apply: apply, minted: minted) }
        end
        raise ActiveRecord::Rollback unless apply
      end
      { counts: rows.map { |r| r[:outcome] }.tally, rows: rows }
    end

    # ---- internals ------------------------------------------------------

    # Takes the lock on the record's claims before the look at what stands, or a person
    # could decide between the look and the writing and be overwritten. It is held to the
    # end of the import. A dry run writes nothing and takes none.
    def in_turn(fp, apply, &block)
      record = apply && record_of(fp)
      record ? record.with_claims_lock(&block) : block.call
    end

    def record_of(fp)
      klass = fp.presence && fp["tendable_type"].safe_constantize
      klass && klass.find_by(klass.primary_key => fp["tendable_id"])
    end

    def fingerprint(claim)
      return nil unless claim

      { "tendable_type" => claim.tendable_type, "tendable_id" => claim.tendable_id.to_s,
        "key" => claim.key, "value_digest" => value_digest(claim.value),
        "context_key" => claim.context&.key, "created_at" => time_of(claim) }
    end

    def time_of(claim) = claim.created_at.utc.iso8601(6)

    def ruling_row(claim)
      { "claim_id" => claim.id, "claim" => fingerprint(claim), "replaced" => replaced_by(claim),
        "ruling" => { "kind" => Enliterator::Claim.blank_value?(claim.value) ? "retract" : "correct",
                      "value" => claim.value, "attributed_to" => claim.attributed_to } }
    end

    # The claims that stood before it, back to the first: a later ruling also covers what
    # an earlier one replaced.
    def replaced_by(claim)
      found, ids = [], [ claim.id ]
      while (before = Enliterator::Claim.where(superseded_by_id: ids).to_a).any?
        found.concat(before.map { |c| identity(c) })
        ids = before.map(&:id)
      end
      found
    end

    # An id alone can mean two claims, once both sides make their own.
    def identity(claim)
      { "claim_id" => claim.id, "created_at" => time_of(claim), "value_digest" => value_digest(claim.value) }
    end

    def plan_and_rule(r, apply:, minted:)
      fp, ruling = r["claim"], r["ruling"]
      row = { prod_claim_id: r["claim_id"], key: fp["key"], verdict: ruling["kind"],
              record: "#{fp['tendable_type']}/#{fp['tendable_id']}" }
      record  = record_of(fp)
      context = fp["context_key"] && Enliterator::Context.find_by(key: fp["context_key"])
      return row.merge(outcome: "unmatched") if record.nil? || (fp["context_key"] && context.nil?)

      standing = record.enliterator_claims.live.where(key: fp["key"], context_id: context&.id).order(id: :desc).to_a
      if standing.any? { |c| c.human_authored? && value_digest(c.value) == fp["value_digest"] }
        return row.merge(outcome: "already_present")
      end

      # A model's claim may have been read again, so its value is enough.
      replaced = lambda do |c|
        next r["replaced"].any? { |old| old["value_digest"] == value_digest(c.value) } unless c.human_authored?
        minted.include?(c.id) || r["replaced"].include?(identity(c))
      end
      wrong   = standing.find(&replaced)
      decided = standing.any? { |c| c.human_authored? && !replaced.call(c) }
      if decided || (wrong.nil? && (standing.any? || r["replaced"].any?))
        return row.merge(outcome: "ruling_held", held_correction: ruling)
      end

      by_value = ruling["kind"] != "retract" || wrong&.locked   # rule! writes it with correct_claim!
      marked   = Enliterator::Vocabulary.holding_for(fp["key"], context: context)
      if by_value && !marked && rejected(standing, r["replaced"]) > 1
        return row.merge(outcome: "ruling_held", held_correction: ruling, reason: ONE_OF_SEVERAL)
      end

      row[:replaces_locked] = locked_beside(standing, wrong) if by_value && marked
      minted << rule!(record, fp["key"], context, wrong, ruling).id if apply
      row.merge(outcome: "rule", claim_id: wrong&.id)
    end

    ONE_OF_SEVERAL = "it replaced several values that stand here, and without keys_hold only one would go"

    # How many of the claims it replaced still stand here, by value.
    def rejected(standing, replaced)
      left = Array(replaced).map { |old| old["value_digest"] }
      standing.count { |c| (i = left.index(value_digest(c.value))) && left.delete_at(i) }
    end

    # A correction of a marked key also takes these, a host's facts among them.
    def locked_beside(standing, wrong)
      (standing - [ wrong ]).select(&:locked).map { |c| { claim_id: c.id, value: c.value, attributed_to: c.attributed_to } }
    end

    def rule!(record, key, context, wrong, ruling)
      note = person_note(ruling)
      if ruling["kind"] == "retract" && !wrong&.locked
        record.adjudicate_absent!(wrong, key: key, context: context, note: note)
      elsif wrong
        record.correct_claim!(wrong, value: ruling["value"], note: note)
      else
        record.assert_claim!(key: key, value: ruling["value"], context: context, attributed_to: ruling["attributed_to"])
      end
    end

    def person_note(corr) = corr["attributed_to"].to_s.delete_prefix("human").delete_prefix(":").presence

    def value_digest(value) = Digest::MD5.hexdigest(JSON.generate(value))

    def correction_of(audit)
      fresh = audit.corrected_claim
      return nil unless fresh

      { "kind" => Enliterator::Claim.blank_value?(fresh.value) ? "retract" : "correct",
        "value" => fresh.value, "attributed_to" => fresh.attributed_to, "replaced" => replaced_by(fresh) }
    end

    def plan_and_apply(a, apply:, minted:)
      fp    = a["claim"] || {}
      claim = match_claim(a["claim_id"], fp)
      base  = { prod_audit_id: a["id"], prod_claim_id: a["claim_id"], key: fp["key"],
                record: "#{fp['tendable_type']}/#{fp['tendable_id']}", verdict: a["verdict"] }
      return base.merge(outcome: "unmatched") unless claim

      at = Time.iso8601(a["created_at"])
      present = Enliterator::Audit.human.where(claim_id: claim.id, verdict: a["verdict"])
                                  .find_by(created_at: (at - 1)..(at + 1))
      if present
        minted << present.corrected_claim_id if present.corrected_claim_id
        return base.merge(outcome: "already_present", claim_id: claim.id)
      end

      corr = a["correction"]
      live = claim.superseded_by_id.nil? && claim.status != "superseded"
      if corr && live
        standing = standing_with(claim)
        held     = base.merge(outcome: "correction_held", claim_id: claim.id, held_correction: corr)
        return held if decided_here?(standing, a, minted)

        by_value = corr["kind"] != "retract"
        marked   = Enliterator::Vocabulary.holding_for(claim.key, context: claim.context)
        return held.merge(reason: ONE_OF_SEVERAL) if by_value && !marked && rejected(standing, corr["replaced"]) > 1

        base[:replaces_locked] = locked_beside(standing, claim) if by_value && marked
      end

      outcome =
        if corr.nil? then "attach"
        elsif live then "attach_correction"
        else "correction_held"
        end
      row = base.merge(outcome: outcome, claim_id: claim.id)
      row[:held_correction] = corr if outcome == "correction_held"
      return row unless apply

      fresh = replay_correction(claim, corr) if outcome == "attach_correction"
      minted << fresh.id if fresh
      Enliterator::Audit.create!(claim: claim, verdict: a["verdict"], rationale: a["rationale"],
                                 source: "human", auditor: a["auditor"], corrected_claim: fresh,
                                 created_at: at, updated_at: at)
      row
    end

    # Does a person's decision stand here that isn't the claim the correction is about?
    # Older files hold no time; there the id has to do.
    def decided_here?(standing, audit, minted)
      made  = audit["claim"]["created_at"]
      about = lambda do |c|
        minted.include?(c.id) || (made ? made == time_of(c) : c.id == audit["claim_id"])
      end
      standing.any? { |c| c.human_authored? && !about.call(c) }
    end

    # What stands for the claim's key, itself included.
    def standing_with(claim)
      Enliterator::Claim.live.where(tendable_type: claim.tendable_type, tendable_id: claim.tendable_id,
                                    key: claim.key, context_id: claim.context_id).to_a
    end

    # Same id and same fingerprint; else the record+key's claim whose value
    # matches (newest first). A context mismatch is not a match.
    def match_claim(id, fp)
      return nil if fp.blank?

      same = lambda do |c|
        c && c.tendable_type == fp["tendable_type"] && c.tendable_id.to_s == fp["tendable_id"] &&
          c.key == fp["key"] && value_digest(c.value) == fp["value_digest"] && c.context&.key == fp["context_key"]
      end
      by_id = Enliterator::Claim.find_by(id: id)
      return by_id if same.call(by_id)

      Enliterator::Claim.where(tendable_type: fp["tendable_type"], tendable_id: fp["tendable_id"], key: fp["key"])
                        .order(id: :desc).detect { |c| same.call(c) }
    end

    def replay_correction(claim, corr)
      note = person_note(corr)
      if corr["kind"] == "retract"
        claim.tendable.adjudicate_absent!(claim, key: claim.key, context: claim.context, note: note)
      else
        claim.tendable.correct_claim!(claim, value: corr["value"], note: note)
      end
    end
  end
end
