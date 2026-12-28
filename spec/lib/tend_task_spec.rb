# frozen_string_literal: true

require "rails_helper"
require "rake"

# The scheduled walk: which records it enqueues, and in which order.
RSpec.describe "rake enliterator:tend" do
  before do
    Rails.application.load_tasks unless Rake::Task.task_defined?("enliterator:tend")
    allow(Enliterator).to receive(:tendable_models).and_return([ Widget ])
    Enliterator.configure { |c| c.tending_facets = %w[summary]; c.tend_batch_size = 2 }
    allow(Enliterator.logger).to receive(:info) { |line| said << line }
  end

  let(:said) { [] }
  let(:names) { %w[A B C D] }
  let!(:widgets) { names.to_h { |n| [ n, Widget.create!(title: n, body: "text") ] } }

  def visit!(name, status: "succeeded", at: 1.hour.ago, applied: true, facet: "summary", context: nil)
    widgets.fetch(name).enliterator_visits.create!(facet: facet, status: status, applied: applied, context: context,
                                                   started_at: at, finished_at: at, created_at: at)
  end

  def due
    given = []
    allow(Enliterator::TendingVisitJob).to receive(:perform_later) { |record, _facet| given << record.title }
    Rake::Task["enliterator:tend"].reenable
    Rake::Task["enliterator:tend"].invoke
    given
  end

  it "takes the records that have waited longest: since their last try, or else since they were made" do
    { "A" => 400, "B" => 400, "C" => 400, "D" => 150 }.each { |n, days| widgets[n].update_columns(created_at: days.days.ago) }
    visit!("A", at: 100.days.ago)
    visit!("B", at: 200.days.ago)
    visit!("C", at: 300.days.ago)
    visit!("C", status: "failed", at: 2.days.ago)
    expect(due).to eq(%w[B D])
    Enliterator.configuration.tend_batch_size = 10
    expect(due).to eq(%w[B D A C])
  end

  it "says when more are due than the batch holds, and only then" do
    due
    expect(said.grep(/enqueued 2 \(cap 2 hit/).size).to eq(1)
    said.clear
    %w[A B].each { |n| visit!(n) }
    expect(due).to eq(%w[C D])
    expect(said.grep(/cap 2 hit/)).to be_empty
  end

  it "doesn't let a batch of failing records keep the others out" do
    widgets.each_value { |w| w.update_columns(created_at: 100.days.ago) }
    %w[A B].each { |n| visit!(n, status: "failed", at: 23.hours.ago) }
    expect(due).to eq(%w[C D])
  end

  it "holds back a record that failed a short while ago, and says how many" do
    %w[A B].each { |n| visit!(n, status: "failed", at: 1.hour.ago) }
    visit!("C")
    expect(due).to eq(%w[D])
    expect(said.grep(%r{Widget / summary: enqueued 1.*2 held back, failed less than 20 h ago}).size).to eq(1)
  end

  it "has a record due again at the next daily run after it failed" do
    visit!("A", status: "failed", at: 23.hours.ago - 55.minutes)
    %w[B C D].each { |n| visit!(n) }
    expect(due).to eq(%w[A])
    expect(said.grep(/held back/)).to be_empty
  end

  it "doesn't count among the held back a record that was read meanwhile" do
    visit!("A", status: "failed", at: 2.hours.ago)
    visit!("A", at: 1.hour.ago)
    due
    expect(said.grep(/held back/)).to be_empty
  end

  it "doesn't hold a record back for another facet, a context, or an outage" do
    visit!("A", status: "failed", facet: "other")
    visit!("B", status: "failed", context: Enliterator::Context.create!(key: "c", name: "C"))
    visit!("C", status: "deferred")
    Enliterator.configuration.tend_batch_size = 10
    expect(due).to match_array(%w[A B C D])
  end

  # Such a record gets no visit, so it would stand first in line at every run.
  describe "records no model may read because of a setting" do
    def staff!(&more)
      Enliterator.configure do |c|
        c.staffing = Enliterator::Staffing::Policy.new do
          assign :summary, tier: "small"
          ladder %w[small]
          instance_eval(&more) if more
        end
      end
    end

    describe "in-house only, without an in-house model" do
      before do
        staff!
        Widget.define_method(:enliterator_on_prem_only?) { %w[A B C].include?(title) }
      end

      after { Widget.remove_method(:enliterator_on_prem_only?) }

      it "don't keep the others out, and the log says how many and why" do
        expect(due).to eq(%w[D])
        line = said.grep(%r{Widget / summary: enqueued 1}).sole
        expect(line).to match(%r{3 passed over, no model may read them \(first: No staffing tier may run Widget/#{widgets["A"].id} })
      end

      it "are read once there is a model for them" do
        staff! { on_prem_tiers %w[small] }
        allow(Enliterator).to receive(:llm).and_return(double(model_id: "small"))
        expect(due).to eq(%w[A B])
        expect(said.grep(/passed over/)).to be_empty
      end
    end

    it "too long for every model: the same" do
      staff! { context_cap "small", 1_000 }
      %w[A B].each { |n| widgets[n].update_columns(body: "word " * 5_000) }
      expect(due).to eq(%w[C D])
      expect(said.grep(/2 passed over, no model may read them \(first: No staffing tier can hold/).size).to eq(1)
    end

    it "a text the host can't give is passed over too, without its words in the log" do
      staff! { context_cap "small", 1_000 }
      allow_any_instance_of(Widget).to receive(:enliterator_text).and_wrap_original do |m, *args, **kw|
        raise "TEXTMARK" if m.receiver.title == "A"
        m.call(*args, **kw)
      end
      expect(due).to eq(%w[B C])
      expect(said.grep(/1 passed over/).size).to eq(1)
      expect(said.grep(/TEXTMARK/)).to be_empty
    end
  end
end
