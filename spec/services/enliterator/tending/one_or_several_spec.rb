# frozen_string_literal: true

require "rails_helper"

# A host says which keys hold one value and which hold several (Policy#keys_hold).
# For such a key a reading leaves at most one live claim: "several" is a list in it.
RSpec.describe "One value or several (keys_hold)" do
  class OneOrSeveralReader
    Result = Struct.new(:parsed, :raw, :tokens, keyword_init: true)
    attr_reader :told

    def initialize(claims) = @claims = claims
    def model_id = "reader"

    def tend(text:, facet:, state:, neighbors:, contract: nil, required: nil, holds_several: nil)
      @told = holds_several
      Result.new(parsed: { "claims" => @claims, "confidence" => 0.95 }, raw: { "kept" => @claims }, tokens: {})
    end
  end

  let(:widget) { Widget.create!(title: "Record", body: "Its text.") }

  def policy!(required: [], &extra)
    Enliterator.configure do |c|
      c.staffing = Enliterator::Staffing::Policy.new do
        facet :closed, tier: "t", terms: { title: "The title.", terms: "The terms.", other: "Unmarked." }, required: required
        assign :open, tier: "t"
        ladder [ "t" ]
        keys_hold one: %w[title], several: %w[terms]
        instance_eval(&extra) if extra
      end
    end
  end

  def entry(op, key, value = nil, confidence: 0.9) = { "op" => op, "key" => key, "value" => value, "confidence" => confidence }

  # One reading whose answer is `entries`: [op, value] pairs for `key`.
  def answer!(key, *entries, facet: "closed", context: nil)
    @reader = OneOrSeveralReader.new(entries.map { |op, value, conf| entry(op, key, value, confidence: conf || 0.9) })
    allow(Enliterator).to receive(:llm).and_return(@reader)
    widget.tend!(facet: facet, context: context)
  end

  def stand!(key, value, origin: :reading, locked: false, **attrs)
    visit = widget.enliterator_visits.create!(facet: "closed", status: "succeeded", applied: true) if origin == :reading
    by    = { reading: "t:reader", host: "host", person: "human" }.fetch(origin)
    widget.enliterator_claims.create!({ key: key, value: value, status: "verified", confidence: 0.8, attributed_to: by,
                                        visit: visit, locked: locked }.merge(attrs))
  end

  def live(key) = Enliterator::Claim.live.where(tendable_id: widget.id.to_s, key: key).order(:id).to_a
  def values(key) = live(key).map(&:value)

  before { policy! }

  describe "table 1, the answer (nothing stands)" do
    {
      "one value / one"                        => [ "title", [ %w[ADD a] ], [ "a" ] ],
      "one value / several"                    => [ "terms", [ %w[ADD a] ], [ [ "a" ] ] ],
      "several values / one"                   => [ "title", [ %w[ADD a], %w[ADD b] ], [ "b" ] ],
      "several values / several"               => [ "terms", [ %w[ADD a], [ "ADD", %w[b c] ] ], [ %w[a b c] ] ],
      "no value but a DELETE / one"            => [ "title", [ [ "DELETE" ] ], [] ],
      "no value but a DELETE / several"        => [ "terms", [ [ "DELETE" ] ], [] ],
      "no value but an empty UPDATE / one"     => [ "title", [ [ "UPDATE", "" ] ], [] ],
      "no value but an empty UPDATE / several" => [ "terms", [ [ "UPDATE", [] ] ], [] ],
      "only an empty ADD / one"                => [ "title", [ [ "ADD", "" ] ], [] ],
      "only an empty ADD / several"            => [ "terms", [ [ "ADD", [] ] ], [] ],
      "only an empty NOOP / one"               => [ "title", [ [ "NOOP" ] ], [] ],
      "only an empty NOOP / several"           => [ "terms", [ [ "NOOP" ] ], [] ],
      "a NOOP with a value / one"              => [ "title", [ %w[NOOP a] ], [ "a" ] ],
      "a NOOP with a value / several"          => [ "terms", [ %w[NOOP a] ], [ [ "a" ] ] ]
    }.each do |cell, (key, entries, expected)|
      it "#{cell}: #{expected.inspect}" do
        answer!(key, *entries)
        expect(values(key)).to eq(expected)
      end
    end

    it "a value beats an empty entry and a DELETE, in either order" do
      [ [ "DELETE" ], [ "ADD", "" ], [ "UPDATE", "" ], [ "NOOP" ] ].each do |empty|
        [ [ empty, %w[ADD a] ], [ %w[ADD a], empty ] ].each do |entries|
          widget.enliterator_claims.destroy_all
          answer!("title", *entries)
          expect(values("title")).to eq([ "a" ]), entries.inspect
        end
      end
    end

    it "notes on the visit which one-value key was given several, and keeps the answer there" do
      visit = answer!("title", %w[ADD a], %w[ADD b])
      expect(visit.reload.reconciliation["several_values"]).to eq([ "title" ])
      expect(visit.raw_response["kept"].map { |c| c["value"] }).to eq(%w[a b])
      expect(answer!("title", %w[ADD b], %w[ADD b]).reload.reconciliation).not_to have_key("several_values")
    end
  end

  # Each cell, for a standing claim from a reading, a host and a person.
  describe "table 2, against the standing claim" do
    cells = {
      "same value, one"                     => [ "title", "a", [ %w[ADD a] ], :stays ],
      "same value by UPDATE, one"           => [ "title", "a", [ %w[UPDATE a] ], :stays ],
      "add, all terms there, several"       => [ "terms", %w[a b], [ [ "ADD", %w[b] ] ], :stays ],
      "add, terms in other case, several"   => [ "terms", %w[Fema b], [ [ "ADD", [ " FEMA " ] ] ], :stays ],
      "replace, the same list, several"     => [ "terms", %w[a b], [ [ "UPDATE", %w[a b] ] ], :stays ],
      "replace, other case, several"        => [ "terms", %w[Fema b], [ [ "UPDATE", [ " FEMA ", "b" ] ] ], :stays ],
      "replace, other order, several"       => [ "terms", %w[a b], [ [ "UPDATE", %w[b a] ] ], :stays ],
      "replace, a plain value by itself"    => [ "terms", "a", [ [ "UPDATE", %w[A] ] ], :stays ],
      "several: replace keeps the spelling" => [ "terms", %w[Fema b], [ [ "UPDATE", %w[c FEMA] ] ], %w[c Fema] ],
      "one: another spelling is a new value" => [ "title", "Fema", [ %w[UPDATE FEMA] ], "FEMA" ],
      "several: UPDATE object, ADD term"    => [ "terms", %w[a], [ [ "UPDATE", { "term" => "b" } ], %w[ADD c] ], %w[c] ],
      "several: ADD term, UPDATE object"    => [ "terms", %w[a], [ %w[ADD c], [ "UPDATE", { "term" => "b" } ] ], %w[c] ],
      "one: a value, by ADD"                => [ "title", "a", [ %w[ADD b] ], "b" ],
      "one: a value, by UPDATE"             => [ "title", "a", [ %w[UPDATE b] ], "b" ],
      "one: a value beside a DELETE"        => [ "title", "a", [ [ "DELETE" ], %w[ADD b] ], "b" ],
      "several: add a term"                 => [ "terms", %w[a b], [ %w[ADD c] ], %w[a b c] ],
      "several: add a list"                 => [ "terms", %w[a b], [ [ "ADD", %w[b c] ] ], %w[a b c] ],
      "several: add to a plain value"       => [ "terms", "a", [ %w[ADD b] ], %w[a b] ],
      "several: replace"                    => [ "terms", %w[a b], [ [ "UPDATE", %w[c] ] ], %w[c] ],
      "several: replace by a shorter list"  => [ "terms", %w[a b], [ [ "UPDATE", %w[a] ] ], %w[a] ],
      "several: ADD beside an UPDATE"       => [ "terms", %w[a b], [ [ "UPDATE", %w[c] ], %w[ADD d] ], %w[c d] ],
      "several: ADD, then DELETE"           => [ "terms", %w[a b], [ %w[ADD c], [ "DELETE" ] ], %w[c] ],
      "several: DELETE, then ADD"           => [ "terms", %w[a b], [ [ "DELETE" ], %w[ADD c] ], %w[c] ],
      "DELETE, one"                         => [ "title", "a", [ [ "DELETE" ] ], :retired ],
      "DELETE that names the old value, one" => [ "title", "a", [ %w[DELETE a] ], :retired ],
      "DELETE, several"                     => [ "terms", %w[a b], [ [ "DELETE" ] ], :retired ],
      "empty UPDATE, one"                   => [ "title", "a", [ [ "UPDATE", "" ] ], "" ],
      "empty UPDATE, several"               => [ "terms", %w[a b], [ [ "UPDATE", [] ] ], [] ],
      "empty ADD, one"                      => [ "title", "a", [ [ "ADD", "" ] ], :stays ],
      "empty ADD, several"                  => [ "terms", %w[a b], [ [ "ADD", [] ] ], :stays ],
      "NOOP with another value, one"        => [ "title", "a", [ %w[NOOP b] ], :stays ],
      "NOOP with another value, several"    => [ "terms", %w[a], [ %w[NOOP b] ], :stays ],
      "NOOP b beside ADD c, several"        => [ "terms", %w[a], [ %w[NOOP b], %w[ADD c] ], %w[a c] ]
    }

    cells.each do |cell, (key, standing, entries, expected)|
      %i[reading host person].each do |origin|
        it "#{cell}, unlocked, from a #{origin}: #{expected.inspect}" do
          old = stand!(key, standing, origin: origin)
          answer!(key, *entries)
          case expected
          when :stays
            expect(live(key)).to eq([ old ])
            expect(old.reload).to have_attributes(value: standing, confidence: 0.8, status: "verified")
          when :retired
            expect(live(key)).to be_empty
            expect(old.reload).to have_attributes(status: "superseded", superseded_by_id: nil)
          else
            expect(values(key)).to eq([ expected ])
            fresh = live(key).first
            expect(old.reload).to have_attributes(status: "superseded", superseded_by_id: fresh.id)
            expect(fresh.derived_from).to eq([ { "type" => "claim", "id" => old.id } ])
          end
        end

        it "#{cell}, locked, from a #{origin}: stays" do
          old = stand!(key, standing, origin: origin, locked: true)
          answer!(key, *entries)
          expect(live(key)).to eq([ old ])
          expect(old.reload.value).to eq(standing)
        end
      end
    end

    it "an UPDATE that holds the whole standing list and more is treated like the same ADD" do
      stand!("terms", %w[a b], confidence: 0.4, status: "draft")
      answer!("terms", [ "UPDATE", %w[A b c] ])
      expect(live("terms").sole).to have_attributes(value: %w[a b c], confidence: 0.4, status: "draft")
    end

    it "an UPDATE that leaves a standing term out is the reader's own list" do
      stand!("terms", %w[a b], confidence: 0.4, status: "draft")
      answer!("terms", [ "UPDATE", %w[a c] ])
      expect(live("terms").sole).to have_attributes(value: %w[a c], confidence: 0.9, status: "verified")
    end

    it "a joined list takes the lower confidence, and is verified only if both were" do
      stand!("terms", %w[a], confidence: 0.7)
      answer!("terms", [ "ADD", "b", 0.95 ])
      expect(live("terms").first).to have_attributes(confidence: 0.7, status: "verified")

      stand!("terms", %w[x], confidence: 0.9, status: "draft").tap { |c| live("terms").first.supersede!(c) }
      answer!("terms", [ "ADD", "y", 0.95 ])
      expect(live("terms").first).to have_attributes(confidence: 0.9, status: "draft")
    end

    # With audit_warrant a model's confident claim is `asserted`; without it, `verified`.
    { true => "asserted", false => "verified" }.each do |audit_warrant, sure|
      context "with audit_warrant #{audit_warrant ? "on" : "off"}" do
        before { Enliterator.configuration.audit_warrant = audit_warrant }

        it "a confident new value is #{sure}, an unsure one a draft" do
          answer!("title", [ "ADD", "a", 0.95 ])
          answer!("terms", [ "ADD", "a", 0.95 ])
          expect([ live("title"), live("terms") ].flatten.map(&:status)).to eq([ sure, sure ])
          answer!("title", [ "ADD", "b", 0.1 ])
          answer!("terms", [ "UPDATE", %w[b], 0.1 ])
          expect([ live("title"), live("terms") ].flatten.map(&:status)).to eq(%w[draft draft])
        end

        it "values of one answer take the lowest status among them" do
          answer!("terms", [ "ADD", "a", 0.95 ], [ "ADD", "b", 0.1 ])
          expect(live("terms").first).to have_attributes(value: %w[a b], status: "draft", confidence: 0.1)
        end

        it "a joined list takes the lower status of the two claims" do
          { "draft" => "draft", "asserted" => "asserted", "verified" => sure }.each do |standing, expected|
            widget.enliterator_claims.live.update_all(status: "superseded")
            stand!("terms", %w[a], status: standing)
            answer!("terms", [ "ADD", "b", 0.95 ])
            expect(live("terms").first).to have_attributes(value: %w[a b], status: expected)
          end
        end
      end
    end

    it "writes what the visit did into its record" do
      stand!("terms", %w[a])
      expect(answer!("terms", %w[ADD b]).reload.reconciliation).to include("updated" => [ "terms" ], "added" => [])
      expect(answer!("terms", %w[ADD b]).reload.reconciliation).to include("noop" => [ "terms" ], "updated" => [])
    end
  end

  describe "objects under several" do
    let(:object) { { "term" => "b", "definition" => "what it is" } }

    it "joins objects that stand in lists" do
      stand!("terms", [ object ])
      answer!("terms", [ "ADD", [ object, { "term" => "c" } ] ])
      expect(values("terms")).to eq([ [ object, { "term" => "c" } ] ])
    end

    it "never joins a bare one, and notes it" do
      old   = stand!("terms", %w[a])
      visit = answer!("terms", [ "ADD", object ])
      expect(live("terms")).to eq([ old ])
      expect(visit.reload.reconciliation["not_joined"]).to eq([ "terms" ])
    end

    it "writes the other values of the answer, and notes the bare one" do
      stand!("terms", %w[a])
      visit = answer!("terms", [ "ADD", object ], %w[ADD c])
      expect(values("terms")).to eq([ %w[a c] ])
      expect(visit.reload.reconciliation["not_joined"]).to eq([ "terms" ])
    end

    it "adds nothing to a bare one that stands" do
      old   = stand!("terms", object)
      visit = answer!("terms", %w[ADD c])
      expect(live("terms")).to eq([ old ])
      expect(visit.reload.reconciliation["not_joined"]).to eq([ "terms" ])
    end

    it "writes a bare one where nothing stands, and lets an UPDATE replace" do
      answer!("terms", [ "ADD", object ])
      expect(values("terms")).to eq([ object ])
      answer!("terms", [ "UPDATE", %w[a] ])
      expect(values("terms")).to eq([ %w[a] ])
      answer!("terms", [ "UPDATE", object ])
      expect(values("terms")).to eq([ object ])
    end
  end

  describe "a required key, with record_lacunae on" do
    before do
      policy!(required: %i[title terms other])
      Enliterator.configure { |c| c.record_lacunae = true }
    end

    it "drops DELETE and empty entries wherever they stand" do
      [ [ [ "DELETE" ], %w[ADD c] ], [ %w[ADD c], [ "DELETE" ] ], [ [ "UPDATE", "" ], %w[ADD c] ] ].each do |entries|
        widget.enliterator_claims.destroy_all
        stand!("terms", %w[a b])
        answer!("terms", *entries)
        expect(values("terms")).to eq([ %w[a b c] ]), entries.inspect
      end
    end

    it "keeps today's filter for an unmarked key" do
      stand!("other", "a")
      answer!("other", [ "DELETE" ], %w[ADD c])
      expect(values("other")).to eq([ "c" ])
    end
  end

  describe "old duplicates" do
    it "works on the locked one, else the newest, and leaves the others" do
      stand!("title", "old")
      newest = stand!("title", "new")
      answer!("title", %w[ADD newer])
      expect(values("title")).to eq(%w[old newer])
      expect(newest.reload.status).to eq("superseded")

      locked = stand!("terms", %w[a], locked: true)
      other  = stand!("terms", %w[b])
      answer!("terms", %w[ADD c])
      expect(live("terms")).to eq([ locked, other ])
    end
  end

  describe "a person's correction" do
    it "replaces every live sibling of a marked key, locked ones included" do
      wrong = stand!("title", "old wrong", origin: :person, locked: true)
      also  = [ stand!("title", "also wrong", origin: :person, locked: true), stand!("title", "a draft"), stand!("title", "", origin: :host) ]
      fresh = widget.correct_claim!(wrong, value: "right")
      expect(live("title")).to eq([ fresh ])
      expect([ wrong, *also ].map { |c| c.reload.superseded_by_id }).to all(eq(fresh.id))
      expect(fresh.derived_from.map { |d| d["id"] }).to eq([ wrong, *also ].map(&:id))
    end

    it "leaves the same key in another context, and other keys" do
      context = Enliterator::Context.create!(key: "elsewhere", name: "Elsewhere")
      others  = [ stand!("title", "a", context: context), stand!("terms", %w[a]) ]
      widget.correct_claim!(stand!("title", "b"), value: "right")
      expect(others.map { |c| c.reload.status }).to all(eq("verified"))
    end

    it "replaces only the claim it was given when the key has no mark" do
      wrong, sibling = stand!("other", "a"), stand!("other", "b")
      fresh = widget.correct_claim!(wrong, value: "right")
      expect(live("other")).to eq([ sibling, fresh ])
      expect(fresh.derived_from).to eq([ { "type" => "claim", "id" => wrong.id } ])
    end

    it "changes nothing if a sibling can't be replaced" do
      wrong, sibling = stand!("title", "a"), stand!("title", "b")
      allow_any_instance_of(Enliterator::Claim).to receive(:supersede!).and_wrap_original do |original, by|
        raise "no" if original.receiver.id == sibling.id
        original.call(by)
      end
      expect { widget.correct_claim!(wrong, value: "right") }.to raise_error("no")
      expect(Enliterator::Claim.live.where(tendable_id: widget.id.to_s, key: "title").order(:id).pluck(:value)).to eq(%w[a b])
    end
  end

  describe "where the mark applies" do
    let(:parent) { Enliterator::Context.create!(key: "parent", name: "Parent") }
    let(:child)  { Enliterator::Context.create!(key: "child", name: "Child", parent: parent) }

    def holding(key, context = nil) = Enliterator::Vocabulary.holding_for(key, context: context)

    it "a context's line wins for the keys it names; a default covers what no line on the path names" do
      policy! do
        context("parent") { keys_hold several: %w[title sources] }
        context("child")  { keys_hold default: :one, one: %w[sources] }
      end
      expect([ holding("title"), holding("title", parent), holding("title", child) ]).to eq(%i[one several several])
      expect([ holding("sources"), holding("sources", parent), holding("sources", child) ]).to eq([ nil, :several, :one ])
      expect([ holding("other"), holding("other", parent), holding("other", child) ]).to eq([ nil, nil, :one ])
      expect(holding(:terms, child)).to eq(:several)
    end

    it "a default at the root covers approved terms and keys of an open facet" do
      policy! { keys_hold default: :one }
      stand!("never_declared", "a")
      answer!("never_declared", %w[ADD b], facet: "open")
      expect(values("never_declared")).to eq([ "b" ])
    end

    it "treats the same key in another context as another claim" do
      root = stand!("title", "a")
      answer!("title", %w[ADD b], facet: "closed", context: child)
      expect(live("title").map { |c| [ c.context_id, c.value ] }).to eq([ [ nil, "a" ], [ child.id, "b" ] ])
      expect(root.reload.status).to eq("verified")
    end

    it "tells a model the host passes in, and holds for its answer" do
      stand!("title", "a")
      stand!("terms", %w[a b])
      reader = OneOrSeveralReader.new([ entry("ADD", "title", "b"), entry("ADD", "terms", "c") ])
      widget.tend!(facet: "closed", llm: reader)
      expect(reader.told).to eq(%w[terms])
      expect([ values("title"), values("terms") ]).to eq([ [ "b" ], [ %w[a b c] ] ])
    end

    # Told only the general rules, it sends UPDATE with the one new term.
    [ true, false ].each do |injected|
      it "writes a key that holds several as before if the model can't be told (#{injected ? "passed in" : "a tier's"})" do
        deaf = Class.new(OneOrSeveralReader) do
          def tend(text:, facet:, state:, neighbors:) = super
        end
        stand!("title", "a")
        stand!("terms", %w[a b])
        reader = deaf.new([ entry("ADD", "title", "b"), entry("ADD", "terms", "c") ])
        allow(Enliterator).to receive(:llm).and_return(reader)
        logged = []
        allow(Enliterator).to receive(:logger).and_return(double("logger").tap { |l|
          %i[info warn error debug].each { |m| allow(l).to receive(m) { |text = nil| logged << text.to_s } }
        })
        widget.tend!(facet: "closed", **(injected ? { llm: reader } : {}))
        expect(values("title")).to eq([ "b" ])
        expect(values("terms")).to eq([ %w[a b], "c" ])
        expect(logged.grep(/several_not_told/).size).to eq(1)
      end
    end

    it "refuses contradictions and unknown defaults at start-up" do
      expect { policy! { keys_hold one: %w[x], several: %w[x] } }.to raise_error(Enliterator::ConfigurationError, /x/)
      expect { policy! { keys_hold several: %w[title] } }.to raise_error(Enliterator::ConfigurationError, /title/)
      expect { policy! { keys_hold default: :several } }.to raise_error(Enliterator::ConfigurationError, /default/)
    end
  end

  describe "what the model is told" do
    let(:base)     { Class.new(Enliterator::Adapters::LLM::Base).new }
    let(:contract) { { "title" => "The title.", "terms" => "The terms." } }

    it "a line under each key that holds several, and nothing else changes" do
      plain  = base.system_for(contract)
      marked = base.system_for(contract, holds_several: %w[terms])
      line   = marked.lines.find { |l| l.include?("HOLDS SEVERAL VALUES") }
      expect(marked.lines[marked.lines.index(line) - 1]).to eq("  - terms: The terms.\n")
      expect(marked.sub("\n#{line.chomp}", "")).to eq(plain)
    end

    it "a block of its own for a facet with an open vocabulary" do
      plain  = base.system_for(nil)
      marked = base.system_for(nil, holds_several: %w[terms sources])
      expect(marked).to start_with(plain)
      expect(marked).to include("HOLDS SEVERAL VALUES").and include("terms, sources")
    end

    it "gets the keys of its own list, or all of them when the facet is open" do
      policy! { keys_hold several: %w[sources] }
      answer!("title", %w[ADD a])
      expect(@reader.told).to eq(%w[terms])
      answer!("title", %w[ADD a], facet: "open")
      expect(@reader.told).to match_array(%w[terms sources])
    end

    it "gets the keys that hold several where it reads" do
      child = Enliterator::Context.create!(key: "child", name: "Child")
      policy! { context("child") { keys_hold several: %w[other] } }
      answer!("title", %w[ADD a], context: child)
      expect(@reader.told).to match_array(%w[terms other])
      answer!("title", %w[ADD a])
      expect(@reader.told).to eq(%w[terms])
    end

    it "reaches the audition too" do
      reader = OneOrSeveralReader.new([])
      bakeoff = Enliterator::Bakeoff.allocate
      bakeoff.instance_variable_set(:@facet, "closed")
      bakeoff.send(:read, reader, widget, "text", nil)
      expect(reader.told).to eq(%w[terms])
    end
  end

  describe "a policy without the line" do
    before do
      Enliterator.configure do |c|
        c.staffing = Enliterator::Staffing::Policy.new do
          facet :closed, tier: "t", terms: { title: "The title.", terms: "The terms." }
          ladder [ "t" ]
        end
      end
    end

    it "tells the reader nothing and writes as before" do
      stand!("title", "a")
      visit = answer!("title", %w[ADD b], %w[ADD c])
      expect(@reader.told).to be_nil
      expect(values("title")).to eq(%w[a b c])
      expect(visit.reload.reconciliation).to eq("added" => %w[title title], "updated" => [], "deleted" => [], "noop" => [])
    end

    it "passes nothing new to a model the host hands in" do
      # Its own method, not a stand-in: the engine looks at what it takes.
      reader = Class.new(OneOrSeveralReader) do
        def tend(holds_several: "not passed", **rest) = super
      end.new([ entry("ADD", "terms", "a") ])
      widget.tend!(facet: "closed", llm: reader)
      expect(reader.told).to eq("not passed")
      expect(values("terms")).to eq([ "a" ])
    end
  end

  it "logs a list that has grown past 100 terms" do
    stand!("terms", (1..100).map { |n| "term #{n}" })
    logged = []
    allow(Enliterator).to receive(:logger).and_return(double("logger").tap { |l|
      %i[info warn error debug].each { |m| allow(l).to receive(m) { |text = nil| logged << text.to_s } }
    })
    answer!("terms", [ "ADD", "one more" ])
    expect(values("terms").first.size).to eq(101)
    expect(logged.grep(/long_list/).size).to eq(1)
    expect(logged.join).not_to include("one more")
  end

  describe "the Atlas" do
    it "resolves a record through a list of identifiers, if the key holds several" do
      policy! { keys_hold several: %w[eo_number] }
      claim = stand!("eo_number", %w[13129 13130])
      node  = Enliterator::Atlas.send(:record_node_id, "Widget", widget.id.to_s)
      index = -> { Enliterator::Atlas.send(:resolution_index, [ claim ], {}, {}) }
      expect(index.call).to eq("13129" => node, "13130" => node)
      policy!
      expect(index.call).to be_empty
    end
  end
