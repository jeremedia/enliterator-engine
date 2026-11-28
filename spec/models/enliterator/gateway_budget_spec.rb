# frozen_string_literal: true

require "rails_helper"

# v0.90.2 — a spent gateway budget is a BLOCK on the key, not a fault in a record.
RSpec.describe Enliterator::GatewayBudget do
  let(:ctx)    { Enliterator::Context.create!(key: "b", name: "B") }
  let(:budget) { 'litellm.BudgetExceededError: Budget has been exceeded! Current cost: 151.76, Max budget: 150.0' }

  def widget!
    w = Widget.create!(title: "w#{SecureRandom.hex(2)}", body: "b")
    w.place_in_context!(ctx)
    w
  end

  def visit!(status, error: nil, at: Time.current)
    widget!.enliterator_visits.create!(facet: "f", context: ctx, status: status, error: error,
                                       created_at: at, updated_at: at)
  end

  describe ".exhausted?" do
    it "names a budget refusal, and nothing else" do
      expect(described_class.exhausted?(RuntimeError.new(budget))).to be true
      expect(described_class.exhausted?(RuntimeError.new("boom"))).to be false
      expect(described_class.exhausted?(nil)).to be false
    end

    it "counts as unavailable, so heartbeat and visitor defer instead of failing" do
      expect(Enliterator::Adapters::LLM::Bedrock.unavailable?(RuntimeError.new(budget))).to be true
    end
  end

  describe ".blocked?" do
    it "is false with no refusal" do
      expect(described_class.blocked?).to be false
    end

    it "is true after a fresh refusal with no later success" do
      visit!("deferred", error: budget)
      expect(described_class.blocked?).to be true
    end

    it "is false once a success lands after the refusal" do
      visit!("deferred", error: budget, at: 1.hour.ago)
      visit!("succeeded", at: 1.minute.ago)
      expect(described_class.blocked?).to be false
    end

    it "lets a probe through after PROBE_INTERVAL" do
      visit!("deferred", error: budget, at: (described_class::PROBE_INTERVAL + 1.minute).ago)
      expect(described_class.blocked?).to be false
    end

    it "ignores a deferral that is not about budget" do
      visit!("deferred", error: "Net::ReadTimeout")
      expect(described_class.blocked?).to be false
    end
  end

  describe "Heartbeat.open!" do
    it "refuses to open a cycle while blocked, opens no row, and FORCE overrides" do
      visit!("deferred", error: budget)
      expect { Enliterator::Heartbeat.open!(mode: :enqueue) }
        .to raise_error(Enliterator::Heartbeat::Blocked, /budget exhausted/)
        .and(change { Enliterator::Heartbeat.count }.by(0))
      expect { Enliterator::Heartbeat.open!(mode: :enqueue, force: true) }.not_to raise_error
    end
  end

  describe ".announce!" do
    let(:calls) { [] }
    before { Enliterator.configuration.on_gateway_blocked = ->(m) { calls << m } }
    after  { Enliterator.configuration.on_gateway_blocked = nil }

    it "fires once per opening, not per refusal" do
      first = visit!("deferred", error: budget)
      described_class.announce!(first, RuntimeError.new(budget))
      second = visit!("deferred", error: budget)
      described_class.announce!(second, RuntimeError.new(budget))
      expect(calls.size).to eq(1)
      expect(calls.first).to match(/gateway budget exhausted/)
    end

    it "never raises out of a failing hook" do
      Enliterator.configuration.on_gateway_blocked = ->(_) { raise "slack down" }
      v = visit!("deferred", error: budget)
      expect { described_class.announce!(v, RuntimeError.new(budget)) }.not_to raise_error
    end
  end

  describe "Visitor.fail_visit!" do
    it "records a budget refusal as deferred (no per-record backoff) and announces it" do
      calls = []
      Enliterator.configuration.on_gateway_blocked = ->(m) { calls << m }
      visitor = Enliterator::Tending::Visitor.allocate
      allow(visitor).to receive(:log_event)
      allow(visitor).to receive(:facet).and_return("f")
      v = visit!("running")
      visitor.send(:fail_visit!, v, RuntimeError.new(budget))
      expect(v.reload.status).to eq("deferred")
      expect(calls.size).to eq(1)
    ensure
      Enliterator.configuration.on_gateway_blocked = nil
    end
  end
end
