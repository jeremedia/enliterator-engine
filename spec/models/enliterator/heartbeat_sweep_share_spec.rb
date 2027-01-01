# frozen_string_literal: true

require "rails_helper"

# The sweep rereads records whose last reading is older than stale_after, whether
# or not they changed. heartbeat_sweep_monthly_tokens gives it a share of its own
# per calendar month (UTC), so rereading can't use up what new text needs.
RSpec.describe "The sweep's monthly share" do
  include ActiveSupport::Testing::TimeHelpers

  let(:root) { Enliterator::Context.create!(key: "library", name: "Library") }
  let(:ctx)  { Enliterator::Context.create!(key: "reports", name: "Reports", parent: root) }

  before do
    Enliterator.configure do |c|
      c.tending_facets = []
      c.stale_after = 30.days
      c.heartbeat_neighbor_threshold = 1_000   # keep the neighborhood trigger out of it
      c.staffing = Enliterator::Staffing::Policy.new do
        context "reports" do
          facet :analysis, tier: "cheap", terms: { issue: "The issue." }
        end
        ladder [ "cheap" ]
        verify_floor "cheap"
      end
    end
  end

  around { |example| travel_to(Time.utc(2027, 1, 20, 12)) { example.run } }

  def widget!(title)
    w = Widget.create!(title: title, body: "b")
    w.update_columns(created_at: 1.year.ago, updated_at: 1.year.ago)
    w.place_in_context!(ctx)
    w
  end

  def visit!(record, at:, reason: "frontier", total: 100, applied: true)
    record.enliterator_visits.create!(
      facet: "analysis", context: ctx, status: "succeeded", applied: applied, tier: "cheap", reason: reason,
      tokens: { "input" => total, "output" => 0, "total" => total },
      created_at: at, updated_at: at, started_at: at, finished_at: at + 5.seconds
    )
  end

  def stale!(count)
    Array.new(count) { |i| widget!("stale #{i}").tap { |w| visit!(w, at: (100 - i).days.ago) } }
  end

  def share!(tokens) = Enliterator.configuration.heartbeat_sweep_monthly_tokens = tokens
  def plan           = Enliterator::Heartbeat.plan(budget: 10_000)
  def swept(a_plan)  = a_plan.items.select { |i| i.reason == "sweep" }
  def notes(a_plan)  = a_plan.warnings.grep(/monthly share/)

  it "is unset by default, and then limits nothing and says nothing" do
    stale!(3)
    expect(Enliterator.configuration.heartbeat_sweep_monthly_tokens).to be_nil
    expect(swept(plan).size).to eq(3)
    expect(notes(plan)).to be_empty
  end

  it "plans no more rereading than the share has left, oldest first" do
    records = stale!(5)
    share!(250)   # 100 tokens a reading
    expect(swept(plan).map(&:tendable_id)).to eq(records.first(2).map { |r| r.id.to_s })
  end

  it "counts what the month's sweeps have really used, every tier of them" do
    stale!(5)
    done = widget!("done")
    visit!(done, at: 3.days.ago, reason: "sweep", total: 100, applied: false)   # the junior's try
    visit!(done, at: 2.days.ago, reason: "sweep", total: 100)
    share!(400)
    # est: all tokens over applied readings = 7 x 100 / 6 = 116; 200 left, so one.
    expect(swept(plan).size).to eq(1)
  end

  it "counts sweeps only: what new text cost this month is not taken from the share" do
    stale!(2)
    visit!(widget!("new"), at: 2.days.ago, reason: "frontier", total: 500)
    share!(300)   # est: 700 / 3 = 233
    expect(swept(plan).size).to eq(1)
  end

  it "stops when the share is used up, and says how much, how many wait and until when" do
    stale!(3)
    visit!(widget!("done"), at: 2.days.ago, reason: "sweep", total: 500)
    share!(400)

    expect(swept(plan)).to be_empty
    expect(notes(plan)).to contain_exactly(
      "sweep: monthly share used up (500 of 400 tokens) — 3 reading(s) wait, the next month starts 2027-02-01 UTC"
    )
  end

  it "says so too when a part still fits and the rest waits" do
    stale!(5)
    share!(250)
    expect(notes(plan)).to contain_exactly(
      "sweep: monthly share leaves room for 2 reading(s) (0 of 250 tokens used) — 3 reading(s) wait, the next month starts 2027-02-01 UTC"
    )
  end

  it "says nothing about the share when the cycle's own budget is what limits" do
    stale!(5)
    share!(1_000_000)
    limited = Enliterator::Heartbeat.plan(budget: 250)
    expect(swept(limited).size).to eq(2)
    expect(notes(limited)).to be_empty
  end

  it "says nothing when nothing waits" do
    visit!(widget!("fresh"), at: 2.days.ago)
    share!(0)
    expect(notes(plan)).to be_empty
  end

  it "a share of 0 turns the sweep off" do
    stale!(2)
    share!(0)
    expect(swept(plan)).to be_empty
    expect(notes(plan).first).to include("0 of 0 tokens", "2 reading(s) wait")
  end

  it "starts again with the next month" do
    stale!(3)
    visit!(widget!("done"), at: Time.utc(2026, 12, 31, 23, 59), reason: "sweep", total: 1_000)
    share!(1_000)
    expect(swept(plan).size).to eq(3)
  end

  it "never holds back new or changed text, and doesn't count them" do
    stale!(1)
    changed = widget!("changed")
    visit!(changed, at: 5.days.ago, total: 500)
    changed.update_columns(updated_at: 1.hour.ago)
    fresh = widget!("new")
    share!(0)

    reasons = plan.items.to_h { |i| [ i.tendable_id, i.reason ] }
    expect(reasons).to eq(changed.id.to_s => "source_change", fresh.id.to_s => "frontier")
  end

  it "doesn't count a stale reading as waiting when another reason already takes it" do
    w = stale!(1).first
    w.update_columns(updated_at: 1.hour.ago)
    share!(0)
    expect(plan.items.map(&:reason)).to eq([ "source_change" ])
    expect(notes(plan)).to be_empty
  end

  it "is kept with the cycle only where it is set" do
    expect(Enliterator::Heartbeat.config_snapshot).not_to have_key("heartbeat_sweep_monthly_tokens")
    share!(400)
    expect(Enliterator::Heartbeat.config_snapshot).to include("heartbeat_sweep_monthly_tokens" => 400)
  end

  it "is said in the host's log when a cycle runs, and nothing is read" do
    stale!(2)
    share!(0)
    io = StringIO.new
    allow(Enliterator).to receive(:logger).and_return(Logger.new(io))
    row = Enliterator::Heartbeat.beat!(budget: 10_000, skip_consider: true)
    expect(row.visits).to be_empty
    expect(row.planned["warnings"].join).to include("monthly share used up")
    expect(io.string.scan("monthly share used up").size).to eq(1)
  end

  context "when readings cost more than estimated" do
    # Estimated at 100 from the history, each really costs 300.
    before do
      llm = Class.new do
        def model_id = "m"
        def tend(text:, facet:, state:, neighbors:, tags: [])
          Struct.new(:parsed, :raw, :tokens).new({ "claims" => [], "confidence" => 0.9 }, {}, { "input" => 300, "output" => 0, "total" => 300 })
        end
      end.new
      allow(Enliterator).to receive(:llm).and_return(llm)
    end

    def beat! = Enliterator::Heartbeat.beat!(budget: 10_000, skip_consider: true)

    it "the cycle stops at the share on what was really used, and says so" do
      stale!(8)
      share!(700)
      row = beat!
      expect(row.planned.dig("counts", "sweep")).to eq(7)
      expect(row.executed.dig("sweep", "succeeded")).to eq(3)     # 900: over by less than one reading
      expect(row.warnings).to include("sweep: monthly share used up during the cycle (900 of 700 tokens) — 4 planned reading(s) left for the next month")
    end

    it "later cycles don't add to it" do
      stale!(8)
      share!(700)
      3.times { beat! }
      expect(Enliterator::Visit.where(reason: "sweep").count).to eq(3)
    end

    it "new text in the same cycle is read all the same" do
      stale!(3)
      widget!("new")
      share!(100)
      expect(beat!.executed.transform_values { |c| c["succeeded"] }).to eq("frontier" => 1, "sweep" => 1)
      widget!("newer")
      expect(beat!.executed.transform_values { |c| c["succeeded"] }).to eq("frontier" => 1)   # the share is long used up
    end
  end

  context "with readings handed to the job queue" do
    include ActiveJob::TestHelper

    def enqueue! = Enliterator::Heartbeat.beat!(execute: :enqueue, budget: 10_000, skip_consider: true)
    def queued   = enqueued_jobs.size

    around do |example|
      before = ActiveJob::Base.queue_adapter
      ActiveJob::Base.queue_adapter = :test
      example.run
    ensure
      ActiveJob::Base.queue_adapter = before
    end

    it "a second cycle doesn't plan the share again while the first one's readings wait in the queue" do
      stale!(6)
      share!(250)
      expect { enqueue! }.to change { queued }.by(2)
      travel(30.minutes)
      expect { enqueue! }.not_to change { queued }
    end

    it "says that they are in the queue" do
      stale!(6)
      share!(250)
      enqueue!
      expect(notes(plan).first).to include("leaves room for 0 reading(s) (0 of 250 tokens used, 2 reading(s) in the queue) — 4 reading(s) wait")
    end

    it "says so too when everything that is due is already in the queue: it isn't read yet" do
      stale!(2)
      share!(200)
      enqueue!
      expect(notes(plan)).to contain_exactly(a_string_including("2 reading(s) in the queue) — 0 reading(s) wait"))
      expect(plan.held_back).not_to be_empty
    end

    it "reserves only what was really handed over, not a planned reading that was skipped" do
      stale!(6).first.delete    # planned from its visits, gone when the cycle runs
      share!(300)
      beat = enqueue!
      expect(beat.executed["sweep"]).to include("enqueued" => 2, "skipped" => 1)
      expect(swept(plan).size).to eq(1)
      expect(notes(plan).first).to include("2 reading(s) in the queue")
    end

    it "counts a reading by what it really used once it has run, not twice" do
      records = stale!(6)
      share!(300)
      beat = enqueue!
      expect(beat.executed.dig("sweep", "enqueued")).to eq(3)
      records.first(3).each { |r| visit!(r, at: Time.current, reason: "sweep", total: 50).update!(heartbeat: beat) }
      # used 150, nothing waiting; est (6 x 100 + 3 x 50) / 9 = 83, so one more fits.
      expect(swept(plan).size).to eq(1)
    end

    it "still counts one that is being read" do
      records = stale!(6)
      share!(200)
      beat = enqueue!
      records.first(2).each { |r| visit!(r, at: Time.current, reason: "sweep", total: 0).update!(heartbeat: beat, status: "running", tokens: {}) }
      expect(swept(plan)).to be_empty
    end

    it "counts a reading queued before the turn of the month in the month it runs in, and only there" do
      travel_to(Time.utc(2027, 1, 31, 23, 50))
      records = stale!(6)
      share!(200)
      beat = enqueue!
      travel_to(Time.utc(2027, 2, 1, 0, 10))
      expect(swept(plan)).to be_empty                      # two wait, and will run in February
      records.first(2).each { |r| visit!(r, at: Time.current, reason: "sweep", total: 100).update!(heartbeat: beat) }
      expect(swept(plan)).to be_empty                      # they ran in February: its share is used
    end

    it "gives the share back for a reading that hasn't run within a day: its job is taken for lost" do
      stale!(6)
      share!(250)
      enqueue!
      travel(25.hours)
      expect(swept(plan).size).to eq(2)
    end
  end

  it "a negative share is a share of nothing, not no limit" do
    stale!(2)
    share!(-1)
    expect(swept(plan)).to be_empty
    expect(notes(plan).first).to include("used up (0 of 0 tokens)")
  end
end
