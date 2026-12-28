# frozen_string_literal: true

require "rails_helper"

# A host may serve the engine's pages inside an audience scope. A page is
# answered there only if it says it honors the scope; every other one is a 404.
RSpec.describe "engine pages inside an audience scope", type: :request do
  def holding!(title)
    w = Widget.create!(title: title, body: "body of #{title}")
    visit = w.enliterator_visits.create!(facet: "summary", status: "succeeded", applied: true, tier: "cheap", model: "cheap")
    w.enliterator_claims.create!(key: "summary", value: "claim of #{title}", status: "draft", visit: visit)
    w.enliterator_lacunae.create!(facet: "summary", key: "author", diagnosis: "silent", status: "open")
    w
  end

  let!(:shown)  { holding!("Shown") }
  let!(:hidden) { holding!("Hiddenrecord") }

  before do
    Enliterator.configure do |c|
      c.chat_retention = c.chat_persona_editing = true
      c.staffing = Enliterator::Staffing::Policy.new do
        facet :summary, tier: "cheap", terms: { summary: "An abstract." }
        ladder [ "cheap" ]
      end
    end
  end

  def scoped(&block) = Enliterator.with_member_scope(Widget.where(id: shown.id), &block)
  def page(path) = scoped { get "/enliterator#{path}" }

  # The page's words, without the token and nonce that differ per request.
  def words = response.body.gsub(/name="csrf-token" content="[^"]*"/, "").gsub(/authenticity_token" value="[^"]*"/, "")

  describe "a record's Status page" do
    it "opens for a visible record, with its claims" do
      page "/status/Widget/#{shown.id}"
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("claim of Shown")
    end

    it "answers for a hidden record exactly as for one that doesn't exist" do
      page "/status/Widget/#{hidden.id}"
      withheld = [ response.status, words.gsub(hidden.id.to_s, "ID") ]
      page "/status/Widget/99999999"
      expect(withheld).to eq([ 404, words.gsub("99999999", "ID") ])
      expect(withheld.last).not_to include("Hiddenrecord")
    end

    it "a part's page follows its record" do
      parts = [ shown, hidden ].map do |w|
        Enliterator::Part.create!(record: w, ordinal: 0, heading: "Part of #{w.title}", text: "t",
                                  content_digest: "d", char_start: 0, char_end: 1)
      end
      codes = parts.map { |p| page("/status/Enliterator::Part/#{p.id}"); response.status }
      expect(codes).to eq([ 200, 404 ])
    end

    it "no scope: every record opens" do
      get "/enliterator/status/Widget/#{hidden.id}"
      expect(response.body).to include("claim of Hiddenrecord")
    end
  end

  describe "the Status overview" do
    before do
      Enliterator::Heartbeat.create!(mode: "sync", started_at: 1.hour.ago, finished_at: Time.current)
      Enliterator::Audit.create!(claim: hidden.enliterator_claims.first, verdict: "supported", source: "examiner",
                                 auditor: "a", rationale: "r", confidence: 0.9)
      hidden.enliterator_measures.create!(name: Enliterator::Condition::ROLLUP, score: 0.0, computed_at: Time.current,
                                          signals: { "signature" => "sig", "band" => "bad", "failing" => {} })
    end

    it "counts the scope's open gaps, and leaves out the panels about the whole collection" do
      page "/status"
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("<strong>1</strong> open lacuna(e)")
      expect(response.body).not_to match(/<h2>(Accuracy|Condition|Heartbeat)/)
      expect(response.body).not_to include("Hiddenrecord")
    end

    it "leaves the gaps panel out when only hidden records have any" do
      shown.enliterator_lacunae.delete_all
      page "/status"
      expect(response.body).not_to include("Known gaps")
    end

    it "no scope: all panels, all records" do
      get "/enliterator/status"
      expect(response.body).to include("<strong>2</strong> open lacuna(e)")
      expect(response.body).to match(/<h2>Accuracy/).and match(/<h2>Condition/).and match(/<h2>Heartbeat/)
    end
  end

  # Every GET page of the engine, so that a new one has to be put in one list.
  ANSWERED = %w[/ /status /catalog /chat].freeze
  REFUSED  = %w[/about /settings /contexts /atlas /atlas/data /heartbeat /review /vocabulary /suggestions
                /desks /conversations].freeze

  it "these are all the pages without an id" do
    paths = Enliterator::Engine.routes.routes.select { |r| r.verb == "GET" }
                               .map { |r| r.path.spec.to_s.sub("(.:format)", "") }.reject { |x| x.include?(":") }
    expect(paths).to match_array(ANSWERED + REFUSED + %w[/catalog/wander /atlas/node])
  end

  ANSWERED.each do |path|
    it "GET #{path} is answered, without a word of a hidden record" do
      page path
      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include("Hiddenrecord")
    end
  end

  REFUSED.each do |path|
    it "GET #{path} is a 404 inside a scope, and a page outside" do
      page path
      expect(response).to have_http_status(:not_found)
      expect(response.body).not_to include("Hiddenrecord")
      get "/enliterator#{path}"
      expect(response).to have_http_status(:ok)
    end
  end

  it "reads by id and writes are refused as well" do
    chat = Enliterator::Chat::Conversation.create!(token: "t", source: "live")
    audit = Enliterator::Audit.create!(claim: hidden.enliterator_claims.first, verdict: "supported", source: "examiner",
                                       auditor: "a", rationale: "r", confidence: 0.9)
    %W[/atlas/node?type=Widget&id=#{hidden.id} /review/source/#{audit.id} /chat/replay/#{chat.id} /heartbeat/pulse/1].each do |path|
      page path
      expect([ path, response.status ]).to eq([ path, 404 ])
    end
    scoped { post "/enliterator/conversations/#{chat.id}/delete" }
    expect(response).to have_http_status(:not_found)
    expect(Enliterator::Chat::Conversation.exists?(chat.id)).to be(true)
  end

  it "wander lands on a visible record, and the tools still answer" do
    null = Enliterator::Adapters::Embedder::Null.new
    [ shown, hidden ].each do |w|
      w.enliterator_embeddings.create!(kind: "primary", embedding: null.embed(w.title), dimensions: null.dimensions, model: "null")
    end
    5.times do
      page "/catalog/wander"
      expect(response.location).to end_with("/status/Widget/#{shown.id}")
    end
    scoped { post "/enliterator/mcp", params: { jsonrpc: "2.0", id: 1, method: "tools/list" }.to_json,
                                      headers: { "CONTENT_TYPE" => "application/json" } }
    expect(response).to have_http_status(:ok)
  end

  it "a controller can declare its pages in more than one line" do
    klass = Class.new(Enliterator::ApplicationController) do
      honors_member_scope! :index
      honors_member_scope! :show
    end
    expect(klass.member_scope_actions).to contain_exactly("index", "show")
    child = Class.new(klass) { honors_member_scope! :edit }
    expect(child.member_scope_actions).to contain_exactly("index", "show", "edit")
    expect(klass.member_scope_actions).to contain_exactly("index", "show")
    expect(Enliterator::ApplicationController.member_scope_actions).to be_empty
  end
end
