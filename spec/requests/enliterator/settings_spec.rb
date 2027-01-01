# frozen_string_literal: true

require "rails_helper"

# v0.11 — the Settings surface: a read-only window onto this enliteration's org chart
# and accumulating vocabulary, mounted at /enliterator/settings.
RSpec.describe "Enliterator settings", type: :request do
  before do
    Enliterator.configure do |c|
      c.staffing = Enliterator::Staffing::Policy.new do
        facet :summary,      tier: "cheap",   terms: { summary: "An abstract." }
        facet :significance, tier: "quality", terms: { contribution: "What it adds." }, required: [ :contribution ]
        ladder [ "cheap", "quality" ]
        verify_floor "quality"
      end
    end
  end

  it "renders the org chart: facets, tiers, ladder, verify floor" do
    get "/enliterator/settings"
    expect(response).to have_http_status(:ok)
    expect(response.body)
      .to include("Settings")
      .and include("summary").and include("significance")
      .and include("cheap").and include("quality")
      .and include("cheap → quality")          # the escalation climb
  end

  it "shows the considerer + null-LLM-guard configuration" do
    get "/enliterator/settings"
    expect(response.body).to include("auto_safe").and include("Null-LLM guard")
  end

  it "marks an approved key as live in the effective contract" do
    w = Widget.create!(title: "T", body: "b")
    Enliterator::Suggestion.create!(tendable: w, facet: "significance", proposed_key: "keywords",
                                    rationale: "r", status: "approved")
    get "/enliterator/settings"
    expect(response.body).to include("keywords").and include("live")
  end

  it "links the vocabulary governance back to Requests" do
    get "/enliterator/settings"
    expect(response.body).to include("/enliterator/suggestions")
  end
  describe "Heartbeat panel (v0.15)" do
    it "shows the knobs and 'never run' before adoption" do
      get "/enliterator/settings"
      expect(response.body).to include("Heartbeat")
        .and include("Per-cycle token budget")
        .and include("Change share")
        .and include("never run")
    end

    it "shows the monthly share for rereading, or that there is none" do
      row = -> { get "/enliterator/settings"; Nokogiri::HTML(response.body).at_xpath("//td[text()='Rereading per month']/following-sibling::td").text }
      expect(row.call).to include("no limit")
      Enliterator.configuration.heartbeat_sweep_monthly_tokens = 2_600_000
      expect(row.call).to include("2,600,000 tokens")
      Enliterator.configuration.heartbeat_sweep_monthly_tokens = 0
      expect(row.call.strip).to start_with("0 tokens")
    end

    it "shows the last cycle from the ledger" do
      Enliterator::Heartbeat.create!(
        started_at: 2.hours.ago, finished_at: 2.hours.ago + 5.minutes, mode: "sync",
        budget_tokens: 30_000, planned: { "counts" => { "frontier" => 3 } },
        tokens_spent: { "total" => 900 }
      )
      get "/enliterator/settings"
      expect(response.body).to include("Last cycle").and include("sync").and include("900")
    end
  end

  describe "the gateway's address" do
    def shown(url)
      Enliterator.configuration.gateway_base_url = url
      get "/enliterator/settings"
      Nokogiri::HTML(response.body).at_xpath("//td[text()='LLM gateway']/following-sibling::td").text.strip.split(/\s/).first
    end

    it "shows where it is" do
      expect(shown("https://llm.example.com/v1")).to eq("https://llm.example.com")
      expect(shown("http://localhost:4000")).to eq("http://localhost:4000")
    end

    it "shows nothing else that somebody put into it" do
      expect(shown("https://user:made-up@llm.example.com:8443/v1")).to eq("https://llm.example.com:8443")
      expect(shown("https://llm.example.com/made-up/v1?key=made-up#made-up")).to eq("https://llm.example.com")
      [ "https://user:made up@llm example/v1", "made-up", "", nil ].each do |broken|
        expect(shown(broken)).to eq("(not")
        expect(response.body).not_to include("made")
      end
    end
  end
end
