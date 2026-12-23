# frozen_string_literal: true
require "rails_helper"

# v0.28 — the loop's enforcement boundary is the safety-critical surface.
RSpec.describe Enliterator::Chat::Loop do
  # A scripted adapter: returns queued ToolTurns in order. Each is either tool_calls
  # or final text.
  class ScriptedLLM
    TT = Enliterator::Adapters::LLM::Gateway::ToolTurn
    def initialize(*turns) = (@turns = turns)
    def converse_with_tools(messages:, tools:, **)
      t = @turns.shift
      t.is_a?(TT) ? t : TT.new(text: t.to_s, tool_calls: [], assistant_message: nil, tokens: {})
    end
  end
  def calls(*list) = Enliterator::Adapters::LLM::Gateway::ToolTurn.new(
    text: nil, tool_calls: list, assistant_message: { "role" => "assistant", "tool_calls" => [] }, tokens: {})

  let(:events) { [] }
  let(:sink)   { ->(event, data) { events << [ event, data ] } }

  before do
    Enliterator::Chat.reset!
    allow(Enliterator).to receive(:llm).and_return(double(converse_with_tools: nil))
    Enliterator::Chat.register(name: "F", grounding: nil, system_prompt: "p",
                               tools: %w[search provenance], tier: "cheap", routes_to: %w[CHDS])
    Enliterator::Chat.register(name: "CHDS", grounding: "chds-theses", system_prompt: "advise",
                               tools: %w[search provenance], tier: "cheap")
  end
  after { Enliterator::Chat.reset! }

  def run(llm, agent: Enliterator::Chat.frontdesk)
    described_class.new(agent: agent, llm: llm, sink: sink, step_cap: 4).run("hello")
  end

  it "REFUSES a tool not on the active agent's allow-list, before dispatch (read-only enforcement)" do
    expect(Enliterator::Mcp).not_to receive(:dispatch)
    run(ScriptedLLM.new(calls({ id: "1", name: "flag_claim", arguments: {} }), "done"))
    expect(events.map(&:first)).to include(:tool_call_error)
    err = events.find { |e| e.first == :tool_call_error }
    expect(err.last[:message]).to match(/not (allowed|available)/i)
  end

  it "logs a refused or failed tool by its kind, never a name the model made up or the error's words" do
    lines = []
    allow(Enliterator.logger).to receive(:warn) { |line| lines << line }
    allow(Enliterator::Mcp).to receive(:dispatch).and_raise(ArgumentError, "bad LOGMARK query")
    run(ScriptedLLM.new(calls({ id: "1", name: "LOGMARK_tool", arguments: {} },
                              { id: "2", name: "route_to", arguments: { "agent" => "LOGMARK desk" } },
                              { id: "3", name: "search", arguments: { "q" => "LOGMARK" } }), "done"))
    expect(events.count { |e, _| e == :tool_call_error }).to eq(3)
    expect(lines.grep(/chat tool error: refused\z/).size).to eq(2)
    expect(lines.grep(/chat tool error: search ArgumentError: at /).size).to eq(1)
    expect(lines.join).not_to include("LOGMARK")
  end

  it "intercepts route_to FIRST (never dispatches it) and switches the active agent" do
    expect(Enliterator::Mcp).not_to receive(:dispatch)
    run(ScriptedLLM.new(calls({ id: "1", name: "route_to", arguments: { "agent" => "CHDS" } }), "now at CHDS"))
    handoff = events.find { |e| e.first == :handoff }
    expect(handoff.last[:to]).to eq("CHDS")
  end

  it "after route_to in the same batch, later tools are checked against the NEW agent" do
    allow(Enliterator::Mcp).to receive(:dispatch).and_return({ results: [] })
    run(ScriptedLLM.new(
      calls({ id: "1", name: "route_to", arguments: { "agent" => "CHDS" } },
            { id: "2", name: "search", arguments: { "q" => "x" } }), "done"))
    expect(events.map(&:first)).to include(:handoff, :tool_call_result)
    expect(events.map(&:first)).not_to include(:tool_call_error)   # search allowed at CHDS
  end

  it "injects the desk context only for context-bearing tools the model left unscoped" do
    captured = []
    allow(Enliterator::Mcp).to receive(:dispatch) { |name, args| captured << [ name, args ]; { label: "x" } }
    chds = Enliterator::Chat.for_context("chds-theses")
    # search HAS context; provenance does NOT
    run(ScriptedLLM.new(calls({ id: "1", name: "search", arguments: { "q" => "x" } },
                              { id: "2", name: "provenance", arguments: { "claim_id" => 5 } }), "done"),
        agent: chds)
    search_args = captured.find { |c| c.first == "search" }.last
    prov_args   = captured.find { |c| c.first == "provenance" }.last
    expect(search_args["context"]).to eq("chds-theses")   # injected (omitted + context-bearing)
    expect(prov_args).not_to have_key("context")          # NOT injected (no context property)
  end

  it "honors a model-supplied context (the 'not walled' widen)" do
    captured = []
    allow(Enliterator::Mcp).to receive(:dispatch) { |name, args| captured << args; { label: "x" } }
    chds = Enliterator::Chat.for_context("chds-theses")
    run(ScriptedLLM.new(calls({ id: "1", name: "search", arguments: { "q" => "x", "context" => "crs-reports" } }), "done"), agent: chds)
    expect(captured.first["context"]).to eq("crs-reports")
  end

  it "emits a tool_call_result (widget) and feeds the result back, ending on the final answer" do
    allow(Enliterator::Mcp).to receive(:dispatch).and_return({ results: [ { label: "A Thesis", type: "thesis", excerpt: "found" } ] })
    run(ScriptedLLM.new(calls({ id: "1", name: "search", arguments: { "q" => "x" } }), "Here is what I found."))
    widget = events.find { |e| e.first == :tool_call_result }
    expect(widget.last[:html]).to include("A Thesis")
    expect(events.last).to eq([ :done, {} ])
  end

  it "gives a routed-to specialist its OWN step budget — triage must not consume the desk's working room" do
    # Frontdesk spends 2 of 4 steps (a tool call, then route_to). The specialist
    # then needs 3 tool rounds before composing — which would BLOW a shared cap of
    # 4, but completes because the handoff resets the budget. (Acyclic topology +
    # the wall budget are the runaway backstops; the step budget is per-desk.)
    allow(Enliterator::Mcp).to receive(:dispatch).and_return({ results: [] })
    run(ScriptedLLM.new(
      calls({ id: "1", name: "search",   arguments: { "q" => "x" } }),         # Frontdesk step 1
      calls({ id: "2", name: "route_to", arguments: { "agent" => "CHDS" } }),  # Frontdesk step 2 → handoff (reset)
      calls({ id: "3", name: "search",   arguments: { "q" => "a" } }),         # CHDS step 1
      calls({ id: "4", name: "search",   arguments: { "q" => "b" } }),         # CHDS step 2
      calls({ id: "5", name: "search",   arguments: { "q" => "c" } }),         # CHDS step 3
      "Here is my recommendation."))                                           # CHDS final answer
    final = events.reverse.find { |e| e.first == :token }
    expect(final.last[:t]).to eq("Here is my recommendation.")
    expect(events.find { |e| e.first == :token && e.last[:t].to_s.match?(/step budget/i) }).to be_nil
    expect(events.last).to eq([ :done, {} ])
  end

  it "stops at the step cap with a visible budget message (rule 3), never silently" do
    looping = Array.new(10) { calls({ id: "1", name: "search", arguments: { "q" => "x" } }) }
    allow(Enliterator::Mcp).to receive(:dispatch).and_return({ label: "x", claims_by_facet: {} })
    run(ScriptedLLM.new(*looping))
    budget = events.find { |e| e.first == :token && e.last[:t].to_s.match?(/step budget/i) }
    expect(budget).not_to be_nil
    expect(events.last).to eq([ :done, {} ])
  end

  describe "v0.35 follow-ups (config.chat_followups)" do
    let(:answer_with_tail) do
      "Here is the answer.\n\n#{Enliterator::Chat::Followups::SENTINEL}\nWhat changed?\nWho cited it?"
    end

    def fake_llm(text)
      Class.new do
        define_method(:converse_with_tools) do |messages:, tools:, stream: false, **|
          @seen = messages
          Enliterator::Adapters::LLM::Gateway::ToolTurn.new(
            text: text, tool_calls: [], assistant_message: nil, tokens: {})
        end
        attr_reader :seen
      end.new
    end

    # Real Chat::Agent.new signature: name:, grounding:, system_prompt:, tools:, tier:, routes_to:
    let(:agent) do
      Enliterator::Chat::Agent.new(
        name: "Desk", grounding: nil, system_prompt: "You are the Desk.",
        tools: %w[search], tier: "cheap", routes_to: [])
    end

    it "with the flag ON, injects the directive into the system prompt and emits :followups" do
      Enliterator.configuration.chat_followups = true
      llm = fake_llm(answer_with_tail)
      events = []
      Enliterator::Chat::Loop.new(agent: agent, llm: llm, sink: ->(e, d) { events << [ e, d ] }).run("hi")
      expect(llm.seen.first["content"]).to include(Enliterator::Chat::Followups::SENTINEL)
      fu = events.find { |e, _| e == :followups }
      expect(fu).not_to be_nil
      expect(fu.last[:items]).to eq([ "What changed?", "Who cited it?" ])
    ensure
      Enliterator.configuration.chat_followups = nil
    end

    it "with the flag OFF (default), injects NO directive and emits NO :followups (byte-identical)" do
      llm = fake_llm(answer_with_tail)
      events = []
      Enliterator::Chat::Loop.new(agent: agent, llm: llm, sink: ->(e, d) { events << [ e, d ] }).run("hi")
      expect(llm.seen.first["content"]).not_to include(Enliterator::Chat::Followups::SENTINEL)
      expect(events.map(&:first)).not_to include(:followups)
    end

    it "logs how many follow-ups there were and how long, never what they say" do
      Enliterator.configuration.chat_followups = true
      lines = []
      allow(Enliterator.logger).to receive(:info) { |line| lines << line }
      run(ScriptedLLM.new("Answer.\n%%FOLLOWUPS%%\nLOGMARK one?\nLOGMARK longer two?"))
      expect(events.find { |e, _| e == :followups }.last[:items].join).to include("LOGMARK")
      expect(lines.grep(/followups agent=F emitted=true count=2 lengths=\[12, 19\]/).size).to eq(1)
      expect(lines.join).not_to include("LOGMARK")
    ensure
      Enliterator.configuration.chat_followups = nil
    end

    it "with the flag ON but the model omits the block, emits NO :followups" do
      Enliterator.configuration.chat_followups = true
      llm = fake_llm("A plain answer with no block.")
      events = []
      Enliterator::Chat::Loop.new(agent: agent, llm: llm, sink: ->(e, d) { events << [ e, d ] }).run("hi")
      expect(events.map(&:first)).not_to include(:followups)
    ensure
      Enliterator.configuration.chat_followups = nil
    end

    # The handoff is the federation path's core mechanic: the directive must be
    # RE-applied when a specialist takes over, or the answering desk never emits a
    # block and follow-ups silently vanish. Frontdesk "F" routes to "CHDS"; CHDS
    # (system_prompt "advise") produces the final answer — assert the system prompt
    # IT saw is its own persona PLUS the directive (proving system_content ran at the
    # handoff reset, on the specialist, not the Frontdesk).
    it "re-applies the directive after a handoff (the specialist that answers carries it)" do
      Enliterator.configuration.chat_followups = true
      seen_on_final = nil
      turns = [ calls({ id: "1", name: "route_to", arguments: { "agent" => "CHDS" } }), answer_with_tail ]
      llm = Object.new
      llm.define_singleton_method(:converse_with_tools) do |messages:, tools:, stream: false, **|
        t = turns.shift
        next t if t.is_a?(Enliterator::Adapters::LLM::Gateway::ToolTurn) # the route_to turn
        seen_on_final = messages.first["content"]                        # the final-answer turn
        Enliterator::Adapters::LLM::Gateway::ToolTurn.new(text: t, tool_calls: [], assistant_message: nil, tokens: {})
      end
      events = []
      Enliterator::Chat::Loop.new(agent: Enliterator::Chat.frontdesk, llm: llm,
                                  sink: ->(e, d) { events << [ e, d ] }, step_cap: 4).run("hi")
      expect(seen_on_final).to include("advise")                                   # the SPECIALIST's persona
      expect(seen_on_final).to include(Enliterator::Chat::Followups::SENTINEL)     # ...plus the directive
      expect(events.map(&:first)).to include(:handoff, :followups)
    ensure
      Enliterator.configuration.chat_followups = nil
    end
  end

  describe "v0.36 register (config.chat_register)" do
    # A recording fake: captures the system content it was handed, returns a plain
    # final answer (no tail).
    def recording_llm
      Class.new do
        define_method(:converse_with_tools) do |messages:, tools:, stream: false, **|
          @seen = messages.first["content"]
          Enliterator::Adapters::LLM::Gateway::ToolTurn.new(
            text: "An answer.", tool_calls: [], assistant_message: nil, tokens: {})
        end
        attr_reader :seen
      end.new
    end

    let(:agent) do
      Enliterator::Chat::Agent.new(
        name: "Desk", grounding: nil, system_prompt: "You are the Desk.",
        tools: %w[search], tier: "cheap", routes_to: [])
    end

    after { Enliterator.configuration.chat_register = nil }

    it "with the flag OFF (default), the system content is the bare persona (byte-identical)" do
      llm = recording_llm
      Enliterator::Chat::Loop.new(agent: agent, llm: llm, sink: ->(*) {}).run("hi")
      expect(llm.seen).to eq("You are the Desk.")
    end

    it "with chat_register = true, prepends the built-in DEFAULT register ahead of the persona" do
      Enliterator.configuration.chat_register = true
      llm = recording_llm
      Enliterator::Chat::Loop.new(agent: agent, llm: llm, sink: ->(*) {}).run("hi")
      expect(llm.seen).to start_with(Enliterator::Chat::Register::DEFAULT)
      expect(llm.seen).to include("You are the Desk.")
      expect(llm.seen).to include("not a personal assistant")  # a load-bearing phrase of the register
    end

    it "with chat_register = a String, uses that custom register, not the DEFAULT" do
      Enliterator.configuration.chat_register = "House rule: terse."
      llm = recording_llm
      Enliterator::Chat::Loop.new(agent: agent, llm: llm, sink: ->(*) {}).run("hi")
      expect(llm.seen).to start_with("House rule: terse.")
      expect(llm.seen).not_to include("not a personal assistant")
    end

    it "composes register → persona → follow-up directive when both are on" do
      Enliterator.configuration.chat_register = true
      Enliterator.configuration.chat_followups = true
      llm = recording_llm
      Enliterator::Chat::Loop.new(agent: agent, llm: llm, sink: ->(*) {}).run("hi")
      reg = llm.seen.index(Enliterator::Chat::Register::DEFAULT[0, 20])
      per = llm.seen.index("You are the Desk.")
      dir = llm.seen.index(Enliterator::Chat::Followups::SENTINEL)
      expect([ reg, per, dir ]).to all(be_truthy)
      expect(reg).to be < per
      expect(per).to be < dir
    ensure
      Enliterator.configuration.chat_followups = nil
    end

    it "re-applies the register after a handoff (the specialist that answers carries it)" do
      Enliterator.configuration.chat_register = true
      seen_on_final = nil
      turns = [ calls({ id: "1", name: "route_to", arguments: { "agent" => "CHDS" } }), "An answer." ]
      llm = Object.new
      llm.define_singleton_method(:converse_with_tools) do |messages:, tools:, stream: false, **|
        t = turns.shift
        next t if t.is_a?(Enliterator::Adapters::LLM::Gateway::ToolTurn)
        seen_on_final = messages.first["content"]
        Enliterator::Adapters::LLM::Gateway::ToolTurn.new(text: t, tool_calls: [], assistant_message: nil, tokens: {})
      end
      Enliterator::Chat::Loop.new(agent: Enliterator::Chat.frontdesk, llm: llm,
                                  sink: ->(*) {}, step_cap: 4).run("hi")
      expect(seen_on_final).to start_with(Enliterator::Chat::Register::DEFAULT)  # register frames the SPECIALIST too
      expect(seen_on_final).to include("advise")                                # the CHDS persona
    end
  end

  describe "v0.38 per-agent step_cap" do
    it "an agent's own step_cap overrides the constructor default" do
      # A desk capped at 2 stops after 2 tool rounds even when the loop default is higher.
      Enliterator::Chat.reset!
      Enliterator::Chat.register(name: "Tight", grounding: nil, system_prompt: "p",
                                 tools: %w[search], tier: "cheap", step_cap: 2)
      allow(Enliterator::Mcp).to receive(:dispatch).and_return({ label: "x", claims_by_facet: {} })
      looping = Array.new(6) { calls({ id: "1", name: "search", arguments: { "q" => "x" } }) }
      described_class.new(agent: Enliterator::Chat.frontdesk, llm: ScriptedLLM.new(*looping), sink: sink, step_cap: 8).run("hi")
      budget = events.find { |e| e.first == :token && e.last[:t].to_s.match?(/step budget/i) }
      expect(budget).not_to be_nil  # hit at the agent's cap of 2, despite the loop default 8
      starts = events.count { |e| e.first == :tool_call_start }
      expect(starts).to eq(2)       # exactly 2 rounds dispatched before the cap
    end

    it "falls back to the constructor default when the agent has no step_cap (byte-identical)" do
      Enliterator::Chat.reset!
      Enliterator::Chat.register(name: "Default", grounding: nil, system_prompt: "p",
                                 tools: %w[search], tier: "cheap")  # no step_cap
      allow(Enliterator::Mcp).to receive(:dispatch).and_return({ label: "x", claims_by_facet: {} })
      looping = Array.new(6) { calls({ id: "1", name: "search", arguments: { "q" => "x" } }) }
      described_class.new(agent: Enliterator::Chat.frontdesk, llm: ScriptedLLM.new(*looping), sink: sink, step_cap: 3).run("hi")
      starts = events.count { |e| e.first == :tool_call_start }
      expect(starts).to eq(3)       # uses the loop default 3 (no per-agent override)
    end
  end

  describe "v0.37 persona override (Chat::Persona)" do
    let(:agent) do
      Enliterator::Chat::Agent.new(
        name: "Desk", grounding: nil, system_prompt: "SEED persona.",
        tools: %w[search], tier: "cheap", routes_to: [])
    end
    def recording_llm
      Class.new do
        define_method(:converse_with_tools) do |messages:, tools:, stream: false, **|
          @seen = messages.first["content"]
          Enliterator::Adapters::LLM::Gateway::ToolTurn.new(text: "ok", tool_calls: [], assistant_message: nil, tokens: {})
        end
        attr_reader :seen
      end.new
    end

    after { Enliterator::Chat::Persona.delete_all }

    it "uses the registered seed when no override is stored (byte-identical)" do
      llm = recording_llm
      Enliterator::Chat::Loop.new(agent: agent, llm: llm, sink: ->(*) {}).run("hi")
      expect(llm.seen).to eq("SEED persona.")
    end

    it "uses the curator override when one is stored, not the seed" do
      Enliterator::Chat::Persona.record(desk_name: "Desk", system_prompt: "OVERRIDE persona.")
      llm = recording_llm
      Enliterator::Chat::Loop.new(agent: agent, llm: llm, sink: ->(*) {}).run("hi")
      expect(llm.seen).to eq("OVERRIDE persona.")
      expect(llm.seen).not_to include("SEED")
    end

    it "resolves the override live across a handoff (per answering desk)" do
      Enliterator::Chat::Persona.record(desk_name: "CHDS", system_prompt: "CHDS OVERRIDE.")
      seen_on_final = nil
      turns = [ calls({ id: "1", name: "route_to", arguments: { "agent" => "CHDS" } }), "ok" ]
      llm = Object.new
      llm.define_singleton_method(:converse_with_tools) do |messages:, tools:, stream: false, **|
        t = turns.shift
        next t if t.is_a?(Enliterator::Adapters::LLM::Gateway::ToolTurn)
        seen_on_final = messages.first["content"]
        Enliterator::Adapters::LLM::Gateway::ToolTurn.new(text: t, tool_calls: [], assistant_message: nil, tokens: {})
      end
      Enliterator::Chat::Loop.new(agent: Enliterator::Chat.frontdesk, llm: llm, sink: ->(*) {}, step_cap: 4).run("hi")
      expect(seen_on_final).to eq("CHDS OVERRIDE.")  # the SPECIALIST's stored override (register/followups off here)
    end
  end

  # v0.44 — the structured :sources event. The rendered widget HTML hides the
  # record ids; a federated host (the Slack desk) needs {type, id, label} to
  # resolve catalog links and deliver files. Gated by config.chat_sources;
  # host-agnostic (never a URL); byte-identical when off.
  describe "v0.44 :sources event (config.chat_sources)" do
    # A desk that allows every record-bearing tool these specs dispatch (the
    # Frontdesk "F" only allows search/provenance, and the allow-list rejects
    # before dispatch — so connections/etc. need a desk that admits them).
    let(:desk) do
      Enliterator::Chat::Agent.new(
        name: "Desk", grounding: nil, system_prompt: "p",
        tools: %w[search subject_search provenance connections record_entry vocabulary],
        tier: "cheap", routes_to: [])
    end
    let(:loop_inst) { described_class.new(agent: desk, sink: ->(*) {}) }

    # Dispatch ONE tool returning `result`; return the :sources event (or nil).
    # Clears the shared events buffer first so back-to-back calls in one example
    # don't see each other's :sources (the sink appends to the same `let` array).
    def sources_for(tool, result)
      events.clear
      allow(Enliterator::Mcp).to receive(:dispatch).and_return(result)
      described_class.new(agent: desk, llm: ScriptedLLM.new(calls({ id: "1", name: tool, arguments: {} }), "done"),
                          sink: sink, step_cap: 4).run("hi")
      events.find { |e| e.first == :sources }
    end

    after { Enliterator.configuration.chat_sources = nil }

    it "with the flag OFF (default), emits NO :sources event (byte-identical)" do
      allow(Enliterator::Mcp).to receive(:dispatch)
        .and_return({ records: [ { type: "DocMetum", id: "u1", label: "A" } ] })
      run(ScriptedLLM.new(calls({ id: "1", name: "search", arguments: {} }), "done"), agent: desk)
      expect(events.map(&:first)).not_to include(:sources)
    end

    it "with the flag ON, a search emits the consulted records (type/id/label) and the tool name" do
      Enliterator.configuration.chat_sources = true
      src = sources_for("search",
        { records: [ { type: "DocMetum", id: "u1", label: "Counter-drone", excerpt: "x" },
                     { type: "DocMetum", id: "u2", label: "Elections" } ] })
      expect(src).not_to be_nil
      expect(src.last[:tool]).to eq("search")
      expect(src.last[:records]).to eq([
        { type: "DocMetum", id: "u1", label: "Counter-drone" },
        { type: "DocMetum", id: "u2", label: "Elections" }
      ])
    end

    it "harvests record_entry / provenance and reads provenance's record from the NESTED :record key" do
      Enliterator.configuration.chat_sources = true
      entry = sources_for("record_entry", { type: "DocMetum", id: "u7", label: "Thesis", parts: [] })
      expect(entry.last[:records]).to eq([ { type: "DocMetum", id: "u7", label: "Thesis" } ])

      prov = sources_for("provenance",
        { claim: { key: "advisor" }, record: { type: "DocMetum", id: "u9", label: "Prov", entry: "/x" } })
      expect(prov.last[:records]).to eq([ { type: "DocMetum", id: "u9", label: "Prov" } ])
    end

    it "for connections, harvests the record + record-typed edge targets but EXCLUDES semantic neighbors" do
      Enliterator.configuration.chat_sources = true
      src = sources_for("connections", {
        type: "DocMetum", id: "u1", label: "Root",
        edges: [ { key: "advisor",    target: { kind: "entity", label: "Dr. Voss" } },
                 { key: "supersedes", target: { kind: "record", type: "DocMetum", id: "u2", label: "Prior" } } ],
        neighbors: [ { type: "DocMetum", id: "u3", label: "Nearby (NOT consulted)" } ]
      })
      ids = src.last[:records].map { |r| r[:id] }
      expect(ids).to contain_exactly("u1", "u2")  # the record + the record-typed edge target
      expect(ids).not_to include("u3")            # the semantic neighbor is NOT a consulted source
    end

    it "emits NO :sources for a tool that surfaced no records (e.g. vocabulary), even with the flag on" do
      Enliterator.configuration.chat_sources = true
      expect(sources_for("vocabulary", { facets: [ { facet: "summary" } ] })).to be_nil
    end

    it "dedups by [type, id]" do
      Enliterator.configuration.chat_sources = true
      src = sources_for("search",
        { records: [ { type: "DocMetum", id: "u1", label: "A" },
                     { type: "DocMetum", id: "u1", label: "A (dup)" } ] })
      expect(src.last[:records].size).to eq(1)
    end

    it "the harvest never strands a tool_call: the result still feeds back, no spurious tool_call_error" do
      Enliterator.configuration.chat_sources = true
      src = sources_for("search",
        { records: [ { type: "DocMetum", id: "u1", label: "A" } ] })
      expect(src).not_to be_nil
      expect(events.map(&:first)).to include(:tool_call_result)   # the model still got its result
      expect(events.map(&:first)).not_to include(:tool_call_error)
    end

    it "extract_sources never raises on shape drift, returning [] (rule 3)" do
      # The guards (is_a?(Hash), Array()) absorb wrong types without the rescue...
      expect(loop_inst.send(:extract_sources, "search", { records: "not-an-array" })).to eq([])
      expect(loop_inst.send(:extract_sources, "search", { records: [ "nope", 42 ] })).to eq([])
      expect(loop_inst.send(:extract_sources, "provenance", { record: nil })).to eq([])
      expect(loop_inst.send(:extract_sources, "search", "garbage-not-a-hash")).to eq([])
      # ...and a hash-like that raises on access is swallowed by the rescue.
      raising = Object.new
      def raising.is_a?(k) = (k == Hash)
      def raising.[](_k) = raise("boom")
      expect(loop_inst.send(:extract_sources, "search", { records: [ raising ] })).to eq([])
    end
  end
end