end

# Two connections, so these rows are committed for real and taken away again.
RSpec.describe "One value or several, two readings at once" do
  self.use_transactional_tests = false

  after do
    Enliterator::Claim.where(tendable: @widget).update_all(superseded_by_id: nil)
    [ Enliterator::Claim, Enliterator::Visit, Enliterator::Measure ].each { |m| m.where(tendable: @widget).delete_all }
    Widget.where(id: @widget.id).delete_all
  end

  it "leaves one live claim, with the terms of both" do
    Enliterator.configure do |c|
      c.staffing = Enliterator::Staffing::Policy.new do
        assign :open, tier: "t"
        ladder [ "t" ]
        keys_hold several: %w[terms]
      end
    end
    @widget = Widget.create!(title: "Record", body: "Its text.")
    inside, go = Queue.new, Queue.new
    first = Thread.new do
      Widget.connection_pool.with_connection do
        record = Widget.find(@widget.id)
        record.with_claims_lock do
          inside << true
          go.pop
          record.tend!(facet: "open", llm: OneOrSeveralReader.new([ { "op" => "ADD", "key" => "terms", "value" => "a" } ]))
        end
      end
    end
    inside.pop
    second = Thread.new do
      Widget.connection_pool.with_connection do
        Widget.find(@widget.id).tend!(facet: "open", llm: OneOrSeveralReader.new([ { "op" => "ADD", "key" => "terms", "value" => "b" } ]))
      end
    end
    sleep 0.3
    go << true
    [ first, second ].each { |t| t.join(20) }
    expect(Enliterator::Claim.live.where(tendable_id: @widget.id.to_s, key: "terms").map(&:value)).to eq([ %w[a b] ])
  end
end
