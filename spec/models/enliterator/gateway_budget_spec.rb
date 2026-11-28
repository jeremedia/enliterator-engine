# frozen_string_literal: true

require "rails_helper"
require "rake"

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

    it "fires once for a burst, not per refusal" do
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

  describe "announce! across probes" do
    let(:calls) { [] }
    before { Enliterator.configuration.on_gateway_blocked = ->(m) { calls << m } }
    after  { Enliterator.configuration.on_gateway_blocked = nil }

    it "a refusal moments after another is the same beat: no second announce" do
      visit!("deferred", error: budget, at: 1.minute.ago)
      v = visit!("deferred", error: budget)
      described_class.announce!(v, RuntimeError.new(budget))
      expect(calls).to be_empty
    end

    it "the LOWEST id of a concurrent burst announces (kills id< -> id<>)" do
      first  = visit!("deferred", error: budget)
      second = visit!("deferred", error: budget)
      described_class.announce!(first, RuntimeError.new(budget))
      described_class.announce!(second, RuntimeError.new(budget))
      expect(calls.size).to eq(1)
    end

    it "the next probe refusal hours later announces again (a lost alert is retried)" do
      visit!("deferred", error: budget, at: 6.hours.ago)
      v = visit!("deferred", error: budget)
      described_class.announce!(v, RuntimeError.new(budget))
      expect(calls.size).to eq(1)
    end

    it "a refusal after a recovery announces" do
      visit!("deferred", error: budget, at: 3.hours.ago)
      visit!("succeeded", at: 2.hours.ago)
      v = visit!("deferred", error: budget)
      described_class.announce!(v, RuntimeError.new(budget))
      expect(calls.size).to eq(1)
    end
  end

  describe "TendingVisitJob" do
    let(:widget) { widget! }

    it "swallows a budget refusal instead of retrying it" do
      allow(widget).to receive(:tend!).and_raise(RuntimeError, budget)
      expect { Enliterator::TendingVisitJob.new.perform(widget, "f") }.not_to raise_error
    end

    it "still raises any other error (so retry_on keeps working)" do
      allow(widget).to receive(:tend!).and_raise(RuntimeError, "boom")
      expect { Enliterator::TendingVisitJob.new.perform(widget, "f") }.to raise_error("boom")
    end

    it "makes no LLM call at all while the circuit is open" do
      visit!("deferred", error: budget)
      expect(widget).not_to receive(:tend!)
      Enliterator::TendingVisitJob.new.perform(widget, "f")
    end
  end

  describe "rake enliterator:heartbeat while blocked" do
    before do
      Rails.application.load_tasks unless Rake::Task.task_defined?("enliterator:heartbeat")
      Rake::Task["enliterator:heartbeat"].reenable
    end

    it "logs and returns (exit 0) instead of aborting, and opens no row" do
      visit!("deferred", error: budget)
      expect { Rake::Task["enliterator:heartbeat"].invoke }
        .not_to raise_error
      expect(Enliterator::Heartbeat.count).to eq(0)
    end
  end

  describe "a prod-shaped probe beat (considerer ON) with the budget still spent" do
    class BudgetDecideLLM
      attr_reader :calls
      def initialize = @calls = 0
      def model_id = "m"
      def tend(**) = (@calls += 1; raise "litellm.BudgetExceededError: Budget has been exceeded!")
      def decide(**) = (@calls += 1; raise "litellm.BudgetExceededError: Budget has been exceeded!")
    end

    it "makes exactly ONE refused call: the tend, and no decide/consider after the break" do
      llm = BudgetDecideLLM.new
      Enliterator.configure do |c|
        c.tending_facets = []
        c.staffing = Enliterator::Staffing::Policy.new do
          context "b" do
            facet :f, tier: "cheap", terms: { t: "T" }
          end
          ladder [ "cheap" ]
          verify_floor "cheap"
        end
      end
      allow(Enliterator).to receive(:llm).and_call_original
      allow(Enliterator).to receive(:llm).with(tier: "cheap").and_return(llm)
      4.times { widget! }
      # pending suggestions in 4 scopes, so consider! would decide 4 times
      4.times do |i|
        c = Enliterator::Context.create!(key: "s#{i}", name: "S#{i}")
        w = Widget.create!(title: "sg#{i}", body: "b")
        Enliterator::Suggestion.create!(tendable: w, facet: "f", context: c, proposed_key: "k#{i}",
                                        example_value: { "x" => 1 }, status: "pending")
      end
      expect(Enliterator::Suggestion.pending.distinct.pluck(:context_id).size).to eq(4)

      row = Enliterator::Heartbeat.beat!(budget: 1_000_000)   # considerer ON

      expect(llm.calls).to eq(1)
      expect(row.warnings.join).to match(/skipped this beat/)
      expect(row.warnings.join).not_to match(/aws sso login/)
    end
  end

  describe "a probe beat with the budget still spent" do
    class BudgetStubLLM
      attr_reader :calls
      def initialize = @calls = 0
      def model_id = "m"
      def tend(**) = (@calls += 1; raise "litellm.BudgetExceededError: Budget has been exceeded!")
    end

    it "makes exactly ONE gateway call however many items are pending (sync)" do
      llm = BudgetStubLLM.new
      Enliterator.configure do |c|
        c.tending_facets = []
        c.staffing = Enliterator::Staffing::Policy.new do
          context "b" do
            facet :f, tier: "cheap", terms: { t: "T" }
          end
          ladder [ "cheap" ]
          verify_floor "cheap"
        end
      end
      allow(Enliterator).to receive(:llm).and_call_original
      allow(Enliterator).to receive(:llm).with(tier: "cheap").and_return(llm)
      8.times { widget! }

      row = Enliterator::Heartbeat.beat!(budget: 1_000_000, skip_consider: true)

      expect(llm.calls).to eq(1)
      expect(row.warnings.join).to match(/gateway budget exhausted/)
      expect(described_class.blocked?).to be true
    end
  end
end
