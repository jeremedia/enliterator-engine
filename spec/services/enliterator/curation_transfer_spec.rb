# frozen_string_literal: true

require "rails_helper"
require "rake"

# v0.89 — carry human curation filed on an import target back to the
# authoring host. Simulated in one database: export, wipe the human audits
# (as a target would lose them), import — dry run, then apply.
RSpec.describe Enliterator::CurationTransfer do
  let(:file) { Rails.root.join("tmp", "curation-#{SecureRandom.hex(4)}.json").to_s }
  after { FileUtils.rm_f(file) }

  def claim!(record, key:, value:)
    visit = record.enliterator_visits.create!(facet: "summary", status: "succeeded", applied: true, tier: "cheap")
    record.enliterator_claims.create!(key: key, value: value, status: "draft", confidence: 0.8, visit: visit)
  end

  def human!(claim, verdict, corrected: nil)
    Enliterator::Audit.create!(claim: claim, verdict: verdict, source: "human", auditor: "curator",
                               rationale: "checked", corrected_claim: corrected)
  end

  let(:w) { Widget.create!(title: "T", body: "b") }

  it "round-trips plain verdicts: dry run writes nothing, apply re-attaches with the original time" do
    c = claim!(w, key: "finding", value: "x")
    a = human!(c, "supported")
    stamp = a.created_at
    expect(described_class.export(file)).to eq(1)
    Enliterator::Audit.human.delete_all

    dry = described_class.import(file)
    expect(dry[:counts]).to eq("attach" => 1)
    expect(Enliterator::Audit.human.count).to eq(0)

    described_class.import(file, apply: true)
    back = Enliterator::Audit.human.sole
    expect(back).to have_attributes(claim_id: c.id, verdict: "supported", auditor: "curator", rationale: "checked")
    expect(back.created_at).to be_within(1).of(stamp)
    expect(described_class.import(file, apply: true)[:counts]).to eq("already_present" => 1)   # idempotent
  end

  it "re-mints a correction when the claim is still live here" do
    c = claim!(w, key: "finding", value: "wrong")
    fresh = w.correct_claim!(c, value: "right", note: "jr")
    human!(c, "contradicted", corrected: fresh)
    described_class.export(file)
    # Undo the correction locally, as the authoring host never saw it.
    Enliterator::Audit.human.delete_all
    c.update_columns(superseded_by_id: nil, status: "draft")
    fresh.delete

    out = described_class.import(file, apply: true)
    expect(out[:counts]).to eq("attach_correction" => 1)
    c.reload
    expect(c.superseded_by_id).to be_present
    successor = Enliterator::Claim.find(c.superseded_by_id)
    expect(successor).to have_attributes(value: "right", locked: true, attributed_to: "human:jr")
    expect(Enliterator::Audit.human.sole.corrected_claim_id).to eq(successor.id)
  end

  it "holds a correction whose claim was re-tended here — verdict recorded, correction reported" do
    c = claim!(w, key: "finding", value: "wrong")
    fresh = w.correct_claim!(c, value: "right")
    human!(c, "contradicted", corrected: fresh)
    described_class.export(file)
    Enliterator::Audit.human.delete_all
    # Here, a re-tend superseded the claim with something else entirely.
    c.update_columns(superseded_by_id: nil, status: "draft")
    fresh.delete
    retend = claim!(w, key: "finding", value: "re-tended")
    c.supersede!(retend)

    out = described_class.import(file, apply: true)
    expect(out[:counts]).to eq("correction_held" => 1)
    expect(out[:rows].first[:held_correction]).to include("kind" => "correct", "value" => "right")
    expect(Enliterator::Audit.human.sole.corrected_claim_id).to be_nil
    expect(retend.reload.superseded_by_id).to be_nil            # the successor is untouched
  end

  it "re-mints a retraction as an adjudicated absence" do
    c = claim!(w, key: "advisor", value: "Nobody")
    blank = w.adjudicate_absent!(c, key: "advisor", context: nil, note: nil)
    human!(c, "unsupported", corrected: blank)
    described_class.export(file)
    Enliterator::Audit.human.delete_all
    c.update_columns(superseded_by_id: nil, status: "draft")
    blank.delete

    expect(described_class.import(file, apply: true)[:counts]).to eq("attach_correction" => 1)
    expect(Enliterator::Claim.blank_value?(Enliterator::Claim.find(c.reload.superseded_by_id).value)).to be(true)
  end

  it "a claim that doesn't match here is reported, nothing written" do
    c = claim!(w, key: "finding", value: "x")
    human!(c, "supported")
    described_class.export(file)
    Enliterator::Audit.human.delete_all
    c.update_columns(value: "different now")

    expect(described_class.import(file, apply: true)[:counts]).to eq("unmatched" => 1)
    expect(Enliterator::Audit.human.count).to eq(0)
  end

  it "matches by fingerprint when the id has moved" do
    c = claim!(w, key: "finding", value: "x")
    human!(c, "supported")
    described_class.export(file)
    Enliterator::Audit.human.delete_all
    data = JSON.parse(File.read(file))
    data["audits"].first["claim_id"] = 9_999_999
    File.write(file, JSON.generate(data))

    expect(described_class.import(file, apply: true)[:counts]).to eq("attach" => 1)
    expect(Enliterator::Audit.human.sole.claim_id).to eq(c.id)
  end

  # The correction was decided about one claim. A person's decision that stands here gives
  # way only if it is that claim.
  describe "a correction, where a person has decided here" do
    # On the copy, J's decision was corrected on the review page.
    def corrected_on_the_copy!
      told  = w.assert_claim!(key: "finding", value: "A", attributed_to: "human:J")
      fresh = w.correct_claim!(told, value: "B", note: "K")
      human!(told, "contradicted", corrected: fresh)
      described_class.export(file)
      Enliterator::Audit.human.delete_all
      told.update_columns(superseded_by_id: nil, status: "verified")
      fresh.delete
      told
    end

    def import! = described_class.import(file, apply: true)

    it "replaces that very decision" do
      told = corrected_on_the_copy!
      expect(import![:counts]).to eq("attach_correction" => 1)
      expect(w.enliterator_claims.live.sole).to have_attributes(value: "B", attributed_to: "human:K")
      expect(Enliterator::Audit.human.sole.claim_id).to eq(told.id)
    end

    it "is held if the same value was decided anew, and says so again at the next run" do
      corrected_on_the_copy!.delete
      anew = w.assert_claim!(key: "finding", value: "A", attributed_to: "human:J")
      2.times do
        out = import!
        expect(out[:counts]).to eq("correction_held" => 1)
        expect(out[:rows].sole[:held_correction]).to include("value" => "B", "attributed_to" => "human:K")
      end
      expect(w.enliterator_claims.live).to eq([ anew ])
      expect(Enliterator::Audit.human).to be_empty   # the verdict was about another claim
    end

    it "is held if that decision has the other claim's number too" do
      corrected_on_the_copy!.update_columns(created_at: 1.minute.from_now)
      expect(import![:counts]).to eq("correction_held" => 1)
    end

    it "is held if another person's decision stands beside the claim" do
      c = claim!(w, key: "finding", value: "wrong")
      fresh = w.correct_claim!(c, value: "right")
      human!(c, "contradicted", corrected: fresh)
      described_class.export(file)
      Enliterator::Audit.human.delete_all
      c.update_columns(superseded_by_id: nil, status: "draft")
      fresh.delete
      beside = claim!(w, key: "finding", value: "K's").tap { |x| x.update!(attributed_to: "human:K", locked: true) }
      expect(import![:counts]).to eq("correction_held" => 1)
      expect(w.enliterator_claims.live).to contain_exactly(c, beside)
    end

    it "replaces what an earlier decision of the same copy has made here, in a later run too" do
      # Home: "wrong". The copy corrects it to B and sends that; then it corrects B to C.
      c = claim!(w, key: "finding", value: "wrong")
      b = w.correct_claim!(c, value: "B", note: "K")
      human!(c, "contradicted", corrected: b)
      described_class.export(file)
      once = File.read(file)
      human!(b, "contradicted", corrected: w.correct_claim!(b, value: "C", note: "K"))
      described_class.export(file)
      twice = File.read(file)
      Enliterator::Audit.human.delete_all
      w.enliterator_claims.live.sole.then { |last| b.update_columns(superseded_by_id: nil); last.delete }
      c.update_columns(superseded_by_id: nil, status: "draft")
      b.delete

      File.write(file, once)
      expect(import![:counts]).to eq("attach_correction" => 1)
      File.write(file, twice)
      expect(import![:counts]).to eq("already_present" => 1, "attach_correction" => 1)
      expect(w.enliterator_claims.live.map(&:value)).to eq([ "C" ])
    end

    it "isn't held for a model's claim beside it, or a person's decision in another context" do
      told = corrected_on_the_copy!
      claim!(w, key: "finding", value: "read")
      w.assert_claim!(key: "finding", value: "K's", attributed_to: "human:K", context: Enliterator::Context.create!(key: "c", name: "C"))
      expect(import![:counts]).to eq("attach_correction" => 1)
      expect(told.reload.superseded_by.value).to eq("B")
    end

    it "is held with its verdict if a person has replaced that very claim here" do
      told = corrected_on_the_copy!
      w.correct_claim!(told, value: "J's next", note: "J")
      expect(import![:counts]).to eq("correction_held" => 1)
      expect(Enliterator::Audit.human.sole).to have_attributes(claim_id: told.id, corrected_claim_id: nil)
    end

    it "a verdict alone goes to the claim with that value, also a person's" do
      told = w.assert_claim!(key: "finding", value: "A", attributed_to: "human:J")
      human!(told, "supported")
      described_class.export(file)
      Enliterator::Audit.human.delete_all
      told.delete
      anew = w.assert_claim!(key: "finding", value: "A", attributed_to: "human:J")
      expect(import![:counts]).to eq("attach" => 1, "already_present" => 1)   # the verdict, and J's word itself
      expect(Enliterator::Audit.human.sole.claim_id).to eq(anew.id)
    end

    it "goes by the number in a file from before, which holds no time" do
      told = corrected_on_the_copy!
      data = JSON.parse(File.read(file))
      data["audits"].sole["claim"].delete("created_at")
      File.write(file, JSON.generate(data))
      expect(described_class.import(file)[:counts]).to eq("attach_correction" => 1)
      told.delete
      w.assert_claim!(key: "finding", value: "A", attributed_to: "human:J")
      expect(import![:counts]).to eq("correction_held" => 1)
    end
  end

  it "takes no curation in on a copy, where the next import would drop it" do
    human!(claim!(w, key: "finding", value: "x"), "supported")
    described_class.export(file)
    Enliterator::LineageEvent.create!(kind: "import", source_label: "source", created_at: Time.current)
    [ true, false ].each { |apply| expect { described_class.import(file, apply: apply) }.to raise_error(ArgumentError, /copy.*enliterator:declare_authority NOTE=.*curation_writes = true/) }
    Enliterator::LineageEvent.create!(kind: "authority", created_at: Time.current)
    expect(described_class.import(file)[:counts]).to eq("already_present" => 1)
  end

  # Rulings a person made without a verdict on the review page.
  describe "rulings without a verdict" do
    let(:context) { Enliterator::Context.create!(key: "c", name: "C") }

    def live(key = "finding", context: nil) = w.enliterator_claims.live.where(key: key, context: context).to_a

    # What the authoring host has: the state before the person ruled.
    def undo!(*rulings)
      Enliterator::Claim.where(superseded_by_id: rulings.map(&:id)).update_all(superseded_by_id: nil, status: "draft")
      Enliterator::Claim.where(id: rulings.map(&:id)).delete_all
    end

    def outcomes(apply: true) = described_class.import(file, apply: apply)[:counts]

    it "carries a correction home, with the person's name" do
      c = claim!(w, key: "finding", value: "wrong")
      ruling = w.correct_claim!(c, value: "right", note: "J")
      expect(described_class.export(file)).to eq(1)
      undo!(ruling)

      expect(outcomes(apply: false)).to eq("rule" => 1)
      expect(live).to eq([ c ])
      expect(outcomes).to eq("rule" => 1)
      expect(live.sole).to have_attributes(value: "right", locked: true, status: "verified", attributed_to: "human:J")
      expect(c.reload.superseded_by_id).to eq(live.sole.id)
      expect(outcomes).to eq("already_present" => 1)
    end

    it "carries a ruling that there is no value, and one made where nothing stood" do
      c = claim!(w, key: "finding", value: "wrong")
      blank = w.adjudicate_absent!(c, key: "finding")
      told  = w.assert_claim!(key: "origin", value: { "place" => "x" }, attributed_to: "human:K", context: context)
      expect(described_class.export(file)).to eq(2)
      undo!(blank, told)

      expect(outcomes).to eq("rule" => 2)
      expect(live.sole).to have_attributes(value: "", locked: true, attributed_to: "human")
      expect(live("origin", context: context).sole).to have_attributes(value: { "place" => "x" }, attributed_to: "human:K")
    end

    it "carries the last of several rulings, over what the first one replaced" do
      c = claim!(w, key: "finding", value: "wrong")
      first  = w.correct_claim!(c, value: "better")
      second = w.correct_claim!(first, value: "best")
      described_class.export(file)
      undo!(second)
      undo!(first)
      expect(outcomes).to eq("rule" => 1)
      expect(live.map(&:value)).to eq([ "best" ])
    end

    it "carries one that followed a correction from the review page" do
      c = claim!(w, key: "finding", value: "wrong")
      first = w.correct_claim!(c, value: "better")
      human!(c, "contradicted", corrected: first)
      second = w.correct_claim!(first, value: "best")
      expect(described_class.export(file)).to eq(2)
      Enliterator::Audit.human.delete_all
      undo!(second)
      undo!(first)
      expect(outcomes).to eq("attach_correction" => 1, "rule" => 1)
      expect(live.map(&:value)).to eq([ "best" ])
    end

    it "holds one when something else stands here by now, and writes nothing" do
      { "another reading" => -> { claim!(w, key: "finding", value: "read again") },
        "another person"  => -> { w.assert_claim!(key: "finding", value: "K's", attributed_to: "human:K") } }.each_value do |now|
        w.enliterator_claims.update_all(status: "superseded")
        c = claim!(w, key: "finding", value: "wrong")
        ruling = w.correct_claim!(c, value: "right", note: "J")
        described_class.export(file)
        undo!(ruling)
        c.reload.update!(status: "superseded")
        standing = now.call

        out = described_class.import(file, apply: true)
        expect(out[:counts]).to eq("ruling_held" => 1)
        expect(out[:rows].sole[:held_correction]).to include("kind" => "correct", "value" => "right", "attributed_to" => "human:J")
        expect(live).to eq([ standing ])
      end
    end

    it "holds one made where nothing stood, if something stands here by now" do
      ruling = w.assert_claim!(key: "finding", value: "right", attributed_to: "human")
      described_class.export(file)
      undo!(ruling)
      standing = claim!(w, key: "finding", value: "read since")
      expect(outcomes).to eq("ruling_held" => 1)
      expect(live).to eq([ standing ])
    end

    it "holds one whose claim is gone here, and reports one whose record or context is" do
      c = claim!(w, key: "finding", value: "wrong")
      ruling = w.correct_claim!(c, value: "right")
      told   = w.assert_claim!(key: "origin", value: "x", attributed_to: "human", context: context)
      gone   = Widget.create!(title: "gone", body: "b")
      gone.assert_claim!(key: "origin", value: "x", attributed_to: "human")
      described_class.export(file)
      undo!(ruling, told)
      c.reload.update!(status: "superseded")
      gone.destroy!
      context.destroy!
      expect(outcomes).to eq("ruling_held" => 1, "unmatched" => 2)
      expect(w.enliterator_claims.live).to be_empty
    end

    it "leaves out a host's facts and rulings that no longer stand" do
      w.assert_claim!(key: "a", value: "x")
      w.assert_claim!(key: "b", value: "x", attributed_to: "human").update!(status: "superseded")
      expect(described_class.export(file)).to eq(0)
    end

    it "marks a file with rulings, so that an older engine refuses it and doesn't drop them" do
      human!(claim!(w, key: "finding", value: "x"), "supported")
      described_class.export(file)
      plain = JSON.parse(File.read(file))
      expect(plain["format"]).to eq("enliterator-curation/1")
      expect(plain).not_to have_key("rulings")

      w.assert_claim!(key: "b", value: "x", attributed_to: "human")
      described_class.export(file)
      expect(JSON.parse(File.read(file))["format"]).to eq("enliterator-curation/2")
      File.write(file, { format: "enliterator-curation/3", audits: [] }.to_json)
      expect { described_class.import(file) }.to raise_error(ArgumentError, /curation/)
    end

    # What the last import brought was decided on the authoring host. It may have been
    # taken back there since, and must not come home as if it were news.
    describe "on a copy" do
      def imported!(at = 1.hour.ago) = Enliterator::LineageEvent.create!(kind: "import", source_label: "source", created_at: at)
      def at_home! = Enliterator::LineageEvent.delete_all
      def before_that!(*records) = records.each { |r| r.update_columns(created_at: 2.hours.ago) }

      it "leaves out what came with the last import: a trip without new decisions gives an empty file" do
        c     = claim!(w, key: "finding", value: "wrong")
        first = w.correct_claim!(c, value: "A", note: "J")
        told  = w.assert_claim!(key: "origin", value: "x", attributed_to: "human:J")
        audit = human!(c, "contradicted", corrected: first)
        before_that!(first, told, audit)
        expect(described_class.export(file)).to eq(2)
        imported!
        expect(described_class.export(file)).to eq(0)
      end

      it "doesn't bring back a decision that was taken back on the authoring host" do
        a = w.assert_claim!(key: "finding", value: "A", attributed_to: "human:J")
        b = w.correct_claim!(a, value: "B", note: "J")
        before_that!(a, b)
        imported!
        described_class.export(file)                          # the copy
        at_home!
        again = w.correct_claim!(b, value: "A", note: "J")
        expect(outcomes).to eq({})
        expect(live).to eq([ again ])
      end

      it "still sends what was decided on the copy, over what the import brought" do
        c = claim!(w, key: "finding", value: "wrong")
        before_that!(c)
        imported!
        human!(c, "supported")
        ruling = w.correct_claim!(c, value: "right", note: "K")
        expect(described_class.export(file)).to eq(2)
        Enliterator::Audit.human.delete_all
        undo!(ruling)
        at_home!
        expect(outcomes).to eq("attach" => 1, "rule" => 1)
        expect(live.map(&:value)).to eq([ "right" ])
      end
    end

    describe "where a person has decided here too" do
      it "holds one if the same value stands by a decision the other side never saw" do
        a = w.assert_claim!(key: "finding", value: "A", attributed_to: "human:J")
        b = w.correct_claim!(a, value: "B", note: "J")
        c = w.correct_claim!(b, value: "C", note: "K")
        described_class.export(file)
        undo!(c)
        again = w.correct_claim!(b.reload, value: "A", note: "J")
        out = described_class.import(file, apply: true)
        expect(out[:counts]).to eq("ruling_held" => 1)
        expect(live).to eq([ again ])
      end

      it "makes one over the very decision it replaced" do
        a = w.assert_claim!(key: "finding", value: "A", attributed_to: "human:J")
        b = w.correct_claim!(a, value: "B", note: "K")
        described_class.export(file)
        undo!(b)
        expect(outcomes).to eq("rule" => 1)
        expect(live.map(&:value)).to eq([ "B" ])
      end

      it "holds one if another decision has the same number and value here" do
        a = w.assert_claim!(key: "finding", value: "A", attributed_to: "human:J")
        ruling = w.correct_claim!(a, value: "B", note: "K")
        described_class.export(file)
        undo!(ruling)
        a.reload.update_columns(created_at: 1.minute.from_now)   # both sides count on from the same number
        expect(outcomes).to eq("ruling_held" => 1)
        expect(live).to eq([ a ])
      end

      it "makes one over the same value read again by a model" do
        c = claim!(w, key: "finding", value: "wrong")
        ruling = w.correct_claim!(c, value: "right")
        described_class.export(file)
        undo!(ruling)
        c.reload.supersede!(claim!(w, key: "finding", value: "wrong"))
        expect(outcomes).to eq("rule" => 1)
        expect(live.map(&:value)).to eq([ "right" ])
      end

      it "holds one if another person's decision stands beside what it replaced" do
        c = claim!(w, key: "finding", value: "wrong")
        ruling = w.correct_claim!(c, value: "right")
        described_class.export(file)
        undo!(ruling)
        beside = claim!(w, key: "finding", value: "K's").tap { |x| x.update!(attributed_to: "human:K", locked: true) }
        expect(outcomes).to eq("ruling_held" => 1)
        expect(live).to contain_exactly(c, beside)
      end
    end

    # For a marked key a correction replaces every live claim (correct_claim!), so nothing
    # but the check before it keeps a person's decision that stands here.
    describe "for a key that holds one value" do
      before do
        Enliterator.configure { |c| c.staffing = Enliterator::Staffing::Policy.new { keys_hold one: %w[finding] } }
      end

      let(:claims) { %w[wrong older].map { |value| claim!(w, key: "finding", value: value) } }

      it "one correction replaces all that it replaced on the copy" do
        ruling = w.correct_claim!(claims.first, value: "right")
        described_class.export(file)
        undo!(ruling)
        expect(live).to match_array(claims)
        expect(outcomes).to eq("rule" => 1)
        expect(live.map(&:value)).to eq([ "right" ])
      end

      it "so does one with its verdict" do
        ruling = w.correct_claim!(claims.first, value: "right")
        human!(claims.first, "contradicted", corrected: ruling)
        described_class.export(file)
        Enliterator::Audit.human.delete_all
        undo!(ruling)
        expect(outcomes).to eq("attach_correction" => 1)
        expect(live.map(&:value)).to eq([ "right" ])
      end

      it "another person's decision beside them stays, for a ruling and for a correction with its verdict" do
        [ false, true ].each do |with_verdict|
          Enliterator::Claim.delete_all
          claims = %w[wrong older].map { |value| claim!(w, key: "finding", value: value) }
          ruling = w.correct_claim!(claims.first, value: "right")
          human!(claims.first, "contradicted", corrected: ruling) if with_verdict
          described_class.export(file)
          Enliterator::Audit.human.delete_all
          undo!(ruling)
          beside = claim!(w, key: "finding", value: "K's").tap { |x| x.update!(attributed_to: "human:K", locked: true) }
          expect(outcomes).to eq((with_verdict ? "correction_held" : "ruling_held") => 1)
          expect(live).to contain_exactly(*claims, beside)
        end
      end
    end

    describe "where only the copy has marked the key" do
      def mark!(on)
        Enliterator.configure do |c|
          c.staffing = Enliterator::Staffing::Policy.new { keys_hold one: %w[finding] if on }
        end
      end

      # On the copy the person's word replaced both values. Here it would replace one.
      { "a ruling" => false, "a correction with its verdict" => true }.each do |what, with_verdict|
        it "holds #{what}, and says why" do
          a, b = %w[A B].map { |value| claim!(w, key: "finding", value: value) }
          mark!(true)
          ruling = w.correct_claim!(a, value: "right")
          human!(a, "contradicted", corrected: ruling) if with_verdict
          described_class.export(file)
          Enliterator::Audit.human.delete_all
          undo!(ruling)
          mark!(false)
          Rails.application.load_tasks unless Rake::Task.task_defined?("enliterator:import_curation")
          ENV["FILE"] = file
          task = Rake::Task["enliterator:import_curation"].tap(&:reenable)
          expect { task.invoke }.to output(/\(held: "right", by human; it replaced several values/).to_stdout
          2.times do
            row = described_class.import(file, apply: true)[:rows].sole
            expect(row[:outcome]).to end_with("_held")
            expect(row[:reason]).to match(/several values/)
          end
          expect(live).to contain_exactly(a, b)
          b.update!(status: "superseded")
          expect(outcomes.keys.sole).to eq(with_verdict ? "attach_correction" : "rule")
          expect(live.map(&:value)).to eq([ "right" ])
        ensure
          ENV.delete("FILE")
        end
      end

      it "makes a ruling that there is no value: that replaces them all in any case" do
        a, _b = %w[A B].map { |value| claim!(w, key: "finding", value: value) }
        blank = w.adjudicate_absent!(a, key: "finding")
        described_class.export(file)
        undo!(blank)
        expect(outcomes).to eq("rule" => 1)
        expect(live.map(&:value)).to eq([ "" ])
      end

      it "makes one that replaced a single value on the copy, where a duplicate stands" do
        a, b = Array.new(2) { claim!(w, key: "finding", value: "A") }
        ruling = w.correct_claim!(a, value: "right")
        described_class.export(file)
        undo!(ruling)
        expect(outcomes).to eq("rule" => 1)
        expect(live.map(&:value)).to contain_exactly("right", "A")
        expect([ a, b ].count { |c| c.reload.superseded_by_id }).to eq(1)
      end
    end

    it "names the locked claims a correction of a marked key takes with it, before and after" do
      Rails.application.load_tasks unless Rake::Task.task_defined?("enliterator:import_curation")
      Enliterator.configure { |c| c.staffing = Enliterator::Staffing::Policy.new { keys_hold one: %w[finding] } }
      [ false, true ].each do |with_verdict|
        Enliterator::Claim.delete_all
        c = claim!(w, key: "finding", value: "wrong")
        ruling = w.correct_claim!(c, value: "right")
        human!(c, "contradicted", corrected: ruling) if with_verdict
        described_class.export(file)
        Enliterator::Audit.human.delete_all
        undo!(ruling)
        claim!(w, key: "finding", value: "a reader's")
        fact = claim!(w, key: "finding", value: "a host's").tap { |x| x.update!(attributed_to: "host", locked: true) }
        [ nil, "1" ].each do |apply|
          ENV["FILE"], ENV["APPLY"] = file, apply
          task = Rake::Task["enliterator:import_curation"].tap(&:reenable)
          said = /^    also replaces the locked claim ##{fact.id}: "a host's", by host\n\z/
          expect { task.invoke }.to output(said).to_stdout
        end
        expect(live.map(&:value)).to eq([ "right" ])
      end
    ensure
      ENV.delete("FILE")
      ENV.delete("APPLY")
    end

    it "the task says what is held, and whose it is" do
      Rails.application.load_tasks unless Rake::Task.task_defined?("enliterator:import_curation")
      ruling = w.assert_claim!(key: "finding", value: "right", attributed_to: "human:K")
      described_class.export(file)
      undo!(ruling)
      claim!(w, key: "finding", value: "read since")
      ENV["FILE"] = file
      task = Rake::Task["enliterator:import_curation"].tap(&:reenable)
      expect { task.invoke }.to output(/ruling_held .*finding → correct \(held: "right", by human:K\)/).to_stdout

      data = JSON.parse(File.read(file))
      data["rulings"].sole["ruling"].update("kind" => "retract", "value" => "")
      File.write(file, JSON.generate(data))
      task.reenable
      expect { task.invoke }.to output(/finding → retract \(held: that there is no value, by human:K\)/).to_stdout
    ensure
      ENV.delete("FILE")
    end
  end
end

# Two connections, so these rows are committed for real and taken away again.
RSpec.describe Enliterator::CurationTransfer, "while a person decides on the same key" do
  self.use_transactional_tests = false

  let(:file) { Rails.root.join("tmp", "curation-#{SecureRandom.hex(4)}.json").to_s }
  let(:w)    { @widget = Widget.create!(title: "T", body: "b") }

  before do
    Enliterator.configure { |c| c.staffing = Enliterator::Staffing::Policy.new { keys_hold one: %w[finding] } }
  end

  after do
    @person&.join(20)
    FileUtils.rm_f(file)
    claims = Enliterator::Claim.where(tendable: @widget)
    Enliterator::Audit.where(claim_id: claims.select(:id)).delete_all
    claims.update_all(superseded_by_id: nil)
    [ Enliterator::Claim, Enliterator::Visit, Enliterator::Measure ].each { |m| m.where(tendable: @widget).delete_all }
    Widget.where(id: @widget.id).delete_all
  end

  # `older`: a duplicate stands beside the wrong claim. A person's assert_claim! takes the
  # newest one's place, so the wrong claim is still there to be corrected.
  def corrected_on_the_copy!(with_verdict, older)
    visit  = w.enliterator_visits.create!(facet: "summary", status: "succeeded", applied: true)
    wrong  = w.enliterator_claims.create!(key: "finding", value: "wrong", status: "draft", visit: visit)
    ruling = w.correct_claim!(wrong, value: "from the copy", note: "K")
    if with_verdict
      Enliterator::Audit.create!(claim: wrong, verdict: "contradicted", source: "human", auditor: "K", corrected_claim: ruling)
    end
    described_class.export(file)
    Enliterator::Audit.where(claim_id: wrong.id).delete_all
    wrong.update_columns(superseded_by_id: nil, status: "draft")
    ruling.delete
    w.enliterator_claims.create!(key: "finding", value: "beside", status: "draft", visit: visit) if older
  end

  def person(&block)
    @person = Thread.new { Widget.connection_pool.with_connection { block.call(Widget.find(@widget.id)) } }
    @person.report_on_exception = false
  end

  def decide!(record) = record.assert_claim!(key: "finding", value: "decided here", attributed_to: "human:J")

  def waiting? = Enliterator::Claim.uncached { Enliterator::Claim.connection.select_value("SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND NOT granted AND database = (SELECT oid FROM pg_database WHERE datname = current_database())") }.positive?

  def until_waiting
    40.times { return true if waiting?; sleep 0.05 }
    false
  end

  def live = Enliterator::Claim.live.where(tendable: @widget, key: "finding").map(&:value)

  { "a ruling" => [ false, "rule", "ruling_held" ],
    "a correction with its verdict" => [ true, "attach_correction", "correction_held" ] }.each do |what, (with_verdict, made, held)|
    [ false, true ].each do |older|
      describe "#{what}#{", with an old duplicate" if older}" do
        before { corrected_on_the_copy!(with_verdict, older) }

        it "isn't made over a person's decision that was being saved when the import began" do
          inside, go = Queue.new, Queue.new
          person do |record|
            record.with_claims_lock do
              decide!(record)
              inside << true
              go.pop
            end
          end
          inside.pop
          import = Thread.new { Widget.connection_pool.with_connection { described_class.import(file, apply: true) } }
          import.report_on_exception = false
          expect(until_waiting).to be(true)
          go << true
          counts = import.value[:counts]
          expect(live).to match_array([ "decided here", *("wrong" if older) ])
          expect(counts).to eq(held => 1)
        end

        # The lock is taken in a nested transaction and has to outlast it.
        it "lets a person who comes after the look wait for the whole import, and their decision stands" do
          waited = []
          writes = with_verdict ? :replay_correction : :rule!
          allow(described_class).to receive(writes).and_wrap_original do |original, *args|
            person { |record| decide!(record) }
            waited << until_waiting
            original.call(*args).tap { waited << waiting? }
          end
          expect(described_class.import(file, apply: true)[:counts]).to eq(made => 1)
          @person.join(20)
          expect(waited).to eq([ true, true ])
          expect(live).to eq([ "decided here" ])
        end
      end
    end
  end

  it "holds no lock for a dry run" do
    corrected_on_the_copy!(false, false)
    expect_any_instance_of(Widget).not_to receive(:with_claims_lock)
    described_class.import(file)
  end
end
