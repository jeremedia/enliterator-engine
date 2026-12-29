# frozen_string_literal: true

require "rails_helper"

# A record marked in-house only (`enliterator_on_prem_only?`) reaches no model
# outside `on_prem_tiers`: not its text, not a snippet, not what was learned
# from it. One example per path that calls a model, each with its control: an
# in-house model does get the record.
RSpec.describe "in-house only records" do
  # Records everything it is handed.
  class RecordingModel
    Reply = Struct.new(:parsed, :raw, :tokens, keyword_init: true)
    Turn  = Enliterator::Adapters::LLM::Gateway::ToolTurn

    attr_reader :model_id, :seen, :turns
    attr_accessor :decision, :script

    def initialize(model_id)
      @model_id = model_id
      @seen = []
      @decision = {}
      @script = []
    end

    def tend(text:, facet:, state:, neighbors:, tags: [], contract: nil, required: nil, candidates: nil, scope_notes: nil)
      near = Enliterator::Adapters::LLM::Base.new.send(:summarize_neighbors, neighbors)
      @seen << [ text, state, near, candidates ].to_json
      Reply.new(parsed: { "claims" => [ { "key" => "summary", "op" => "ADD", "value" => "read" } ], "confidence" => 0.9 },
                raw: {}, tokens: {})
    end

    def decide(messages:, **)
      @seen << messages.to_json
      @decision
    end

    def converse(messages:, **)
      @seen << messages.to_json
      "an answer"
    end

    def converse_with_tools(messages:, **)
      @seen << messages.to_json
      @script.shift || Turn.new(text: "done", tool_calls: [], assistant_message: nil, tokens: {})
    end

    # An embedder too.
    def embed(text)
      @seen << text
      Enliterator::Adapters::Embedder::Null.new.embed(text)
    end

    def dimensions = Enliterator.configuration.default_embedding_dimensions
    def saw?(word) = @seen.join("\n").include?(word)
  end

  WORD = "KEEPINSIDE"

  let(:outside) { RecordingModel.new("outside") }
  let(:inside)  { RecordingModel.new("inside") }
  let(:null)    { Enliterator::Adapters::Embedder::Null.new }

  before do
    Widget.define_method(:enliterator_on_prem_only?) { title.start_with?("Secret") }
    Widget.define_singleton_method(:enliterator_on_prem_only) { where("title LIKE 'Secret%'") }
    policy!
    allow(Enliterator).to receive(:llm).and_call_original
    allow(Enliterator).to receive(:llm).with(tier: "outside").and_return(outside)
    allow(Enliterator).to receive(:llm).with(tier: "inside").and_return(inside)
  end

  after do
    Widget.remove_method(:enliterator_on_prem_only?)
    Widget.singleton_class.remove_method(:enliterator_on_prem_only) if Widget.respond_to?(:enliterator_on_prem_only)
  end

  def policy!(first: "outside", ladder: %w[inside outside])
    Enliterator.configure do |c|
      c.staffing = Enliterator::Staffing::Policy.new do
        facet :summary, tier: first, terms: { summary: "An abstract." }
        facet :analysis, tier: first, terms: { summary: "An abstract." }, scheduled: false
        ladder ladder
        on_prem_tiers %w[inside]
      end
    end
  end

  def holding!(title, body)
    w = Widget.create!(title: title, body: body)
    visit = w.enliterator_visits.create!(facet: "summary", status: "succeeded", applied: true, tier: "inside")
    w.enliterator_claims.create!(key: "summary", value: "learned: #{body}", status: "draft", confidence: 0.8, visit: visit)
    w.enliterator_embeddings.create!(kind: "primary", embedding: null.embed(w.enliterator_text),
                                     dimensions: null.dimensions, model: "null")
    w
  end

  let!(:secret) { holding!("Secret #{WORD}", "## One\n#{WORD} first\n## Two\n#{WORD} second") }
  let!(:open)   { holding!("Open", "## One\nplain first") }

  def suggest!(record, key)
    Enliterator::Suggestion.create!(tendable: record, visit: record.enliterator_visits.first, facet: "summary",
                                    status: "pending", proposed_key: key, rationale: "why #{record.body}",
                                    example_value: "eg #{record.body}")
  end

  describe "who counts as in-house" do
    it "an adapter's own answer comes before its name" do
      own = Struct.new(:model_id, :on_prem?)
      expect(Enliterator::InHouse.allows?(own.new("outside", true))).to be(true)
      expect(Enliterator::InHouse.allows?(own.new("inside", false))).to be(false)
      expect(Enliterator::InHouse.allows?(inside)).to be(true)
      expect(Enliterator::InHouse.allows?(outside)).to be(false)
      expect(Enliterator::InHouse.allows?(Object.new)).to be(false)
    end

    it "a model without a name isn't named in the refusal" do
      expect { Enliterator::InHouse.check!(secret, RecordingModel.new(""), tier: "second") }
        .to raise_error(Enliterator::InHouse::Refused, /and the model at tier "second" is not known/)
    end

    it "a section whose record is gone counts as marked, where any model carries the mark" do
      part = Enliterator::Part.create!(record: open, ordinal: 0, heading: "H", text: "t",
                                       content_digest: "d", char_start: 0, char_end: 1)
      expect(Enliterator::InHouse.only?(part)).to be(false)
      Widget.where(id: open.id).delete_all
      expect(Enliterator::InHouse.only?(part.reload)).to be(true)
      allow(Enliterator::InHouse).to receive(:in_use?).and_return(false)
      expect(Enliterator::InHouse.only?(part)).to be(false)
    end

    it "a marked model that isn't loaded yet is found through the visits" do
      allow(Enliterator).to receive(:tendable_models).and_return([])
      expect(Enliterator::InHouse).to be_in_use
    end
  end

  describe "tending the record itself" do
    it "runs at an in-house tier even when the facet starts outside" do
      secret.tend!(facet: "summary", embedder: null)
      expect(inside).to be_saw(WORD)
      expect(outside.seen).to be_empty
    end

    it "refuses an injected model from outside, before a visit is recorded" do
      expect { expect { secret.tend!(facet: "summary", llm: outside, embedder: null) }
        .to raise_error(Enliterator::InHouse::Refused) }.not_to change(Enliterator::Visit, :count)
      expect(outside.seen).to be_empty
      secret.tend!(facet: "summary", llm: inside, embedder: null)
      expect(inside).to be_saw(WORD)
    end

    # Without a gateway, Enliterator.llm gives the host's one adapter for every tier.
    describe "when an in-house tier's name leads to another model" do
      def every_tier_is!(model)
        allow(Enliterator).to receive(:llm).and_call_original
        Enliterator.configure { |c| c.gateway_api_key = nil; c.llm_adapter = model }
      end

      it "refuses if that model is outside, before a visit is recorded" do
        every_tier_is!(outside)
        expect { expect { secret.tend!(facet: "summary", embedder: null) }
          .to raise_error(Enliterator::InHouse::Refused) }.not_to change(Enliterator::Visit, :count)
        expect(outside.seen).to be_empty
        open.tend!(facet: "summary", embedder: null)
        expect(outside.seen.size).to eq(1)
      end

      it "says in the log what is wrong and what to do, without the record's text" do
        every_tier_is!(outside)
        error = secret.tend!(facet: "summary", embedder: null) rescue $!
        expect(Enliterator.log_message(error)).to match(%r{Widget/#{secret.id} is in-house only.*on_prem_tiers.*on_prem\?})
        expect(Enliterator.log_message(error)).not_to include(WORD)
      end

      it "asks and calls the same model, whatever a second look would give" do
        policy!(first: "inside", ladder: %w[inside])
        Enliterator.configuration.read_time_warrant = true
        given = [ inside, outside ]
        allow(Enliterator).to receive(:llm).with(tier: "inside") { given.shift || outside }
        open.tend!(facet: "summary", embedder: null)
        expect(inside.seen.size).to eq(1)
        expect(outside.seen).to be_empty
      end

      it "reads if that model is in-house, by its own name or its own answer" do
        every_tier_is!(inside)
        secret.tend!(facet: "summary", embedder: null)
        expect(inside).to be_saw(WORD)
        house = RecordingModel.new("whatever").tap { |m| def m.on_prem? = true }
        every_tier_is!(house)
        secret.tend!(facet: "summary", embedder: null)
        expect(house).to be_saw(WORD)
      end

      describe "and only the second model of the climb is outside" do
        def climb!(promotions)
          Enliterator.configure do |c|
            c.staffing = Enliterator::Staffing::Policy.new do
              facet :summary, tier: "inside", terms: { summary: "An abstract." }
              ladder %w[inside second]
              on_prem_tiers %w[inside second]
              max_promotions promotions
            end
          end
          allow(Enliterator).to receive(:llm).with(tier: "second").and_return(outside)
        end

        it "refuses before the first model is paid, and records no visit" do
          climb!(1)
          expect { expect { secret.tend!(facet: "summary", embedder: null) }
            .to raise_error(Enliterator::InHouse::Refused, /the model "outside" at tier "second" is not known as in-house/) }
            .not_to change(Enliterator::Visit, :count)
          expect(inside.seen + outside.seen).to be_empty
        end

        it "reads if the climb can't reach that model" do
          climb!(0)
          secret.tend!(facet: "summary", embedder: null)
          expect(inside).to be_saw(WORD)
          expect(outside.seen).to be_empty
        end

        it "still says that no model is set up, when that is what's wrong with the second one" do
          climb!(1)
          allow(Enliterator).to receive(:llm).with(tier: "second").and_return(Enliterator::Adapters::LLM::Null.new)
          Enliterator.configuration.allow_null_llm = false
          expect { secret.tend!(facet: "summary", embedder: null) }
            .to raise_error(Enliterator::ConfigurationError, /Null LLM adapter for tier "second"/)
          expect(inside.seen).to be_empty
        end

        it "asks for no second model in advance for a record that isn't marked" do
          climb!(1)
          expect(Enliterator).not_to receive(:llm).with(tier: "second")
          open.tend!(facet: "summary", embedder: null)
          expect(inside.seen.size).to eq(1)
        end
      end

      it "refuses nothing where no record is marked" do
        Widget.define_method(:enliterator_on_prem_only?) { false }
        every_tier_is!(outside)
        secret.tend!(facet: "summary", embedder: null)
        expect(outside).to be_saw(WORD)
      end
    end
  end

  describe "deep reading" do
    it "a section carries its record's mark" do
      Enliterator::Tending::Reading.new(secret, facet: "analysis", synthesizes: [ "summary" ], embedder: null).call
      expect(Enliterator::Part.count).to eq(2)
      expect(inside.seen.size).to eq(3)
      expect(inside).to be_saw(WORD)
      expect(outside.seen).to be_empty
    end

    it "a section is not embedded by an outside embedder" do
      Enliterator::Tending::Reading.new(secret, facet: "analysis", synthesizes: [], embedder: outside).call
      expect(outside.seen).to be_empty
      expect(Enliterator::Embedding.where(kind: "part")).to be_empty
    end

    it "a section is embedded when the embedder goes by an in-house name" do
      Enliterator::Tending::Reading.new(secret, facet: "analysis", synthesizes: [], embedder: inside).call
      expect(Enliterator::Embedding.where(kind: "part").count).to eq(2)
    end
  end

  describe "as a neighbour of another record" do
    it "is left out for an outside tier, kept for an in-house one" do
      third = holding!("Other", "also plain")
      open.tend!(facet: "summary", embedder: null)
      expect(outside).to be_saw(third.body)
      expect(outside).not_to be_saw(WORD)
      policy!(first: "inside", ladder: %w[inside])
      open.tend!(facet: "summary", embedder: null)
      expect(inside).to be_saw(WORD)
    end

    it "is left out for an injected outside model too" do
      open.tend!(facet: "summary", llm: outside, embedder: null)
      expect(outside.seen.size).to eq(1)
      expect(outside).not_to be_saw(WORD)
    end
  end

  describe "candidate vocabulary shown while reading another record" do
    before do
      Enliterator.configuration.read_time_warrant = true
      suggest!(secret, "secret_key")
      suggest!(open, "open_key")
    end

    it "holds no proposal from it when any tier of the climb is outside" do
      open.tend!(facet: "summary", embedder: null)
      expect(outside).to be_saw("open_key")
      expect(outside).not_to be_saw("secret_key")
      expect(outside).not_to be_saw(WORD)
    end

    it "holds it when every tier is in-house" do
      policy!(first: "inside", ladder: %w[inside])
      open.tend!(facet: "summary", embedder: null)
      expect(inside).to be_saw("secret_key")
    end

    it "goes by the model a tier leads to, not by the tier's name" do
      policy!(first: "inside", ladder: %w[inside])
      allow(Enliterator).to receive(:llm).with(tier: "inside").and_return(outside)
      open.tend!(facet: "summary", embedder: null)
      expect(outside).to be_saw("open_key")
      expect(outside).not_to be_saw("secret_key")
      expect(outside).not_to be_saw(WORD)
    end
  end

  describe "what the log says" do
    let(:logged) { [] }

    before do
      allow(Enliterator).to receive(:logger).and_return(double("logger").tap { |l|
        %i[info warn error debug].each { |m| allow(l).to receive(m) { |text = nil| logged << text.to_s } }
      })
      Enliterator.configuration.read_time_warrant = true
      suggest!(secret, "secret_key")
    end

    it "counts what was left out for an outside model, and names nothing" do
      open.tend!(facet: "summary", embedder: null)
      expect(logged.grep(/in_house_left_out.*neighbours=1/).size).to eq(1)
      expect(logged.grep(/in_house_left_out.*candidates=1/).size).to eq(1)
      expect(logged.join).not_to match(/#{WORD}|secret_key/)
      expect(logged.grep(/in_house_left_out/).join).not_to include(secret.id.to_s)
    end

    it "says nothing when nothing was left out" do
      policy!(first: "inside", ladder: %w[inside])
      open.tend!(facet: "summary", embedder: null)
      expect(logged.grep(/in_house_left_out/)).to be_empty
    end
  end

  describe "the examiner" do
    let(:claim) { secret.enliterator_claims.first }
    let(:ruling) { { "verdict" => "supported", "rationale" => "r", "confidence" => 0.9 } }

    before { [ outside, inside ].each { |m| m.decision = ruling } }

    it "refuses the claim at an outside tier, and says so" do
      expect(Enliterator::Audit::Examiner.new(tier: "outside").examine!(claim)).to eq(:in_house_only)
      expect(outside.seen).to be_empty
      expect(Enliterator::Audit.count).to eq(0)
      expect(Enliterator::Audit::Examiner.new(tier: "inside").examine!(claim)).to be_a(Enliterator::Audit)
      expect(inside).to be_saw(WORD)
    end

    it "refuses an injected outside model" do
      expect(Enliterator::Audit::Examiner.new(llm: outside).examine!(claim)).to eq(:in_house_only)
      expect(outside.seen).to be_empty
    end

    it "a claim on a section is refused as well" do
      part  = Enliterator::Part.create!(record: secret, ordinal: 0, heading: "H", text: WORD,
                                        content_digest: "d", char_start: 0, char_end: 1)
      visit = part.enliterator_visits.create!(facet: "analysis", status: "succeeded", applied: true)
      sub   = part.enliterator_claims.create!(key: "summary", value: WORD, status: "draft", visit: visit)
      expect(Enliterator::Audit::Examiner.new(tier: "outside").examine!(sub)).to eq(:in_house_only)
    end

    it "the repeat run skips it" do
      Enliterator::Audit::Examiner.new(tier: "inside").examine!(claim)
      Enliterator::Audit.update_all(auditor: "outside:outside")
      stats = Enliterator::AuditRepeat.run!(5, examiner: Enliterator::Audit::Examiner.new(tier: "outside"))
      expect(stats[:examined]).to eq(0)
      expect(outside.seen).to be_empty
    end

    it "the census skips it and names it among its errors" do
      report = Enliterator::Census.new(facet: "summary", examiner: Enliterator::Audit::Examiner.new(tier: "outside")).run
      expect(outside).not_to be_saw(WORD)
      expect(outside).to be_saw("plain first")
      expect(report[:errors].join).to include("Widget/#{secret.id}").and include("in-house only")
      expect(report[:errors].join).not_to include(WORD)
    end
  end

  describe "the conservator" do
    before do
      [ secret, open ].each do |w|
        w.enliterator_measures.create!(name: Enliterator::Condition::ROLLUP, score: 0.0, computed_at: Time.current,
                                       signals: { "signature" => "sig", "band" => "bad",
                                                  "failing" => { "probe" => { "code" => "broken", "note" => "note on #{w.body}" } } })
      end
    end

    # The pile's note comes from its newest sample.
    it "sends an outside model no title and no probe note of it, whichever record comes first" do
      { secret => false, open => true }.each do |newest, note|
        outside.seen.clear
        Enliterator::Treatment.delete_all
        newest.enliterator_measures.update_all(computed_at: 1.minute.from_now)
        Enliterator::Conservator.new(tier: "outside").assess!
        newest.enliterator_measures.update_all(computed_at: 1.hour.ago)
        expect(outside.seen.size).to eq(1)
        expect(outside).to be_saw("broken")
        expect(outside).to be_saw("Open")
        expect(outside.saw?("note on ## One")).to be(note)
        expect(outside).not_to be_saw(WORD)
      end
    end

    it "sends an in-house model both titles" do
      Enliterator::Conservator.new(tier: "inside").assess!
      expect(inside).to be_saw("Secret #{WORD}")
    end
  end

  describe "the considerer" do
    before do
      suggest!(secret, "secret_key")
      suggest!(secret, "shared_key")
      suggest!(open, "shared_key")
    end

    it "shows an outside model only what other records proposed" do
      Enliterator.configuration.considerer_tier = "outside"
      Enliterator::Considerer.new.consider!
      expect(outside).to be_saw("shared_key")
      expect(outside).to be_saw("plain first")
      expect(outside).not_to be_saw("secret_key")
      expect(outside).not_to be_saw(WORD)
    end

    it "shows an in-house model everything" do
      Enliterator.configuration.considerer_tier = "inside"
      Enliterator::Considerer.new.consider!
      expect(inside).to be_saw("secret_key")
      expect(inside).to be_saw(WORD)
    end
  end

  describe "chat" do
    let(:turn) { RecordingModel::Turn }

    def ask(model) = Enliterator::Conversation.new(llm: model, embedder: null).reply(question: "What is in here?")

    it "single-shot: neither the portrait nor the retrieved records hold it for an outside model" do
      answer = ask(outside)
      expect(outside).to be_saw("plain first")
      expect(outside).not_to be_saw(WORD)
      expect(answer[:records].map { |r| r[:id] }).to eq([ open.id ])
      ask(inside)
      expect(inside).to be_saw(WORD)
    end

    it "single-shot: a portrait read before the question doesn't come along" do
      chat = Enliterator::Conversation.new(llm: outside, embedder: null)
      expect(chat.synopsis.to_json).to include(WORD)
      chat.reply(question: "?")
      expect(outside).not_to be_saw(WORD)
    end

    def desk!(tier:, routes: [])
      Enliterator::Chat.reset!
      Enliterator::Chat.register(name: "Specialist", grounding: "x", system_prompt: "s", tools: %w[record_entry], tier: "outside")
      Enliterator::Chat.register(name: "Desk", grounding: nil, system_prompt: "d",
                                 tools: %w[record_entry browse_subjects], tier: tier, routes_to: routes)
    end

    def look(record) = turn.new(text: nil, tool_calls: [ { id: "1", name: "record_entry",
                                                          arguments: { "type" => "Widget", "id" => record.id.to_s } } ],
                                assistant_message: nil, tokens: {})

    def run_desk
      events = []
      Enliterator::Chat::Loop.new(agent: Enliterator::Chat.frontdesk, sink: ->(e, d) { events << [ e, d ] }).run("?")
      events
    end

    after { Enliterator::Chat.reset! }

    it "tools: an outside desk is told the record doesn't exist" do
      desk!(tier: "outside")
      outside.script = [ look(secret), look(open) ]
      events = run_desk
      expect(events.map(&:first)).to include(:tool_call_error, :tool_call_result)
      expect(outside).to be_saw("plain first")
      expect(outside).not_to be_saw(WORD)
    end

    it "tools: an in-house desk reads it" do
      desk!(tier: "inside")
      inside.script = [ look(secret) ]
      run_desk
      expect(inside).to be_saw(WORD)
    end

    it "tools: an in-house desk that can hand over to an outside one doesn't gather it" do
      desk!(tier: "inside", routes: %w[Specialist])
      route = turn.new(text: nil, tool_calls: [ { id: "2", name: "route_to", arguments: { "agent" => "Specialist" } } ],
                       assistant_message: nil, tokens: {})
      inside.script = [ look(secret), route ]
      run_desk
      expect(outside.seen).not_to be_empty
      expect(outside).not_to be_saw(WORD)
      expect(inside).not_to be_saw(WORD)
    end
  end

  describe "the bake-off" do
    it "one arm outside: no arm reads it, and each names it; all in-house: it is read" do
      examiner = Enliterator::Audit::Examiner.new(llm: inside)
      inside.decision = { "verdict" => "supported", "rationale" => "r", "confidence" => 0.9 }
      out, home = Enliterator::Bakeoff.run([ secret, open ], facet: "summary", tiers: %w[outside inside], examiner: examiner)
      expect(outside).to be_saw("plain first")
      expect(outside).not_to be_saw(WORD)
      expect(out.errors.join).to include("Widget/#{secret.id}").and include("in-house only")
      expect(home.errors).to eq(out.errors)
      expect([ out.claims, home.claims ]).to eq([ 1, 1 ])
      expect(inside).not_to be_saw(WORD)
      home = Enliterator::Bakeoff.run([ secret, open ], facet: "summary", tiers: %w[inside], examiner: examiner).first
      expect(home.errors).to be_empty
      expect(home.claims).to eq(2)
      expect(inside).to be_saw(WORD)
    end

    it "an outside examiner is never shown it" do
      Enliterator::Bakeoff.run([ secret ], facet: "summary", tiers: %w[inside],
                               examiner: Enliterator::Audit::Examiner.new(llm: outside))
      expect(outside.seen).to be_empty
    end
  end

  describe "first impression" do
    before do
      [ outside, inside ].each do |m|
        m.decision = { "questions" => [ { "id" => "1", "type" => "reading", "question" => "q", "ideal" => "a", "source" => "s" } ],
                       "answers" => [], "verdicts" => [] }
      end
    end

    it "samples it only when every model of the run is in-house" do
      Enliterator::FirstImpression.run(sample: 5, tiers: %w[inside])      # generator and judge: top of the ladder, outside
      expect(outside).to be_saw("plain first")
      expect([ outside, inside ].none? { |m| m.saw?(WORD) }).to be(true)
      Enliterator.configuration.first_impression_generate_tier = "inside"
      Enliterator.configuration.first_impression_judge_tier = "inside"
      Enliterator::FirstImpression.run(sample: 5, tiers: %w[outside])
      expect([ outside, inside ].none? { |m| m.saw?(WORD) }).to be(true)
      Enliterator::FirstImpression.run(sample: 5, tiers: %w[inside])
      expect(inside).to be_saw(WORD)
    end
  end

  describe "the trajectory judge" do
    it "refuses it at an outside tier" do
      visit = secret.enliterator_visits.first
      judge = ->(m) { Enliterator::Trajectory::Judge.new(llm: m).judge!(secret, facet: "summary", early: visit, late: visit) }
      expect { judge.(outside) }.to raise_error(Enliterator::InHouse::Refused)
      expect(outside.seen).to be_empty
      judge.(inside)
      expect(inside).to be_saw(WORD)
    end
  end

  describe "an agent from outside (POST /mcp)", type: :request do
    def entry(record)
      post "/enliterator/mcp", params: { jsonrpc: "2.0", id: 1, method: "tools/call",
                                         params: { name: "record_entry", arguments: { type: "Widget", id: record.id.to_s } } }.to_json,
                               headers: { "CONTENT_TYPE" => "application/json" }
      response.body
    end

    it "is answered as if the record didn't exist: the engine can't know which model is asking" do
      expect(entry(open)).to include("plain first")
      expect(entry(secret)).to include("no Widget with id")
      expect(response.body).not_to include(WORD)
    end
  end

  describe "with a host's own audience scope around it" do
    it "keeps both limits" do
      other = holding!("Hidden", "hidden words")
      Enliterator.with_member_scope(Widget.where(id: [ secret.id, open.id ])) do
        Enliterator::InHouse.outside(outside) do
          expect(Enliterator::MemberScope.include?(open)).to be(true)
          expect(Enliterator::MemberScope.include?(secret)).to be(false)
          expect(Enliterator::MemberScope.include?(other)).to be(false)
        end
        expect(Enliterator::MemberScope.include?(secret)).to be(true)
      end
    end
  end

  describe "a model with the mark but no way to ask for all marked records" do
    before { Widget.singleton_class.remove_method(:enliterator_on_prem_only) }

    it "refuses the paths that read the whole collection, and names what is missing" do
      expect { Enliterator::Conversation.new(llm: outside, embedder: null).reply(question: "?") }
        .to raise_error(Enliterator::InHouse::Refused, /Widget.*enliterator_on_prem_only/)
      expect(outside.seen).to be_empty
    end

    it "still tends, without candidates, and still reads in-house" do
      Enliterator.configuration.read_time_warrant = true
      suggest!(secret, "secret_key")
      open.tend!(facet: "summary", embedder: null)
      expect(outside).not_to be_saw(WORD)
      expect(outside).not_to be_saw("secret_key")
      Enliterator::Conversation.new(llm: inside, embedder: null).reply(question: "?")
      expect(inside).to be_saw(WORD)
    end

    it "a cycle warns and goes on without the considerer" do
      Enliterator.configuration.considerer_tier = "outside"
      suggest!(secret, "secret_key")
      suggest!(open, "open_key").update!(context: Enliterator::Context.create!(key: "c", name: "C"))
      row = Enliterator::Heartbeat.beat!(budget: 100_000)
      expect(row.reload).to have_attributes(error: nil)
      expect(row.finished_at).to be_present
      expect(row.warnings.grep(/considerer: refused.*enliterator_on_prem_only/).size).to eq(1)
      expect(outside).not_to be_saw("secret_key")
    end
  end

  it "no model carries the mark: no scope is opened and nothing is asked" do
    Widget.remove_method(:enliterator_on_prem_only?)
    expect(Enliterator::MemberScope).not_to receive(:with)
    Enliterator::Conversation.new(llm: outside, embedder: null).reply(question: "?")
    expect(outside).to be_saw(WORD)
    Enliterator.configuration.read_time_warrant = true
    suggest!(open, "open_key")
    expect(Enliterator::Vocabulary).to receive(:candidates_for).once.and_call_original
    open.tend!(facet: "summary", embedder: null)
    expect(outside).to be_saw("open_key")
    Widget.define_method(:enliterator_on_prem_only?) { false }   # for the shared clean-up
  end

  # A new way to call a model must decide what it does with a marked record.
  it "these are all the places that call a model" do
    calls = Dir[Enliterator::Engine.root.join("{app,lib}/**/*.{rb,rake,erb}")].reject { |f| f.include?("/adapters/") }.flat_map do |file|
      File.readlines(file).grep_v(/^\s*#/).grep(/\.(tend|decide|converse|converse_with_tools|embed)\(/)
          .map { |l| "#{File.basename(file)} #{l[/\.(tend|decide|converse_with_tools|converse|embed)\(/, 1]}" }
    end
    expect(calls.tally).to eq(
      "visitor.rb tend" => 2, "bakeoff.rb tend" => 1, "examiner.rb decide" => 1, "conservator.rb decide" => 1,
      "considerer.rb decide" => 1, "judge.rb decide" => 1, "first_impression.rb decide" => 1,
      "first_impression.rb converse" => 1, "conversation.rb converse" => 1, "loop.rb converse_with_tools" => 1,
      "reading.rb embed" => 1,
      "catalog.rb embed" => 1, "conversation.rb embed" => 1   # a reader's question, not a record
    )
  end
end
