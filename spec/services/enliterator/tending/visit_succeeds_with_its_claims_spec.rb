# frozen_string_literal: true

require "rails_helper"
require "openai"

# A visit counts as succeeded only together with what it wrote. If the writing
# fails, the visit fails and nothing of it stays; if the process dies, the visit is
# still `running` and the reaper finds it.
RSpec.describe "A visit succeeds together with its claims" do
  let(:widget) { Widget.create!(title: "W", body: "text") }

  class TogetherStub
    Result = Struct.new(:parsed, :raw, :tokens, keyword_init: true)
    def initialize(claims, confidence: 0.9) = (@claims = claims; @confidence = confidence)
    def model_id = "stub"
    def tend(**) = Result.new(parsed: { "claims" => @claims, "confidence" => @confidence }, raw: {}, tokens: { "total_tokens" => 7 })
  end

  def claim(value, key: "topic", op: "ADD") = { "key" => key, "op" => op, "value" => value, "confidence" => 0.9 }

  def staff!(tiers, lacunae: false)
    Enliterator.configure do |c|
      c.record_lacunae = lacunae
      c.staffing = Enliterator::Staffing::Policy.new do
        facet :summary, tier: tiers.keys.first, terms: { topic: "Topic.", other: "Other." }, required: (lacunae ? [ :topic ] : nil)
        ladder tiers.keys
        verify_floor tiers.keys.last
        promote_when { |visit| visit.confidence.to_f < 0.5 } if respond_to?(:promote_when)
      end
    end
    allow(Enliterator).to receive(:llm).and_call_original
    tiers.each { |tier, stub| allow(Enliterator).to receive(:llm).with(tier: tier).and_return(stub) }
  end

  def tend!(llm: nil)
    Enliterator::Tending::Visitor.new(widget, facet: "summary", llm: llm, embedder: Enliterator::Adapters::Embedder::Null.new).call
  end

  def fail_on_second_claim!(error)
    calls = 0
    allow_any_instance_of(Enliterator::Tending::Visitor).to receive(:create_claim).and_wrap_original do |m, **args|
      raise error if (calls += 1) == 2
      m.call(**args)
    end
  end

  let(:visits) { widget.enliterator_visits.order(:id) }

  context "with staffing" do
    before { staff!({ "cheap" => TogetherStub.new([ claim("a"), claim("b", key: "other") ]) }) }

    it "succeeds with its claims" do
      visit = tend!.reload
      expect(visit).to have_attributes(status: "succeeded", applied: true)
      expect(visit.finished_at).to be_present
      expect(visit.reconciliation["added"]).to eq(%w[topic other])
      expect(widget.enliterator_claims.live.count).to eq(2)
    end

    it "fails, and leaves no claims, when the writing fails" do
      fail_on_second_claim!(RuntimeError.new("boom"))
      expect { tend! }.to raise_error("boom")
      expect(visits.sole).to have_attributes(status: "failed", error: "boom")
      expect(visits.sole.tokens).to include("total_tokens" => 7) # the call was paid for
      expect(widget.enliterator_claims).to be_empty
      expect(widget.last_tended_at(facet: "summary")).to be_nil
    end

    it "says on the visit what was behind an error that says little itself" do
      begin
        begin
          raise OpenSSL::SSL::SSLError, "certificate verify failed"
        rescue OpenSSL::SSL::SSLError
          raise OpenAI::Errors::APIConnectionError.new(url: URI("http://x/"))
        end
      rescue StandardError => e
        behind = e
      end
      fail_on_second_claim!(behind)
      expect { tend! }.to raise_error(OpenAI::Errors::APIConnectionError)
      expect(visits.sole).to have_attributes(status: "deferred", error: "Connection error. (OpenSSL::SSL::SSLError: certificate verify failed)")
    end

    it "fails the visit whatever the error's own words are, and keeps them short" do
      unsayable = RuntimeError.new.tap { |e| e.define_singleton_method(:message) { raise "no words" } }
      { RuntimeError.new("x" * 50_000) => /\Ax{1497}\.\.\.\z/, unsayable => /\ARuntimeError\z/,
        RuntimeError.new("a\0b \xFF") => /\Aab \uFFFD\z/ }.each do |error, kept|
        allow_any_instance_of(Enliterator::Tending::Visitor).to receive(:create_claim).and_raise(error)
        expect { tend! }.to raise_error(RuntimeError)
        expect(visits.order(:created_at).last).to have_attributes(status: "failed", error: kept)
      end
    end

    it "fails the visit also when what was behind it can't be said, and keeps it short" do
      { "x" * 5_000 => 400, nil => 40 }.each do |text, at_most|
        behind = RuntimeError.new(text || "unsayable")
        behind.define_singleton_method(:message) { raise "no words" } if text.nil?
        error = begin
          begin
            raise behind
          rescue RuntimeError
            raise ArgumentError, "it failed"
          end
        rescue ArgumentError => e
          e
        end
        allow_any_instance_of(Enliterator::Tending::Visitor).to receive(:create_claim).and_raise(error)
        expect { tend! }.to raise_error(ArgumentError)
        expect(visits.last.status).to eq("failed")
        expect(visits.last.error).to start_with("it failed")
        expect(visits.last.error.length).to be <= at_most
      end
    end

    it "doesn't say it twice" do
      behind = begin
        begin
          raise "no room"
        rescue RuntimeError
          raise ArgumentError, "it failed: no room"
        end
      rescue ArgumentError => e
        e
      end
      fail_on_second_claim!(behind)
      expect { tend! }.to raise_error(ArgumentError)
      expect(visits.sole.error).to eq("it failed: no room")
    end

    it "does not write the discarded claims when the host saves the record afterwards" do
      fail_on_second_claim!(RuntimeError.new("boom"))
      expect { tend! }.to raise_error("boom")
      widget.update!(title: "saved later")
      expect(Enliterator::Claim.where(tendable: widget)).to be_empty
    end

    it "keeps claims in memory that the host built itself, when the writing fails" do
      own = widget.enliterator_claims.build(key: "mine", value: "v", status: "draft")
      fail_on_second_claim!(RuntimeError.new("boom"))
      expect { tend! }.to raise_error("boom")
      expect(widget.enliterator_claims.target).to eq([ own ])
      widget.save!
      expect(Enliterator::Claim.where(tendable: widget).pluck(:key)).to eq([ "mine" ])
    end

    it "still shows the claims that stand, when the writing fails" do
      Enliterator::Claim.create!(tendable: widget, key: "standing", value: "v", status: "draft")
      fail_on_second_claim!(RuntimeError.new("boom"))
      expect { tend! }.to raise_error("boom")
      expect(widget.enliterator_claims.map(&:key)).to eq([ "standing" ])
    end

    it "shows its claims to a host that had them loaded" do
      widget.enliterator_claims.load
      tend!
      expect(widget.enliterator_claims.map(&:key)).to eq(%w[topic other])
    end

    it "is deferred when the database gave up waiting" do
      fail_on_second_claim!(ActiveRecord::QueryCanceled.new("PG::QueryCanceled: canceling statement due to statement timeout"))
      expect { tend! }.to raise_error(ActiveRecord::QueryCanceled)
      expect(visits.sole.status).to eq("deferred")
    end

    it "is still running when the process dies while it writes" do
      fail_on_second_claim!(Interrupt.new("killed"))
      expect { tend! }.to raise_error(Interrupt)
      expect(visits.sole.status).to eq("running")
      expect(widget.enliterator_claims).to be_empty
    end
  end

  it "keeps a junior visit as succeeded and not applied, also when the senior's writing fails" do
    staff!({ "cheap"   => TogetherStub.new([ claim("junior") ], confidence: 0.1),
             "quality" => TogetherStub.new([ claim("senior"), claim("x", key: "other") ]) })
    fail_on_second_claim!(RuntimeError.new("boom"))
    expect { tend! }.to raise_error("boom")
    expect(visits.pluck(:tier, :status, :applied)).to eq([ [ "cheap", "succeeded", false ], [ "quality", "failed", true ] ])
  end

  it "leaves the known gaps as they were when the writing fails" do
    blank = widget.enliterator_claims.create!(key: "topic", value: "", status: "draft")
    staff!({ "cheap" => TogetherStub.new([ claim("b", key: "other") ]) }, lacunae: true)
    allow_any_instance_of(Enliterator::Tending::Visitor).to receive(:create_claim).and_raise("boom")
    expect { tend! }.to raise_error("boom")
    expect(widget.enliterator_lacunae).to be_empty
    expect(widget.enliterator_claims.live).to eq([ blank ])
  end

  it "leaves no claims without staffing either, and keeps what the call cost" do
    fail_on_second_claim!(RuntimeError.new("boom"))
    expect { tend!(llm: TogetherStub.new([ claim("a"), claim("b", key: "other") ])) }.to raise_error("boom")
    expect(visits.sole).to have_attributes(status: "failed", tokens: { "total_tokens" => 7 })
    expect(visits.sole.reconciliation).to be_blank
    widget.update!(title: "saved later")
    expect(Enliterator::Claim.where(tendable: widget)).to be_empty
  end

  describe "a host that sets a required value while a reading clears the empty one" do
    self.use_transactional_tests = false

    after do
      Enliterator::Claim.where(tendable: widget).update_all(superseded_by_id: nil)
      [ Enliterator::Claim, Enliterator::Lacuna, Enliterator::Visit, Enliterator::Measure ].each { |m| m.where(tendable: widget).delete_all }
      Widget.where(id: widget.id).delete_all
    end

    it "keeps its value" do
      widget.enliterator_claims.create!(key: "topic", value: "", status: "draft")
      staff!({ "cheap" => TogetherStub.new([ claim("") ]) }, lacunae: true)

      host = nil
      # Between the reading's look at the empty claim and its clearing it.
      allow(Enliterator::Lacuna).to receive(:open_or_refresh).and_wrap_original do |m, **args|
        host = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection { Widget.find(widget.id).assert_claim!(key: "topic", value: "host") }
        end
        sleep 0.5 # long enough for a host that doesn't wait to finish
        m.call(**args)
      end
      tend!
      host.value

      expect(widget.enliterator_claims.live.pluck(:value, :locked)).to eq([ [ "host", true ] ])
    end
  end
end
