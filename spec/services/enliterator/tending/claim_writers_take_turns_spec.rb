# frozen_string_literal: true

require "rails_helper"

# Whoever writes a record's claims holds the record's lock until the commit, and
# reads what stands only after getting it.
RSpec.describe "Writers of one record's claims take turns" do
  let(:widget) { Widget.create!(title: "W", body: "text") }

  class TurnsStub
    Result = Struct.new(:parsed, :raw, :tokens, keyword_init: true)
    def initialize(claims) = @claims = claims
    def model_id = "stub"
    def tend(**) = Result.new(parsed: { "claims" => @claims, "confidence" => 0.9 }, raw: {}, tokens: {})
  end

  def tend!(*claims, record: widget)
    Enliterator::Tending::Visitor.new(
      record, facet: "summary", llm: TurnsStub.new(claims), embedder: Enliterator::Adapters::Embedder::Null.new
    ).call
  end

  def claim(op, value, key: "topic") = { "key" => key, "op" => op, "value" => value, "confidence" => 0.9 }
  def live = widget.enliterator_claims.live.where(key: "topic")
  def seed(value) = widget.enliterator_claims.create!(key: "topic", value: value, status: "draft")

  # Real connections and real commits: no wrapping test transaction.
  describe "with real connections" do
    self.use_transactional_tests = false

    after do
      Enliterator::Claim.where(tendable: widget).update_all(superseded_by_id: nil)
      [ Enliterator::Claim, Enliterator::Visit, Enliterator::Measure ].each { |m| m.where(tendable: widget).delete_all }
      Widget.where(id: widget.id).delete_all
    end

    # Starts `second` on its own connection while this one holds the record's
    # lock, lets `first` write, and gives the second writer's result.
    def second_writer_after(first, &second)
      thread = nil
      widget.with_claims_lock do
        thread = Thread.new { ActiveRecord::Base.connection_pool.with_connection { second.call(Widget.find(widget.id)) } }
        thread.report_on_exception = false
        sleep 0.5 # long enough for a writer that doesn't wait to finish
        first.call
      end
      thread.value
    end

    it "a reading works from what the first writer left" do
      old = seed("old")
      second_writer_after(-> { old.supersede!(seed("first")) }) { |w| tend!(claim("UPDATE", "second"), record: w) }
      expect(live.pluck(:value)).to eq([ "second" ])
      expect(old.reload.superseded_by.superseded_by).to eq(live.sole)
    end

    it "a host import updates what the first writer left" do
      second_writer_after(-> { seed("first") }) { |w| w.assert_claim!(key: "topic", value: "host") }
      expect(live.pluck(:value)).to eq([ "host" ])
    end

    it "a correction refuses when the claim is no longer live" do
      old   = seed("old")
      stale = Enliterator::Claim.find(old.id)
      expect {
        second_writer_after(-> { old.supersede!(seed("first")) }) { |w| w.correct_claim!(stale, value: "human") }
      }.to raise_error(Enliterator::Claim::AlreadySuperseded)
      expect(live.pluck(:value)).to eq([ "first" ])
    end

    describe "inside a transaction the caller opened" do
      def on_another_connection
        Thread.new { ActiveRecord::Base.connection_pool.with_connection { yield } }.value
      end

      def lock_free?
        on_another_connection do
          Enliterator::Claim.transaction do
            name = Enliterator::Claim.connection.quote("enliterator_claims:Widget:#{widget.id}")
            Enliterator::Claim.connection.select_value("SELECT pg_try_advisory_xact_lock(hashtextextended(#{name}, 0))")
          end
        end
      end

      it "a failed reading leaves nothing, even when the caller catches the error and commits" do
        seed("old")
        allow_any_instance_of(Enliterator::Claim).to receive(:supersede!).and_raise("boom")
        ActiveRecord::Base.transaction do
          widget.update!(title: "the caller's own write")
          expect { tend!(claim("ADD", "new", key: "other"), claim("UPDATE", "new")) }.to raise_error("boom")
        end

        on_another_connection do
          expect(Enliterator::Claim.where(tendable: widget).pluck(:key, :value)).to eq([ [ "topic", "old" ] ])
          expect(Widget.find(widget.id).title).to eq("the caller's own write")
        end
      end

      it "the lock is held until the caller commits" do
        ActiveRecord::Base.transaction do
          expect(lock_free?).to be(true)
          tend!(claim("ADD", "new"))
          expect(lock_free?).to be(false)
        end
        expect(lock_free?).to be(true)
      end
    end
  end

  describe "an error in the middle" do
    before do
      seed("old")
      allow_any_instance_of(Enliterator::Claim).to receive(:supersede!).and_raise("boom")
    end

    it "leaves none of a reading's claims" do
      expect { tend!(claim("ADD", "new", key: "other"), claim("UPDATE", "new")) }.to raise_error("boom")
      expect(widget.enliterator_claims.pluck(:key, :value)).to eq([ [ "topic", "old" ] ])
    end

    it "leaves no half correction" do
      expect { widget.correct_claim!(live.sole, value: "human") }.to raise_error("boom")
      expect(widget.enliterator_claims.pluck(:value)).to eq([ "old" ])
    end
  end
end
