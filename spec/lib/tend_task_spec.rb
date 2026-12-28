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

  it "takes records never tried first, then the one whose last try is longest ago" do
    visit!("A", at: 100.days.ago)
    visit!("B", at: 200.days.ago)
    visit!("C", at: 300.days.ago)
    visit!("C", status: "failed", at: 2.days.ago)
    expect(due).to eq(%w[D B])
    Enliterator.configuration.tend_batch_size = 10
    expect(due).to eq(%w[D B A C])
  end

  it "doesn't let a batch of failing records keep the others out" do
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
end
