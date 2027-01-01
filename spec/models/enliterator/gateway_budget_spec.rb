# frozen_string_literal: true

require "rails_helper"
require "rake"

# v0.90.2 — a spent gateway budget is a BLOCK on the key, not a fault in a record.
RSpec.describe Enliterator::GatewayBudget do
  include ActiveSupport::Testing::TimeHelpers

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

  # The host has no shared cache: the circuit reads the visits.
  describe "without a real cache" do
    include ActiveSupport::Testing::TimeHelpers

    let(:sent) { [] }
    let(:client) do
      calls = sent
      Class.new { define_method(:create) { |**| calls << 1; raise "litellm.BudgetExceededError: Budget has been exceeded!" if calls.size == 1; :answered } }.new
    end

    def refused_visit!(at:) = visit!("deferred", error: budget, at: at)

    # As the visitor stores it when the engine itself refuses.
    def locally_refused_visit!(at: Time.current)
      described_class.guard(client).create
    rescue described_class::Blocked => e
      visit!("deferred", error: e.message, at: at)
    end

    before { expect(described_class.cache).to be_nil }

    it "a try during the stop doesn't make it longer" do
      refused_visit!(at: (described_class::PROBE_INTERVAL - 1.minute).ago)
      locally_refused_visit!
      expect(sent).to be_empty
      expect(described_class.blocked?).to be true
      travel(2.minutes) { expect(described_class.blocked?).to be false }
    end

    it "clear! lets the next call out, keeps the visits, and a new refusal stops again" do
      old = refused_visit!(at: 1.hour.ago)
      expect(described_class.clear!).to be true
      expect(described_class.blocked?).to be false
      expect { described_class.guard(client).create }.to raise_error(/Budget has been exceeded/)
      expect(sent.size).to eq(1)
      expect(old.reload).to have_attributes(status: "deferred")
      expect(old.error).to include(budget)
      refused_visit!(at: Time.current)
      expect(described_class.blocked?).to be true
    end

    it "a forced beat is the probe here too" do
      refused_visit!(at: 1.hour.ago)
      expect { Enliterator::Heartbeat.open!(budget: 1) }.to raise_error(Enliterator::Heartbeat::Blocked)
      Enliterator::Heartbeat.open!(budget: 1, force: true)
      expect(described_class.blocked?).to be false
    end
  end

  describe "the clear task" do
    before { Rails.application.load_tasks if Rake::Task.tasks.none? { |t| t.name == "enliterator:gateway_budget:clear" } }

    def run_task
      task = Rake::Task["enliterator:gateway_budget:clear"].tap(&:reenable)
      expect { task.invoke }.to output(yield).to_stdout
    end

    it "says so when it was closed, wasn't open, or is still open" do
      visit!("deferred", error: budget)
      run_task { /CLEARED/ }
      run_task { /was not open/ }
      allow(described_class).to receive(:blocked?).and_return(true)
      run_task { /STILL OPEN/ }
    end

    it "says that a cache inside each process can't be cleared from here" do
      allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
      run_task { /only.*this process/ }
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

  # A usable shared cache (the dummy app runs a null store; Spine prod runs solid_cache).
  let(:store) { ActiveSupport::Cache::MemoryStore.new }
  def with_cache! = allow(described_class).to receive(:cache).and_return(store)

  describe "note_refusal! (the single noting point)" do
    let(:calls) { [] }
    before { with_cache!; Enliterator.configuration.on_gateway_blocked = ->(m) { calls << m } }
    after  { Enliterator.configuration.on_gateway_blocked = nil }

    it "opens the circuit and announces ONCE for a burst" do
      3.times { described_class.note_refusal!(RuntimeError.new(budget)) }
      expect(described_class.blocked?).to be true
      expect(calls.size).to eq(1)
      expect(calls.first).to match(/gateway budget exhausted/)
    end

    it "announces again at the next probe (the burst window lapsed): a lost alert is retried" do
      described_class.note_refusal!(RuntimeError.new(budget))
      store.delete(described_class::ANNOUNCE_KEY)
      described_class.note_refusal!(RuntimeError.new(budget))
      expect(calls.size).to eq(2)
    end

    it "the marker's TTL is the probe interval: after it lapses the circuit is closed for one probe" do
      described_class.note_refusal!(RuntimeError.new(budget))
      store.delete(described_class::MARK_KEY)
      expect(described_class.blocked?).to be false
    end

    it "ignores a non-budget error" do
      expect(described_class.note_refusal!(RuntimeError.new("boom"))).to be false
      expect(described_class.blocked?).to be false
    end

    it "our own local Blocked refusal does not re-announce" do
      described_class.note_refusal!(RuntimeError.new(budget))
      store.delete(described_class::ANNOUNCE_KEY)   # a fresh burst window: a REAL refusal would announce
      expect { described_class.note_refusal!(Enliterator::GatewayBudget::Blocked.new(budget)) }
        .not_to change { calls.size }
    end

    it "never raises out of a failing hook" do
      Enliterator.configuration.on_gateway_blocked = ->(_) { raise "slack down" }
      expect { described_class.note_refusal!(RuntimeError.new(budget)) }.not_to raise_error
    end

    it "gives the gateway's own words to the host's hook and never to the log" do
      lines = []
      logger = Logger.new(IO::NULL)
      allow(logger).to receive(:error) { |line| lines << line }
      Enliterator.configuration.logger = logger
      described_class.note_refusal!(RuntimeError.new("#{budget} MARKER-SPEND"))
      Enliterator.configuration.on_gateway_blocked = ->(_) { raise "MARKER-HOOK" }
      store.delete(described_class::ANNOUNCE_KEY)
      described_class.note_refusal!(RuntimeError.new("#{budget} MARKER-SPEND"))
      allow(store).to receive(:write).and_raise("MARKER-CACHE")
      described_class.note_refusal!(RuntimeError.new(budget))

      expect(calls.first).to include("MARKER-SPEND")
      expect(lines.join("\n")).to match(/gateway budget exhausted/).and match(/hook failed: RuntimeError/).and match(/note_refusal! failed: RuntimeError/)
      expect(lines.join("\n")).not_to include("MARKER")
    ensure
      Enliterator.configuration.logger = nil
    end
  end

  describe "Visitor.fail_visit! (visit path)" do
    it "records a budget refusal as deferred and notes it" do
      with_cache!
      calls = []
      Enliterator.configuration.on_gateway_blocked = ->(m) { calls << m }
      visitor = Enliterator::Tending::Visitor.allocate
      allow(visitor).to receive(:log_event)
      allow(visitor).to receive(:facet).and_return("f")
      v = visit!("running")
      visitor.send(:fail_visit!, v, RuntimeError.new(budget))
      expect(v.reload.status).to eq("deferred")
      expect(calls.size).to eq(1)
      expect(described_class.blocked?).to be true
    ensure
      Enliterator.configuration.on_gateway_blocked = nil
    end
  end

  describe "the adapter seam (Guard)" do
    class FakeCompletions
      attr_reader :sent
      def initialize(err) = (@err = err; @sent = 0)
      def create(**) = (@sent += 1; raise @err if @err; :ok)
    end
    class FakeClient
      attr_reader :completions
      def initialize(err = nil) = @completions = FakeCompletions.new(err)
      def chat = Struct.new(:completions).new(@completions)
    end

    before { with_cache! }

    it "a refusal anywhere opens the circuit; later calls are refused LOCALLY, before the network" do
      fake = FakeClient.new(RuntimeError.new(budget))
      g = described_class.guard(fake)
      expect { g.chat.completions.create(model: "m") }.to raise_error(/Budget/)
      3.times { expect { g.chat.completions.create(model: "m") }.to raise_error(Enliterator::GatewayBudget::Blocked) }
      expect(fake.completions.sent).to eq(1)
    end

    it "a call passes through while the circuit is closed (the probe after the marker lapses)" do
      described_class.note_refusal!(RuntimeError.new(budget))
      store.delete(described_class::MARK_KEY)
      fake = FakeClient.new
      expect(described_class.guard(fake).chat.completions.create(model: "m")).to eq(:ok)
      expect(fake.completions.sent).to eq(1)
    end

    it "the real Gateway and OpenAI-embedder clients are built behind the guard" do
      gw = Enliterator::Adapters::LLM::Gateway.new(tier: "t", base_url: "http://x/v1", api_key: "k")
      expect(gw.send(:client)).to be_a(Enliterator::GatewayBudget::Guard)
      em = Enliterator::Adapters::Embedder::OpenAI.new(api_key: "k", base_url: Enliterator.configuration.gateway_base_url)
      expect(em.send(:client)).to be_a(Enliterator::GatewayBudget::Guard)
    end

    it "a non-budget error passes through untouched and opens nothing" do
      g = described_class.guard(FakeClient.new(RuntimeError.new("boom")))
      expect { g.chat.completions.create }.to raise_error("boom")
      expect(described_class.blocked?).to be false
    end
  end

  describe "when calls work again" do
    let(:calls) { [] }
    before { with_cache!; Enliterator.configuration.on_gateway_recovered = ->(m) { calls << m } }
    after  { Enliterator.configuration.on_gateway_recovered = nil }

    def refuse!(key = "a")
      described_class.guard(FakeClient.new(RuntimeError.new(budget)), key: key).chat.completions.create(model: "m")
    rescue RuntimeError
      nil
    end

    def lapse! = store.delete(described_class::MARK_KEY)
    def succeed!(key = "a") = described_class.guard(FakeClient.new, key: key).chat.completions.create(model: "m")

    it "a call with another key proves nothing: only the one that was refused" do
      refuse!("a")
      lapse!
      succeed!("b")
      succeed!(nil)
      expect(calls).to be_empty
      succeed!("a")
      expect(calls.size).to eq(1)
    end

    it "the real clients carry their key's mark: the same for the same key and address, without the key itself" do
      url    = Enliterator.configuration.gateway_base_url = "http://x/v1"
      gate   = ->(k) { Enliterator::Adapters::LLM::Gateway.new(tier: "t", base_url: url, api_key: k).send(:client) }
      embed  = ->(k) { Enliterator::Adapters::Embedder::OpenAI.new(api_key: k, base_url: "#{url}/").send(:client) }
      mark   = ->(client) { client.instance_variable_get(:@key) }
      expect(mark[gate["sk-one"]]).to be_present.and eq(mark[embed["sk-one"]])
      expect(mark[gate["sk-one"]]).not_to eq(mark[gate["sk-two"]])
      expect(mark[gate["sk-one"]]).not_to include("sk-one")
    end

    it "tells the host once, at the first call that succeeds, and how long it lasted" do
      travel_to(Time.utc(2027, 1, 1)) { refuse! }
      travel_to(Time.utc(2027, 1, 3, 12)) do
        lapse!
        3.times { succeed! }
      end
      expect(calls).to eq([ "[enliterator] gateway budget works again — calls succeed, the first refusal was 2.5 days ago (2027-01-01 00:00Z)" ])
    end

    it "counts from the first refusal, however many probes were refused after it" do
      travel_to(Time.utc(2027, 1, 1)) { refuse! }
      travel_to(Time.utc(2027, 1, 2)) { lapse!; refuse! }
      travel_to(Time.utc(2027, 1, 2, 12)) { lapse!; succeed! }
      expect(calls.first).to include("1.5 days ago (2027-01-01 00:00Z)")
    end

    it "says nothing when there was no refusal" do
      succeed!
      expect(calls).to be_empty
    end

    it "says nothing for a call that was under way when the budget ran out" do
      refuse!
      client = described_class.guard(FakeClient.new, key: "a")
      allow(described_class).to receive(:blocked?).and_return(false)   # it was let through before the refusal
      client.chat.completions.create(model: "m")
      expect(calls).to be_empty
      allow(described_class).to receive(:blocked?).and_call_original
      lapse!
      succeed!
      expect(calls.size).to eq(1)
    end

    it "still says it after the circuit was closed by hand, when a call has really succeeded" do
      refuse!
      described_class.clear!
      expect(calls).to be_empty
      succeed!
      expect(calls.size).to eq(1)
    end

    it "says nothing when the probe fails for another reason" do
      refuse!
      lapse!
      expect { described_class.guard(FakeClient.new(RuntimeError.new("boom")), key: "a").chat.completions.create }.to raise_error("boom")
      expect(calls).to be_empty
    end

    it "says nothing after an error that had nothing to do with the budget" do
      expect { described_class.guard(FakeClient.new(RuntimeError.new("boom")), key: "a").chat.completions.create }.to raise_error("boom")
      succeed!
      expect(calls).to be_empty
    end

    it "says it again after the next time" do
      2.times { refuse!; lapse!; succeed! }
      expect(calls.size).to eq(2)
    end

    it "never breaks the call that succeeded: not by a failing hook, not by a failing cache" do
      refuse!
      lapse!
      Enliterator.configuration.on_gateway_recovered = ->(_) { raise "slack down" }
      expect(succeed!).to eq(:ok)
      refuse!
      lapse!
      allow(store).to receive(:read).and_raise("cache down")
      expect(succeed!).to eq(:ok)
    end

    it "is said in the log, where there is no hook too" do
      lines = []
      logger = Logger.new(IO::NULL)
      allow(logger).to receive(:warn) { |line| lines << line }
      Enliterator.configuration.logger = logger
      Enliterator.configuration.on_gateway_recovered = nil
      refuse!
      lapse!
      succeed!
      expect(lines).to contain_exactly(a_string_including("gateway budget works again"))
    ensure
      Enliterator.configuration.logger = nil
    end
  end

  describe "closing the circuit by hand (review r4)" do
    before { allow(described_class).to receive(:cache).and_return(store) }

    it "clear! closes it; a FORCED beat is the probe and sends exactly one call" do
      described_class.note_refusal!(RuntimeError.new(budget))
      expect(described_class.blocked?).to be true
      expect { Enliterator::Heartbeat.open! }.to raise_error(Enliterator::Heartbeat::Blocked, /next probe after/)
      Enliterator::Heartbeat.open!(force: true)
      expect(described_class.blocked?).to be false
    end

    it "the Blocked message and the Guard's local refusal both say when, and how to clear" do
      described_class.note_refusal!(RuntimeError.new(budget))
      expect { Enliterator::Heartbeat.open! }.to raise_error(/FORCE=1 or `rake enliterator:gateway_budget:clear`/)
      g = described_class.guard(FakeClient.new)
      expect { g.chat.completions.create }
        .to raise_error(Enliterator::GatewayBudget::Blocked, /next probe after \d{4}-\d\d-\d\d \d\d:\d\dZ.*enliterator:gateway_budget:clear/)
    end

    it "stream_raw is guarded too" do
      described_class.note_refusal!(RuntimeError.new(budget))
      fake = Class.new { def stream_raw(**) = raise("reached the network") }.new
      expect { described_class.guard(fake).stream_raw(model: "m") }.to raise_error(Enliterator::GatewayBudget::Blocked)
    end

    it "the rake task clears the marker" do
      Rails.application.load_tasks unless Rake::Task.task_defined?("enliterator:gateway_budget:clear")
      Rake::Task["enliterator:gateway_budget:clear"].reenable
      described_class.note_refusal!(RuntimeError.new(budget))
      expect { Rake::Task["enliterator:gateway_budget:clear"].invoke }.to output(/CLEARED/).to_stdout
      expect(described_class.blocked?).to be false
    end

    it "the embedder guard ignores a trailing slash on the base url" do
      em = Enliterator::Adapters::Embedder::OpenAI.new(api_key: "k", base_url: Enliterator.configuration.gateway_base_url.to_s.chomp("/") + "/")
      expect(em.send(:client)).to be_a(Enliterator::GatewayBudget::Guard)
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

  describe "a refusal first seen OUTSIDE work_items! (review r3: empty plan, held scopes)" do
    class GuardedDecideLLM
      attr_reader :sent
      def initialize(budget_msg)
        @fake = FakeClient.new(RuntimeError.new(budget_msg))
        @guard = Enliterator::GatewayBudget.guard(@fake)
      end
      def sent = @fake.completions.sent
      def model_id = "m"
      def tend(**) = @guard.chat.completions.create(model: "m")
      def decide(**) = @guard.chat.completions.create(model: "m")
    end

    it "1 call, circuit open, 1 announce, and the NEXT beat is Blocked" do
      allow(described_class).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
      calls = []
      Enliterator.configuration.on_gateway_blocked = ->(m) { calls << m }
      llm = GuardedDecideLLM.new(budget)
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
      # nothing to tend (empty plan), four scopes with held suggestions
      4.times do |i|
        c = Enliterator::Context.create!(key: "a-private-record-title-#{i}", name: "A private record title #{i}")
        w = Widget.create!(title: "hg#{i}", body: "b")
        w.update_columns(created_at: 90.days.ago, updated_at: 90.days.ago)
        Enliterator::Suggestion.create!(tendable: w, facet: "f", context: c, proposed_key: "k#{i}",
                                        example_value: { "x" => 1 }, status: "pending")
      end

      row = Enliterator::Heartbeat.beat!(budget: 1_000, force: true)

      expect(llm.sent).to eq(1)
      expect(described_class.blocked?).to be true
      expect(calls.size).to eq(1)
      expect(row.warnings.join).to match(/budget exhausted/)
      expect(row.warnings.join).to match(/conservator, audit, repeat and warm skipped/)
      # The row keeps the context's key; the log gets its id (a key can be a record's own title).
      expect(row.warnings.join).to match(/considerer a-private-record-title-\d: gateway budget exhausted/)
      expect(LogWatch::LINES.join("\n")).to match(/considerer context #\d+: gateway budget exhausted/)
      expect(LogWatch::LINES.join("\n")).not_to include("a-private-record-title")
      expect { Enliterator::Heartbeat.open! }.to raise_error(Enliterator::Heartbeat::Blocked)
    ensure
      Enliterator.configuration.on_gateway_blocked = nil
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
