# frozen_string_literal: true

require "rails_helper"

# v0.83 — THE AUDIENCE SCOPE. A host serving readers of different
# entitlements wraps each read in Enliterator.with_member_scope(relation);
# inside, only those records exist — before any count or rank is computed.
# A withheld record must not appear in a heading count, a search result, a
# connection edge, a neighbor list, or as a distinguishable "not found".
RSpec.describe "v0.83 audience scope" do
  let(:embedder) { Enliterator::Adapters::Embedder::Null.new }

  def call_tool(name, **args) = Enliterator::Mcp.dispatch(name, args.transform_keys(&:to_s))

  # A record with a heading-bearing claim and a primary embedding.
  def holding!(title, topic: "election security")
    w = Widget.create!(title: title, body: "about #{topic}")
    visit = w.enliterator_visits.create!(facet: "summary", status: "succeeded", applied: true, tier: "cheap")
    w.enliterator_claims.create!(key: "keywords", value: [ topic ], status: "draft", confidence: 0.8, visit: visit)
    w.enliterator_embeddings.create!(kind: "primary", embedding: embedder.embed(w.enliterator_text),
                                     dimensions: embedder.dimensions, model: "null")
    w
  end

  let!(:open_a)   { holding!("Open A") }
  let!(:open_b)   { holding!("Open B") }
  let!(:withheld) { holding!("Withheld C") }
  let(:visible)   { Widget.where(id: [ open_a.id, open_b.id ]) }

  def with_scope(&block) = Enliterator.with_member_scope(visible, &block)

  def heading_count(result, value)
    h = result[:headings].find { |x| x[:key] == "keywords" }
    h && h[:values].to_h[value]
  end

  it "no scope: byte-identical — every record counts" do
    expect(heading_count(call_tool("browse_subjects"), "election security")).to eq(3)
  end

  it "subject-heading COUNTS exclude withheld records — before counting, not after" do
    unscoped = call_tool("browse_subjects")          # warms the unscoped cache
    scoped   = with_scope { call_tool("browse_subjects") }
    expect(heading_count(scoped, "election security")).to eq(2)
    expect(heading_count(unscoped, "election security")).to eq(3)  # two audiences, two cache entries
  end

  it "the subject click-through total equals the scoped count (the v0.24 congruence holds per audience)" do
    out = with_scope { call_tool("subject_search", key: "keywords", value: "election security") }
    expect(out[:total]).to eq(2)
    expect(out[:records].map { |r| r[:id] }).not_to include(withheld.id.to_s)
  end

  it "the embedding pool (grid, search, neighbors) holds only visible records" do
    ids = with_scope { Enliterator::Embedding.where(kind: "primary").in_context(nil).pluck(:embeddable_id) }
    expect(ids).to contain_exactly(open_a.id.to_s, open_b.id.to_s)
  end

  it "a withheld record answers EXACTLY like a missing one — no existence oracle" do
    missing = expect { with_scope { call_tool("record_entry", type: "Widget", id: "999999") } }
    missing.to raise_error(ArgumentError, /no Widget with id/)
    expect { with_scope { call_tool("record_entry", type: "Widget", id: withheld.id.to_s) } }
      .to raise_error(ArgumentError, "no Widget with id #{withheld.id.to_s.inspect}")
  end

  it "claim-addressed tools refuse a withheld record's claim the same way as a missing claim" do
    claim = withheld.enliterator_claims.first
    expect { with_scope { call_tool("quote", claim_id: claim.id) } }
      .to raise_error(ArgumentError, "no claim ##{claim.id}")
    expect { with_scope { call_tool("provenance", claim_id: claim.id) } }
      .to raise_error(ArgumentError, "no claim ##{claim.id}")
  end

  it "visible records still read normally inside the scope" do
    out = with_scope { call_tool("record_entry", type: "Widget", id: open_a.id.to_s) }
    expect(out[:label]).to eq("Open A")
  end

  it "types the scope does not name are ABSENT — deny by default" do
    other = Enliterator::Context.create!(key: "x", name: "X") # a non-Widget row type isn't a tendable;
    expect(Enliterator::MemberScope.include?(open_a)).to be(true)  # no scope: everything visible
    Enliterator.with_member_scope(Widget.where(id: open_a.id)) do
      expect(Enliterator::MemberScope.include?(open_b)).to be(false)
    end
    expect(other).to be_persisted
  end

  it "a Part follows its record" do
    part = Enliterator::Part.create!(record: withheld, ordinal: 0, heading: "H", text: "t",
                                     content_digest: "d", char_start: 0, char_end: 1)
    with_scope { expect(Enliterator::MemberScope.include?(part)).to be(false) }
  end

  it "FAILS CLOSED: a tool that does not honor the scope refuses to run inside one" do
    expect { with_scope { call_tool("recent_activity") } }
      .to raise_error(Enliterator::Mcp::ScopeNotHonored, /recent_activity does not honor/)
    expect { call_tool("recent_activity") }.not_to raise_error   # outside, unchanged
  end

  describe "collection_overview" do
    it "counts only visible records, and leaves the whole-collection rollups out" do
      full   = call_tool("collection_overview")
      scoped = with_scope { call_tool("collection_overview") }
      expect(full[:stats][:enliterated]).to eq(3)
      expect(scoped[:stats][:enliterated]).to eq(2)
      expect(scoped[:stats][:corpus]).to eq(2)
      expect(scoped[:types]).to eq("Widget" => 2)
      expect(scoped.keys).not_to include(:condition, :accuracy)
      expect(full.keys).to include(:condition, :accuracy)   # unscoped: byte-identical shape
    end

    it "facet tended counts and context membership are the reader's" do
      Enliterator.configure do |c|
        c.staffing = Enliterator::Staffing::Policy.new do
          facet :summary, tier: "cheap", terms: { summary: "An abstract." }
          ladder [ "cheap" ]
        end
      end
      ctx = Enliterator::Context.create!(key: "shelf", name: "Shelf")
      [ open_a, withheld ].each { |w| ctx.memberships.create!(member_type: "Widget", member_id: w.id.to_s) }
      scoped = with_scope { call_tool("collection_overview") }
      shelf  = scoped[:contexts].find { |c| c[:key] == "shelf" }
      expect(shelf).to include(members: 1, direct_members: 1)
      summary = scoped[:facets].find { |f| f[:facet] == "summary" }
      expect(summary[:tended_count]).to eq(2)
    end
  end

  it "vocabulary reads no records, so it runs unchanged inside a scope" do
    Enliterator.configure do |c|
      c.staffing = Enliterator::Staffing::Policy.new do
        facet :summary, tier: "cheap", terms: { summary: "An abstract." }
        ladder [ "cheap" ]
      end
    end
    expect(with_scope { call_tool("vocabulary") }).to eq(call_tool("vocabulary"))
  end

  it "connections drop edges to records the reader may not see" do
    a, b, c = [ open_a, open_b, withheld ].map { |w| "r:Widget:#{w.id}" }
    allow(Enliterator::Atlas).to receive(:edge_index).and_return(
      index: {}, bearing: [],
      labels: { a => "Open A", b => "Open B", c => "Withheld C" },
      inbound: { a => [ { s: b, t: a, key: "related", w: 0.9 }, { s: c, t: a, key: "related", w: 0.8 } ] }
    )
    out = with_scope { call_tool("connections", type: "Widget", id: open_a.id.to_s) }
    labels = out[:edges].map { |e| e[:target][:label] }
    expect(labels).to include("Open B")
    expect(labels).not_to include("Withheld C")
  end

  describe "a visible record's parts" do
    def part!(record, word)
      part  = Enliterator::Part.create!(record: record, ordinal: 0, heading: "H", text: word,
                                        content_digest: "d", char_start: 0, char_end: 1)
      visit = part.enliterator_visits.create!(facet: "analysis", status: "succeeded", applied: true, tier: "cheap")
      part.enliterator_claims.create!(key: "keywords", value: [ word ], status: "draft", visit: visit)
      part
    end

    let!(:open_part)     { part!(open_a, "open words") }
    let!(:withheld_part) { part!(withheld, "withheld words") }

    it "count with it, and a hidden record's don't" do
      out = with_scope { call_tool("browse_subjects") }
      expect(heading_count(out, "open words")).to eq(1)
      expect(heading_count(out, "withheld words")).to be_nil
      expect(heading_count(call_tool("browse_subjects"), "withheld words")).to eq(1)
    end

    it "agree row by row with include?" do
      rows = with_scope do
        Enliterator::MemberScope.restrict(Enliterator::Claim.all, type_sql: "enliterator_claims.tendable_type",
                                                                id_sql: "enliterator_claims.tendable_id").pluck(:id)
      end
      one_by_one = with_scope { Enliterator::Claim.all.select { |c| Enliterator::MemberScope.include?(c.tendable) }.map(&:id) }
      expect(rows).to match_array(one_by_one)
      expect(rows).to include(open_part.enliterator_claims.first.id)
    end

    it "a part of a type the scope doesn't name is absent, whatever its id looks like" do
      withheld_part.update_columns(record_type: "Ghost", record_id: "not-a-number")
      out = with_scope { call_tool("browse_subjects") }
      expect(heading_count(out, "withheld words")).to be_nil
    end
  end

  # v0.83.1: the predicate probes the host's pk per candidate row instead of
  # materializing the visible set — and must never cast another type's id.
  it "correlates on the host primary key (no materialized IN over a cast projection)" do
    sql = with_scope do
      Enliterator::MemberScope.restrict(Enliterator::Claim.all, type_sql: "enliterator_claims.tendable_type",
                                                              id_sql: "enliterator_claims.tendable_id").to_sql
    end
    expect(sql).to include("CASE WHEN enliterator_claims.tendable_type = 'Widget' THEN EXISTS (")
    expect(sql).to include("CAST(enliterator_claims.tendable_id AS bigint)")
    expect(sql).not_to match(/IN \(SELECT CAST/)
  end

  it "a row of ANOTHER type with a non-numeric id never reaches the cast (CASE guards it)" do
    stray = holding!("Stray")
    stray.enliterator_claims.update_all(tendable_type: "Ghost", tendable_id: "not-a-number")
    out = with_scope { call_tool("subject_search", key: "keywords", value: "election security") }
    expect(out[:total]).to eq(2)
  end

  it "the scope is restored after the block, even on error" do
    expect { with_scope { raise "boom" } }.to raise_error("boom")
    expect(Enliterator::MemberScope.active?).to be(false)
  end

  describe "a nested scope with an invalid argument" do
    { "an empty list" => [], "something that is no relation" => "Widget", "nil" => nil }.each do |what, bad|
      it "#{what}: the outer scope still holds after the error is rescued" do
        with_scope do
          before = Enliterator::MemberScope.digest
          expect { Enliterator.with_member_scope(bad) { raise "never runs" } }.to raise_error(ArgumentError)
          expect(Enliterator::MemberScope.digest).to eq(before)
          expect(Enliterator::MemberScope.include?(withheld)).to be(false)
          expect(heading_count(call_tool("browse_subjects"), "election security")).to eq(2)
        end
        expect(Enliterator::MemberScope.active?).to be(false)
      end
    end

    it "a valid nested scope replaces the outer one and hands it back" do
      with_scope do
        Enliterator.with_member_scope(Widget.where(id: withheld.id)) do
          expect(Enliterator::MemberScope.include?(open_a)).to be(false)
        end
        expect(Enliterator::MemberScope.include?(open_a)).to be(true)
        expect(Enliterator::MemberScope.include?(withheld)).to be(false)
      end
    end
  end

  describe "the self-portrait (Synopsis)" do
    before do
      Enliterator.configure do |c|
        c.staffing = Enliterator::Staffing::Policy.new do
          facet :summary, tier: "cheap", terms: { summary: "An abstract.", related_works: "Linked records." }
          ladder [ "cheap" ]
        end
      end
      [ open_a, open_b, withheld ].each do |w|
        visit = w.enliterator_visits.first
        visit.update!(tokens: { input: 10, output: 1, total: 11 })
        w.enliterator_claims.create!(key: "summary", value: "text of #{w.title}", status: "draft", visit: visit)
        w.enliterator_claims.create!(key: "related_works", value: "link of #{w.title}", status: "draft", visit: visit)
        Enliterator::Suggestion.create!(tendable: w, visit: visit, facet: "summary", status: "pending",
                                        proposed_key: "key_of_#{w.id}", rationale: "why #{w.title}",
                                        example_value: "example of #{w.title}")
      end
    end

    def portrait = Enliterator::Synopsis.build(sample_cap: 10)
    def summary_facet(p) = p[:facets].find { |f| f[:facet] == "summary" }

    it "holds nothing drawn from a withheld record: values, counts, gaps, health" do
      scoped = with_scope { portrait }
      term   = summary_facet(scoped)[:vocabulary].find { |v| v[:key] == "summary" }
      expect(term).to include(live_claims: 2, filled: 2, density: 1.0)
      expect(term[:samples]).to contain_exactly("text of Open A", "text of Open B")
      expect(scoped[:connections].first).to include(live_claims: 2)
      expect(scoped[:gaps].map { |g| g[:proposed_key] }).to contain_exactly("key_of_#{open_a.id}", "key_of_#{open_b.id}")
      expect(scoped[:health]["summary"]).to include(total: 2)
      expect(scoped[:health]["summary"][:spend][:tokens]["total"]).to eq(22)
      expect(scoped.to_json).not_to include("Withheld C")
      expect(Enliterator::Synopsis.to_prompt(scoped)).not_to include("Withheld C")
    end

    it "no scope: every record is in it" do
      full = portrait
      expect(summary_facet(full)[:vocabulary].first).to include(live_claims: 3)
      expect(full[:gaps].size).to eq(3)
      expect(full[:health]["summary"]).to include(total: 3)
      expect(full.to_json).to include("Withheld C")
    end

    it "a scope over a context's portrait holds there too" do
      ctx = Enliterator::Context.create!(key: "shelf", name: "Shelf")
      [ open_a, withheld ].each do |w|
        w.enliterator_claims.where(key: "summary").update_all(context_id: ctx.id)
        Enliterator::Suggestion.where(tendable_id: w.id.to_s).update_all(context_id: ctx.id)
      end
      scoped = with_scope { Enliterator::Synopsis.build(context: ctx, sample_cap: 10) }
      expect(scoped[:gaps].map { |g| g[:proposed_key] }).to eq([ "key_of_#{open_a.id}" ])
      expect(scoped.to_json).not_to include("Withheld C")
    end

    context "with a real cache" do
      around do |ex|
        old = Rails.cache
        Rails.cache = ActiveSupport::Cache::MemoryStore.new
        ex.run
      ensure
        Rails.cache = old
      end

      it "a scoped reader never gets the portrait cached for everyone" do
        expect(summary_facet(portrait)[:tended_count]).to eq(3)
        expect(summary_facet(with_scope { portrait })[:tended_count]).to eq(2)
      end

      it "nobody else gets the portrait cached for a scoped reader" do
        expect(summary_facet(with_scope { portrait })[:tended_count]).to eq(2)
        expect(summary_facet(portrait)[:tended_count]).to eq(3)
        other = Enliterator.with_member_scope(Widget.where(id: open_a.id)) { portrait }
        expect(summary_facet(other)[:tended_count]).to eq(1)
      end

      it "no scope: the cache key is the one it always was" do
        keys = []
        allow(Rails.cache).to receive(:fetch).and_wrap_original { |m, key, *a, **k, &b| keys << key; m.call(key, *a, **k, &b) }
        Enliterator::Synopsis.build
        expect(keys).to include("enliterator/synopsis/root///3/80/hb0")
      end
    end
  end

  describe "provenance: what the visit was given" do
    let(:claim) { open_a.enliterator_claims.first }
    let(:rows)  { [ open_b, withheld ].map { |w| w.enliterator_embeddings.first.id } }

    before do
      claim.visit.update!(input_refs: { prior_visit_ids: [ 7 ], neighbor_ids: rows + [ 999_999 ], claim_keys: [ "keywords" ],
                                        state_claim_ids: [ claim.id ] })
    end

    def inputs = call_tool("provenance", claim_id: claim.id).dig(:visit, :inputs)

    it "leaves out neighbours the reader may not see, and ids it can't place" do
      expect(with_scope { inputs }).to eq("prior_visit_ids" => [ 7 ], "neighbor_ids" => [ rows.first ],
                                          "claim_keys" => [ "keywords" ], "state_claim_ids" => [ claim.id ])
    end

    it "no scope: the inputs exactly as stored" do
      expect(inputs).to eq(claim.visit.reload.input_refs)
      expect(inputs["neighbor_ids"]).to eq(rows + [ 999_999 ])
    end

    it "a visit with no neighbours, or no inputs at all, reads as before inside a scope" do
      claim.visit.update!(input_refs: { claim_keys: [] })
      expect(with_scope { inputs }).to eq("claim_keys" => [])
      claim.visit.update!(input_refs: {})
      expect(with_scope { inputs }).to eq(call_tool("provenance", claim_id: claim.id).dig(:visit, :inputs))
    end
  end
end
