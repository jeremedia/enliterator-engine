# frozen_string_literal: true

require "rails_helper"
require "rake"

# A reading can climb from one model to a stronger one. If the stronger one fails,
# the first one's visit stands as succeeded, but nothing was taken from it
# (applied: false). Such a record has not been read: whatever asks "was this read?"
# has to say no, or nobody comes back to it.
RSpec.describe "A reading that broke off at the second model" do
  class BreakOffStub
    Result = Struct.new(:parsed, :raw, :tokens, keyword_init: true)
    attr_accessor :broken
    attr_reader :model_id, :calls

    def initialize(model_id, confidence:, broken: false)
      @model_id = model_id
      @confidence = confidence
      @broken = broken
      @calls = 0
    end

    def tend(**)
      @calls += 1
      raise "the model is out of order" if @broken
      Result.new(parsed: { "claims" => [ { "key" => "topic", "op" => "ADD", "value" => "read by #{model_id}", "confidence" => @confidence } ],
                           "confidence" => @confidence },
                 raw: {}, tokens: { "total" => 5 })
    end
  end

  include ActiveSupport::Testing::TimeHelpers

  let(:junior)   { BreakOffStub.new("junior", confidence: 0.1) }
  let(:senior)   { BreakOffStub.new("senior", confidence: 0.9, broken: true) }
  let(:embedder) { Enliterator::Adapters::Embedder::Null.new }
  let!(:widget)  { Widget.create!(title: "W", body: "## One\nfirst\n## Two\nsecond") }

  before do
    Enliterator.configure do |c|
      c.tending_facets = %w[summary]
      c.staffing = Enliterator::Staffing::Policy.new do
        facet :summary,  tier: "junior", terms: { topic: "Topic." }
        facet :analysis, tier: "junior", terms: { topic: "Topic." }, scheduled: false
        ladder %w[junior senior]
      end
    end
    allow(Enliterator).to receive(:llm).and_call_original
    allow(Enliterator).to receive(:llm).with(tier: "junior").and_return(junior)
    allow(Enliterator).to receive(:llm).with(tier: "senior").and_return(senior)
  end

  def tend!(record = widget) = record.tend!(facet: "summary", embedder: embedder)

  def break_off!
    expect { tend! }.to raise_error("the model is out of order")
    expect(widget.enliterator_visits.order(:id).pluck(:status, :applied)).to eq([ [ "succeeded", false ], [ "failed", true ] ])
  end

  describe "rake enliterator:tend" do
    before { Rails.application.load_tasks unless Rake::Task.task_defined?("enliterator:tend") }

    def due
      given = []
      allow(Enliterator::TendingVisitJob).to receive(:perform_later) { |record, facet| given << [ record, facet ] }
      Rake::Task["enliterator:tend"].reenable
      Rake::Task["enliterator:tend"].invoke
      given
    end

    it "has the record due again the next day, and no longer once it is read" do
      break_off!
      travel 1.day - 10.minutes
      expect(due).to include([ widget, "summary" ])

      senior.broken = false
      tend!
      expect(due).not_to include([ widget, "summary" ])
    end

    it "leaves a record alone that was read before the reading that broke off" do
      senior.broken = false
      tend!
      senior.broken = true
      expect { tend! }.to raise_error("the model is out of order")
      expect(due).not_to include([ widget, "summary" ])
    end
  end

  it "is not the last time the record was tended" do
    break_off!
    expect(widget.last_tended_at(facet: "summary")).to be_nil
    expect(widget.last_tended_at).to be_nil

    senior.broken = false
    visit = tend!
    expect(widget.last_tended_at(facet: "summary")).to be_within(1.second).of(visit.finished_at)
  end

  it "does not count towards the record's completeness" do
    break_off!
    Enliterator::Measures.recompute!(widget)
    measure = widget.enliterator_measures.find_by!(name: "completeness")
    expect(measure.signals["has_succeeded_visit"]["value"]).to be(false)
  end

  describe "in a deep reading" do
    def read! = Enliterator::Tending::Reading.new(widget, embedder: embedder).call

    it "has the section read at the next run, and skipped after that" do
      expect(read!).to include(tended: 0, failed: 2)

      senior.broken = false
      expect(read!).to include(tended: 2, skipped: 0)
      expect(Enliterator::Brief.report[:readings]).to include(parts_read: 2, parts_failed: 0)
      expect(Enliterator::Part.where(record: widget).flat_map { |p| p.enliterator_claims.live.pluck(:value) })
        .to eq([ "read by senior" ] * 2)
      expect(read!).to include(tended: 0, skipped: 2)
    end

    it "is reported as failed, not as read" do
      read!
      expect(Enliterator::Brief.report[:readings]).to include(parts_read: 0, parts_failed: 2)
    end

    it "a synthesis that broke off is not reported as made" do
      Enliterator::Tending::Reading.new(widget, embedder: embedder, synthesizes: [ "summary" ]).call
      expect(Enliterator::Brief.report[:readings]).to include(syntheses: 0)

      senior.broken = false
      Enliterator::Tending::Reading.new(widget, embedder: embedder, synthesizes: [ "summary" ]).call
      expect(Enliterator::Brief.report[:readings]).to include(parts_read: 2, syntheses: 1)
    end
  end
end
