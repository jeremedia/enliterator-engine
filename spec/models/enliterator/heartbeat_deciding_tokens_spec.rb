# frozen_string_literal: true

require "rails_helper"

# The calls a cycle makes besides its readings (considerer, conservator, examiner)
# used to cost tokens nobody saw, and the considerer asked again every cycle about
# terms it had already put before a person.
RSpec.describe "What a cycle spends on decisions" do
  # Through the real Gateway adapter: the count is taken from the answer itself.
  class DecidingClient
    attr_reader :asked
    attr_accessor :slate, :usage, :fail_with

    def initialize(slate: [], usage: { "prompt_tokens" => 900, "completion_tokens" => 100, "total_tokens" => 1_000 })
      @slate = slate
      @usage = usage
      @asked = []
    end

    def chat        = self
    def completions = self

    def create(**kwargs)
      raise fail_with if fail_with
      @asked << kwargs[:messages].last[:content]
      { "usage" => usage, "choices" => [ { "message" => { "tool_calls" => [
        { "type" => "function", "function" => { "name" => "recommend_vocabulary",
                                                "arguments" => JSON.generate("recommendations" => slate) } }
      ] } } ] }.compact
    end
  end

  let(:client) { DecidingClient.new(slate: slate) }
  let(:slate)  { [ verdict("keywords", "approve") ] }
  let(:widget) { Widget.create!(title: "A", body: "x") }

  before do
    Enliterator.configure do |c|
      c.tending_facets = []
      c.staffing = Enliterator::Staffing::Policy.new do
        context("unused") { facet :nothing, tier: "cheap", terms: { summary: "An abstract." } }
        ladder [ "cheap" ]
      end
    end
    gateway = Enliterator::Adapters::LLM::Gateway.new(tier: "cheap", base_url: "http://x/v1", api_key: "k", client: client)
    allow(Enliterator).to receive(:llm).and_return(gateway)
  end

  def verdict(key, decision, confidence: 0.9, **more)
    { "proposed_key" => key, "decision" => decision, "rationale" => "r", "confidence" => confidence }.merge(more.transform_keys(&:to_s))
  end

  def propose!(key, context: nil, **attrs)
    Enliterator::Suggestion.create!(tendable: widget, facet: "nothing", proposed_key: key, context: context,
                                    rationale: "why #{key}", status: "pending", **attrs)
  end

  def beat! = Enliterator::Heartbeat.beat!(budget: 10_000)

  describe "the count" do
    it "is on the cycle's row, apart from the tokens of the readings" do
      propose!("keywords")
      row = beat!
      expect(row.tokens_spent).to include(
        "total" => 0, "deciding" => { "total" => 1_000, "calls" => 1, "considerer" => 1_000 }
      )
    end

    it "adds up the batches" do
      Enliterator.configuration.considerer_batch_size = 1
      propose!("keywords")
      propose!("places")
      expect(beat!.tokens_spent["deciding"]).to eq("total" => 2_000, "calls" => 2, "considerer" => 2_000)
    end

    it "names the conservator's and the examiner's calls apart, a repeated examination with the examiner's" do
      ask = -> { Enliterator.llm(tier: "cheap").decide(messages: [ { content: "x" } ], schema: {}, tool_name: "t") }
      allow_any_instance_of(Enliterator::Heartbeat).to receive(:condition_adopted?).and_return(true)
      allow_any_instance_of(Enliterator::Conservator).to receive(:assess!) { ask.call; {} }
      Enliterator.configuration.heartbeat_audit_sample = 1
      Enliterator.configuration.audit_repeat_sample = 1
      allow(Enliterator::Audit).to receive(:sample).and_return(claims: [ Enliterator::Claim.new ], allocation: {})
      allow_any_instance_of(Enliterator::Audit::Examiner).to receive(:examine!) { ask.call; :blank_source }
      allow(Enliterator::AuditRepeat).to receive(:run!) { ask.call; {} }

      expect(beat!.tokens_spent["deciding"]).to eq("total" => 3_000, "calls" => 3, "conservator" => 1_000, "audit" => 2_000)
    end

    it "ends with the phase: a later call outside a cycle is nobody's" do
      tally = {}
      Enliterator::DecidingTokens.collect(tally, as: "a") { Enliterator::DecidingTokens.note("total" => 5) }
      Enliterator::DecidingTokens.note("total" => 7)
      expect(tally).to eq("total" => 5, "calls" => 1, "a" => 5)
    end

    it "is absent when no such call was made" do
      expect(beat!.tokens_spent).not_to have_key("deciding")
    end

    it "says how many calls came back without a token count" do
      client.usage = nil
      propose!("keywords")
      expect(beat!.tokens_spent["deciding"]).to include("total" => 0, "calls" => 1, "uncounted" => 1)
    end

    it "keeps what was spent before a cycle fails" do
      Enliterator.configuration.considerer_batch_size = 1
      propose!("keywords")
      propose!("places")
      calls = 0
      allow(client).to receive(:create).and_wrap_original do |original, **kwargs|
        raise "broken answer" if (calls += 1) == 2
        original.call(**kwargs)
      end
      expect { beat! }.to raise_error("broken answer")
      expect(Enliterator::Heartbeat.last.tokens_spent["deciding"]).to include("total" => 1_000, "calls" => 1)
    end

    it "is shown with the cycle on the Heartbeat page's data, not added to the readings' total" do
      propose!("keywords")
      beat!
      expect(Enliterator::Brief.report(since: 1.hour.ago)[:heartbeats].last).to include(tokens: 0, deciding_tokens: 1_000)
    end
  end

  describe "a term that waits for a person" do
    before { propose!("keywords") }

    it "isn't asked about again while nothing has changed" do
      2.times { beat! }
      expect(client.asked.size).to eq(1)
      expect(Enliterator::ProposedTerm.find_by(proposed_key: "keywords").recommended_decision).to eq("approve")
      expect(Enliterator::Suggestion.pending.count).to eq(1)
    end

    it "says in the cycle's outcome how many it left alone" do
      beat!
      expect(beat!.considerer["root"]).to include("considered" => 0, "unchanged" => 1)
    end

    it "is asked about again when another record proposes it" do
      beat!
      propose!("keywords")
      beat!
      expect(client.asked.size).to eq(2)
    end

    it "is asked about again after a curator has settled any term, since there may be a new term to map to" do
      propose!("places")
      client.slate = [ verdict("keywords", "approve"), verdict("places", "approve") ]
      beat!
      Enliterator::Suggestion.approve_key!("places")
      beat!
      expect(client.asked.size).to eq(2)
      expect(client.asked.last).to include("keywords")
      expect(client.asked.last).not_to include("places")
    end

    it "is asked about again when its recommendation has been taken back" do
      beat!
      Enliterator::ProposedTerm.find_by(proposed_key: "keywords").clear_recommendation!
      beat!
      expect(client.asked.size).to eq(2)
    end

    it "is asked about again when the model gave no verdict on it" do
      client.slate = []
      2.times { beat! }
      expect(client.asked.size).to eq(2)
    end

    it "is asked about in every context it is open in, since a recommendation doesn't say which one it was for" do
      other = Enliterator::Context.create!(key: "other", name: "Other")
      propose!("keywords", context: other)
      2.times { beat! }
      expect(client.asked.size).to eq(4)
    end

    it "still goes along when somebody runs the considerer by hand" do
      beat!
      Enliterator::Considerer.new.consider!
      expect(client.asked.size).to eq(2)
    end
  end
end
