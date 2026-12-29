# frozen_string_literal: true

require "rails_helper"

# v0.9 — the effective contract: code keys + curator-approved keys. Byte-identical
# to terms_for when nothing is approved; merges approved-key extensions otherwise.
RSpec.describe Enliterator::Vocabulary do
  let(:w) { Widget.create!(title: "A", body: "x") }

  before do
    Enliterator.configure do |c|
      c.staffing = Enliterator::Staffing::Policy.new do
        facet :summary, tier: "cheap", terms: { summary: "An abstract." }
        assign :notes, tier: "cheap"           # unconstrained
        ladder [ "cheap" ]
      end
    end
  end

  it "returns exactly terms_for when nothing is approved (incl. nil for unconstrained)" do
    expect(described_class.for("summary")).to eq("summary" => "An abstract.")
    expect(described_class.for("notes")).to be_nil
    expect(described_class.for("undeclared")).to be_nil
  end

  it "merges approved-key extensions, described from the term's rationale" do
    Enliterator::Suggestion.create!(tendable: w, facet: "summary", proposed_key: "keywords", rationale: "r", status: "approved")
    Enliterator::ProposedTerm.create!(proposed_key: "keywords", recommended_rationale: "salient retrieval terms")

    eff = described_class.for("summary")
    expect(eff).to include("summary" => "An abstract.", "keywords" => "salient retrieval terms")
  end

  it "defaults the description when the term has no rationale" do
    Enliterator::Suggestion.create!(tendable: w, facet: "summary", proposed_key: "case_studies", rationale: "r", status: "approved")
    expect(described_class.for("summary")["case_studies"]).to eq(Enliterator::Vocabulary::DEFAULT_DESCRIPTION)
  end

  # A person may approve a term against the considerer's advice. The advice then
  # argues against the very term it would describe.
  %w[reject map].each do |advice|
    it "never describes an approved term by the reason to #{advice} it" do
      Enliterator::Suggestion.create!(tendable: w, facet: "summary", proposed_key: "keywords", rationale: "r", status: "pending")
      Enliterator::ProposedTerm.refresh!
      Enliterator::ProposedTerm.find_by!(proposed_key: "keywords")
        .record_recommendation!(decision: advice, map_to: ("summary" if advice == "map"), rationale: "too narrow", confidence: 0.4)
      Enliterator::Suggestion.approve_key!("keywords")

      expect(described_class.for("summary")["keywords"]).to eq(Enliterator::Vocabulary::DEFAULT_DESCRIPTION)
    end
  end

  it "describes an approved term by the reason to approve it" do
    Enliterator::Suggestion.create!(tendable: w, facet: "summary", proposed_key: "keywords", rationale: "r", status: "approved")
    Enliterator::ProposedTerm.create!(proposed_key: "keywords")
      .record_recommendation!(decision: "approve", rationale: "salient retrieval terms", confidence: 0.9)
    expect(described_class.for("summary")["keywords"]).to eq("salient retrieval terms")
  end

  it "lets code-defined keys win on a name conflict" do
    Enliterator::Suggestion.create!(tendable: w, facet: "summary", proposed_key: "summary", rationale: "r", status: "approved")
    Enliterator::ProposedTerm.create!(proposed_key: "summary", recommended_rationale: "OVERRIDE")
    expect(described_class.for("summary")["summary"]).to eq("An abstract.") # code wins
  end

  it "ignores approvals when apply_approved_keys is false" do
    Enliterator.configuration.apply_approved_keys = false
    Enliterator::Suggestion.create!(tendable: w, facet: "summary", proposed_key: "keywords", rationale: "r", status: "approved")
    expect(described_class.for("summary")).to eq("summary" => "An abstract.")
  end

  it "only counts APPROVED suggestions (pending/mapped/rejected don't extend the contract)" do
    Enliterator::Suggestion.create!(tendable: w, facet: "summary", proposed_key: "pending_k", rationale: "r", status: "pending")
    Enliterator::Suggestion.create!(tendable: w, facet: "summary", proposed_key: "mapped_k",  rationale: "r", status: "mapped")
    expect(described_class.for("summary").keys).to contain_exactly("summary")
  end

  describe "context scoping (v0.13, rule 4: approvals read UP the path)" do
    let(:root)  { Enliterator::Context.create!(key: "hsdl", name: "HSDL") }
    let(:child) { Enliterator::Context.create!(key: "crs-reports", name: "CRS", parent: root) }
    let(:sib)   { Enliterator::Context.create!(key: "executive-orders", name: "EOs", parent: root) }

    it "a root (NULL/legacy) approval is visible from a child context" do
      Enliterator::Suggestion.create!(tendable: w, facet: "summary", proposed_key: "keywords", rationale: "r", status: "approved")
      expect(described_class.for("summary", context: child).keys).to include("keywords")
    end

    it "a child's approval is visible to itself but NOT to a sibling or root" do
      Enliterator::Suggestion.create!(tendable: w, facet: "summary", proposed_key: "crs_only",
                                      rationale: "r", status: "approved", context: child)
      expect(described_class.for("summary", context: child).keys).to include("crs_only")
      expect(described_class.for("summary", context: sib).keys).not_to include("crs_only")
      expect(described_class.for("summary").keys).not_to include("crs_only")
    end
  end
end
