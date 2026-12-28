# frozen_string_literal: true

require "rails_helper"

# v0.3 §5 — locked-claim import. `assert_claim!` lets a host seed structured
# metadata (e.g. an authoritative `published_at`) as a first-class, LOCKED,
# verified Claim the LLM never derives. reconcile already NOOPs locked claims on
# UPDATE, so tending will not overwrite a host-asserted truth. The method is
# idempotent: a second call updates the same live claim in place — never a dup.
RSpec.describe Enliterator::Tendable, "#assert_claim!" do
  # A staffing-path stub that ALWAYS proposes an UPDATE to "author" — used to prove
  # the locked claim is never auto-superseded by tending.
  class AssertUpdateStubLLM
    Result = Struct.new(:parsed, :raw, :tokens, keyword_init: true)

    def model_id
      "model-cheap"
    end

    def tend(text:, facet:, state:, neighbors:, tags: [], contract: nil)
      parsed = {
        "claims" => [
          { "key" => "author", "op" => "UPDATE", "value" => "LLM-derived (should not apply)", "confidence" => 0.99 }
        ],
        "confidence" => 0.99
      }
      Result.new(parsed: parsed, raw: {}, tokens: {})
    end
  end

  let(:widget) { Widget.create!(title: "Thesis", body: "A governed record.") }
  let(:embedder) { Enliterator::Adapters::Embedder::Null.new }

  describe "seeding a locked verified claim" do
    it "creates a locked, verified claim attributed to the host" do
      claim = widget.assert_claim!(key: "author", value: "Ada Lovelace")

      expect(claim).to be_present
      expect(claim.key).to eq("author")
      expect(claim.value).to eq("Ada Lovelace")
      expect(claim.locked).to be(true)
      expect(claim.status).to eq("verified")
      expect(claim.attributed_to).to eq("host")
    end

    it "creates exactly one live claim and creates NO visit (import, not tending)" do
      expect { widget.assert_claim!(key: "author", value: "Ada Lovelace") }
        .to change { widget.enliterator_claims.live.where(key: "author").count }.by(1)
        .and change { widget.enliterator_visits.count }.by(0)
    end
  end

  describe "idempotency" do
    it "leaves the same live claim on a second call — no duplicate" do
      first  = widget.assert_claim!(key: "author", value: "Ada Lovelace")
      second = widget.assert_claim!(key: "author", value: "Ada Lovelace")

      expect(second.id).to eq(first.id)
      expect(widget.enliterator_claims.where(key: "author").count).to eq(1)
    end

    it "knows its own value again in the form the database gives it back" do
      [ { year: 1950 }, [ :a, "b" ], Date.new(1950, 1, 2), 1.5 ].each_with_index do |value, i|
        first = widget.assert_claim!(key: "fact #{i}", value: value)
        expect(widget.assert_claim!(key: "fact #{i}", value: value)).to eq(first)
      end
    end
  end

  # A claim is never edited in place: what stood before stays in the record's history.
  describe "over a claim that stands" do
    def live(key = "author", context: nil) = widget.enliterator_claims.live.where(key: key, context: context).order(:id).to_a

    def expect_replaced(old, fresh)
      expect(live).to eq([ fresh ])
      expect(old.reload).to have_attributes(status: "superseded", superseded_by_id: fresh.id)
      expect(fresh.derived_from).to eq([ { "type" => "claim", "id" => old.id } ])
    end

    it "a changed value replaces the host's own claim and keeps the earlier one" do
      old   = widget.assert_claim!(key: "author", value: "A. Lovelace")
      fresh = widget.assert_claim!(key: "author", value: "Ada Lovelace")
      expect(fresh.value).to eq("Ada Lovelace")
      expect_replaced(old, fresh)
      expect(old.value).to eq("A. Lovelace")
    end

    it "a changed lock, status, name or tier replaces it too" do
      { locked: false, status: "asserted", attributed_to: "catalogue", tier: "import" }.each do |name, changed|
        widget.enliterator_claims.live.update_all(status: "superseded")
        old = widget.assert_claim!(key: "author", value: "Ada Lovelace")
        expect_replaced(old, widget.assert_claim!(key: "author", value: "Ada Lovelace", name => changed))
      end
    end

    it "replaces a reading's claim, even one that says the same, so the fact doesn't pass for the reader's" do
      visit = widget.enliterator_visits.create!(facet: "metadata", status: "succeeded")
      old   = widget.enliterator_claims.create!(key: "author", value: "Ada Lovelace", status: "verified", locked: true,
                                                attributed_to: "host", visit: visit)
      fresh = widget.assert_claim!(key: "author", value: "Ada Lovelace")
      expect_replaced(old, fresh)
      expect(fresh.visit).to be_nil
      expect(old.visit).to eq(visit)
    end

    it "writes nothing if the earlier claim can't be retired" do
      old = widget.assert_claim!(key: "author", value: "A. Lovelace")
      allow_any_instance_of(Enliterator::Claim).to receive(:supersede!).and_raise("no")
      expect { widget.assert_claim!(key: "author", value: "Ada Lovelace") }.to raise_error("no")
      expect(live).to eq([ old ])
    end
  end

  describe "over a person's ruling" do
    let(:logged) { [] }

    before do
      allow(Enliterator).to receive(:logger).and_return(double("logger").tap { |l|
        %i[info warn error debug].each { |m| allow(l).to receive(m) { |text = nil| logged << text.to_s } }
      })
    end

    def live(key = "author") = widget.enliterator_claims.live.where(key: key).order(:id).to_a

    let(:corrected) do
      widget.correct_claim!(widget.assert_claim!(key: "author", value: "A. Lovelace"), value: "Ada Lovelace", note: "J")
    end
    let(:adjudicated) { widget.adjudicate_absent!(key: "author", note: "J") }

    it "keeps a correction, says so in the log without the value, and gives it back" do
      ruling = corrected
      expect(widget.assert_claim!(key: "author", value: "A. Lovelace")).to eq(ruling)
      expect(live).to eq([ ruling ])
      expect(ruling.reload).to have_attributes(value: "Ada Lovelace", attributed_to: "human:J", locked: true, status: "verified")
      expect(logged.grep(/assert_claim! refused.*claim ##{ruling.id}/).size).to eq(1)
      expect(logged.join).not_to include("Lovelace")
    end

    it "tells the caller whether its fact was refused" do
      corrected
      expect(widget.assert_claim!(key: "author", value: "A. Lovelace").assertion_refused?).to be(true)
      # Not a property of the claim: the next answer speaks for itself.
      expect(widget.assert_claim!(key: "author", value: "Ada Lovelace").assertion_refused?).to be(false)
      expect(live.first.assertion_refused?).to be(false)
      taken = widget.assert_claim!(key: "title", value: "T")
      again = widget.assert_claim!(key: "title", value: "T")
      expect([ taken, again ].map(&:assertion_refused?)).to eq([ false, false ])
    end

    it "keeps a ruling that there is no value" do
      ruling = adjudicated
      expect(widget.assert_claim!(key: "author", value: "A. Lovelace")).to eq(ruling)
      expect(live).to eq([ ruling ])
      expect(ruling.reload).to have_attributes(value: "", attributed_to: "human:J")
    end

    it "logs nothing when the host says what the person said" do
      ruling = corrected
      widget.assert_claim!(key: "author", value: "Ada Lovelace")
      expect(ruling.reload.attributed_to).to eq("human:J")
      expect(logged).to be_empty
    end

    it "keeps it beside an old duplicate as well, whichever is newer" do
      ruling = corrected
      other  = widget.enliterator_claims.create!(key: "author", value: "x", locked: true, status: "verified", attributed_to: "host")
      expect(widget.assert_claim!(key: "author", value: "A. Lovelace")).to eq(ruling)
      expect(live).to eq([ ruling, other ])
      expect([ ruling, other ].map { |c| c.reload.value }).to eq([ "Ada Lovelace", "x" ])
    end

    it "is not bound by a ruling on another key or in another context" do
      corrected
      expect(widget.assert_claim!(key: "title", value: "T").value).to eq("T")
      context = Enliterator::Context.create!(key: "c", name: "C")
      expect(widget.assert_claim!(key: "author", value: "A. Lovelace", context: context).value).to eq("A. Lovelace")
    end

    it "lets another person's word replace it, with the first in the history" do
      ruling = corrected
      fresh  = widget.assert_claim!(key: "author", value: "Countess of Lovelace", attributed_to: "human:K")
      expect(live).to eq([ fresh ])
      expect(ruling.reload).to have_attributes(value: "Ada Lovelace", superseded_by_id: fresh.id)
    end

    it "is not taken back by retract_claim!, which takes back the host's own" do
      ruling = corrected
      expect(widget.retract_claim!(key: "author")).to be_nil
      expect(live).to eq([ ruling ])
      expect(logged.grep(/retract_claim! refused.*claim ##{ruling.id}/).size).to eq(1)

      other = widget.enliterator_claims.create!(key: "author", value: "x", locked: true, status: "verified", attributed_to: "host")
      expect(widget.retract_claim!(key: "author")).to eq(other)
      expect(live).to eq([ ruling ])
    end
  end

  # A person is "human" or "human:<name>", and nothing else that begins that way.
  describe "a host whose name only begins like a person's" do
    people = [ "human", "human:J", "human:" ]
    hosts  = [ "humanities-import", "human_resources", "human-services:feed", "humans", "Human", "host:human", "", nil ]

    def claim_by(name, **attrs) = widget.enliterator_claims.create!({ key: "author", value: "x", status: "asserted", locked: true, attributed_to: name }.merge(attrs))

    [ [ people, true ], [ hosts, false ] ].each do |names, person|
      names.each do |name|
        it "#{name.inspect} is #{person ? "a person" : "no person"}, wherever the engine asks" do
          claim = claim_by(name)
          expect(claim.human_authored?).to be(person)
          expect(claim.warrant).to eq(person ? "human_verified" : "asserted")
          expect(Enliterator::Claim.understanding.exists?(claim.id)).to be(person)
          expect(Enliterator::Mcp::Tools::RecordEntry.allocate.send(:warrant_for, claim, {})).to eq(person ? "human_verified" : "asserted")
          expect(Enliterator::Mcp::Tools::RecordEntry.allocate.send(:claim_nature, claim)).to eq(person ? "curator_assertion" : "host_assertion")
          wrong = claim_by("t:reader", key: "other", locked: false).tap { |c| c.supersede!(claim) }
          expect(Enliterator::Claim.poison_times_for([ wrong ]).key?(wrong.id)).to be(person)
        end
      end
    end

    it "can't replace a person's ruling, and its own fact is no ruling" do
      own = widget.assert_claim!(key: "author", value: "a", attributed_to: "humanities-import")
      expect(widget.assert_claim!(key: "author", value: "b", attributed_to: "host").value).to eq("b")
      expect(own.reload.status).to eq("superseded")

      ruling = widget.correct_claim!(widget.enliterator_claims.live.find_by!(key: "author"), value: "c")
      given  = widget.assert_claim!(key: "author", value: "d", attributed_to: "humanities-import")
      expect(given).to eq(ruling)
      expect(given.assertion_refused?).to be(true)
    end
  end

  describe "tending NOOPs a host-locked claim (the well stays unpoisoned)" do
    before do
      policy = Enliterator::Staffing::Policy.new do
        assign :metadata, tier: "cheap"
        ladder ["cheap"]
        verify_floor "cheap"
      end
      Enliterator.configure { |c| c.staffing = policy }
      allow(Enliterator).to receive(:llm).and_call_original
      allow(Enliterator).to receive(:llm).with(tier: "cheap").and_return(AssertUpdateStubLLM.new)
    end

    it "leaves the locked claim live and unchanged after a tend that proposes UPDATE" do
      locked = widget.assert_claim!(key: "author", value: "Ada Lovelace")

      visit = Enliterator::Tending::Visitor.new(widget, facet: "metadata", embedder: embedder).call

      locked.reload
      expect(locked.value).to eq("Ada Lovelace")
      expect(locked.locked).to be(true)
      expect(locked.status).to eq("verified")
      expect(locked.superseded_by_id).to be_nil

      # No replacement claim was minted — only the host's anchor remains live.
      expect(widget.enliterator_claims.live.where(key: "author").count).to eq(1)
      expect(widget.enliterator_claims.live.where(key: "author").first.id).to eq(locked.id)

      # The UPDATE was recorded as a NOOP on the finalized visit.
      expect(visit.reconciliation["noop"]).to include("author")
      expect(visit.reconciliation["updated"]).to eq([])
    end
  end
end
