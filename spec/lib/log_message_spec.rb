# frozen_string_literal: true
require "rails_helper"
require "rake"

# A host's log is read by other people than its records. The engine names what happened there, never a record's text.
RSpec.describe "Enliterator.log_message" do
  let(:error) do
    Enliterator::Adapters::LLM::Base # the error classes live in its file
    Enliterator::Adapters::LLM::ProviderSerializationError.new(
      "claims arrived as an unparseable JSON string (finish_reason=stop). Snippet: \"LOGMARK private words\"")
  end

  it "keeps the engine's own reason and drops the answer it quotes" do
    expect(Enliterator.log_message(error)).to eq("claims arrived as an unparseable JSON string (finish_reason=stop).")
  end

  it "says where any other error was raised, never its message" do
    raised = begin
      raise ArgumentError, "LOGMARK private words"
    rescue ArgumentError => e
      e
    end
    expect(Enliterator.log_message(raised)).to match(/\Aat log_message_spec\.rb:\d+\z/)
    expect(Enliterator.log_message(StandardError.new("LOGMARK"))).to eq("no backtrace")
  end

  # Both adapters quote after the same word; one that quoted differently would pass by the function.
  it "every message that quotes an answer uses the word the function cuts at" do
    raises = Dir[Enliterator::Engine.root.join("app/services/enliterator/adapters/**/*.rb")].flat_map { |file| File.readlines(file).grep(/snippet\.inspect/) }
    expect(raises.size).to be >= 2
    expect(raises).to all(match(/Snippet: \#\{snippet\.inspect\}/))
  end

  it "never raises, whatever the error is like" do
    hook = Class.new(StandardError) { def for_log = raise("the hook broke") }
    trace = Class.new(StandardError) { def backtrace_locations = [ Object.new ] }
    expect(Enliterator.log_message(hook.new("LOGMARK"))).to eq("no description")
    expect(Enliterator.log_message(trace.new("LOGMARK"))).to eq("no description")
    unquoted = Class.new(Enliterator::Adapters::LLM::Base && Enliterator::Adapters::LLM::ResponseFormatError)
    expect(Enliterator.log_message(unquoted.new("bad answer: LOGMARK"))).to eq("unreadable model answer")
  end

  it "keeps the message out whatever the chat's error_detail says; only log_error_messages brings it back" do
    [ nil, true, false ].each do |detail|
      Enliterator.configuration.error_detail = detail
      expect(Enliterator.log_message(StandardError.new("LOGMARK"))).to eq("no backtrace")
    end
    expect(Enliterator::Configuration.new.log_error_messages).to be(false)
    Enliterator.configuration.log_error_messages = true
    expect(Enliterator.log_message(StandardError.new("the reason"))).to eq("the reason")
  ensure
    Enliterator.configuration.error_detail = nil
    Enliterator.configuration.log_error_messages = false
  end

  # What the host's log really receives, at every severity, when the text is in the work itself.
  describe "with a marker in the work" do
    let(:lines) { [] }

    before do
      sink = Logger.new(StringIO.new)
      sink.formatter = proc { |_severity, _time, _program, message| lines << message.to_s; "" }
      Enliterator.configuration.logger = sink
      Rails.application.load_tasks unless Rake::Task.task_defined?("enliterator:audit")
    end
    after { Enliterator.configuration.logger = nil }

    def run_task(name)
      Rake::Task[name].reenable
      Rake::Task[name].invoke
    end

    it "a cycle that dies keeps the message on its row and out of the log" do
      row, plan = Enliterator::Heartbeat.open!
      allow(row).to receive(:sync_topology!).and_raise("LOGMARK private words")
      expect { row.execute!(plan) }.to raise_error(/LOGMARK/)
      expect(row.reload.error).to eq("RuntimeError: LOGMARK private words")
      expect(lines.grep(/cycle ABORTED: .* error=RuntimeError: at /).size).to eq(1)
      expect(lines.join).not_to include("LOGMARK")
    end

    it "a phase that fails keeps its warning on the row and out of the log" do
      row, plan = Enliterator::Heartbeat.open!
      allow(Enliterator::Condition).to receive(:probes_registered?).and_raise("LOGMARK private words")
      row.execute!(plan)
      expect(row.reload.warnings.join).to include("LOGMARK")
      expect(lines.grep(/survey phase failed: RuntimeError: at /).size).to eq(1)
      expect(lines.join).not_to include("LOGMARK")
    end

    it "a cycle that was reaped says so without repeating the error stored on its row" do
      row, plan = Enliterator::Heartbeat.open!
      row.update_columns(error: "RuntimeError: LOGMARK private words")
      allow(Enliterator).to receive(:llm).and_return(double(converse_with_tools: nil))
      allow(row).to receive(:sync_topology!) { row.send(:stand_down_check!) }
      expect { row.execute!(plan) }.to raise_error(Enliterator::Heartbeat::StoodDown)
      expect(lines.grep(/standing down: another process reaped this cycle/).size).to eq(1)
      expect(lines.join).not_to include("LOGMARK")
    end

    it "names a context by its id: a key made from a record can be its title" do
      context = Enliterator::Context.create!(key: "logmark-private-title", name: "LOGMARK private title")
      row, = Enliterator::Heartbeat.open!
      Enliterator.configuration.pulse_synthesis = ->(context:, heartbeat:) { raise "LOGMARK" if heartbeat.nil?; { "done" => 1 } }
      row.send(:pulse_synthesis!, double(pulse_contexts: [ context ]), []) if row.update_columns(trigger: "pulse")
      Enliterator.configuration.atlas_warm_contexts = [ context.key, "logmark-unknown" ]
      row.send(:warm_phase!, [])
      ENV["CONTEXT"] = context.key
      expect { run_task("enliterator:lacunae") }.not_to raise_error
      expect(lines.grep(/pulse_synthesis context ##{context.id}: Hash/).size).to eq(1)
      expect(lines.grep(/open lacuna\(e\) in context ##{context.id}/).size).to eq(1)
      expect(lines.join.downcase).not_to include("logmark")
    ensure
      ENV.delete("CONTEXT")
      Enliterator.configuration.pulse_synthesis = nil
      Enliterator.configuration.atlas_warm_contexts = nil
    end

    it "the heartbeat task shows a row's warnings to whoever runs it, not to the log" do
      row = Enliterator::Heartbeat.create!(started_at: Time.current, mode: "sync", warnings: [ "LOGMARK warning" ], executed: {}, tokens_spent: { "total" => 0 })
      allow(Enliterator::Heartbeat).to receive(:beat!).and_return(row)
      expect { run_task("enliterator:heartbeat") }.to output(/LOGMARK warning/).to_stdout
      expect(lines.grep(/heartbeat ##{row.id} done/).size).to eq(1)
      expect(lines.join).not_to include("LOGMARK")
    end

    it "a task's plan names its lanes to whoever runs it, not to the log" do
      context = Enliterator::Context.create!(key: "logmark-private-title", name: "LOGMARK private title")
      item = Enliterator::Heartbeat::Plan::Item.new(tendable_type: "Widget", tendable_id: 1, facet: "summary", context: context, reason: "frontier", est_tokens: 10)
      plan = Enliterator::Heartbeat::Plan.new(budget: 100, change_cap: 0, items: [ item ], warnings: [], frontier_remaining: {}, horizon_tokens: 0)
      allow(Enliterator::Heartbeat).to receive(:plan).and_return(plan)
      ENV["PLAN"] = "1"
      expect { run_task("enliterator:heartbeat") }.to output(%r{logmark-private-title/summary}).to_stdout
      expect(lines.grep(/total: 1 item/).size).to eq(1)
      expect(lines.join.downcase).not_to include("logmark")
    ensure
      ENV.delete("PLAN")
    end

    it "the audit task shows claim and reason to whoever runs it, not to the log" do
      record = Widget.create!(title: "Acme", body: "x")
      visit = Enliterator::Visit.create!(tendable: record, facet: "summary", tier: "cheap", status: "succeeded")
      claim = Enliterator::Claim.create!(tendable: record, visit: visit, key: "LOGMARK_key", value: "LOGMARK value", confidence: 0.9)
      allow(Enliterator::Audit).to receive(:sample).and_return(claims: [ claim ], allocation: { "summary" => 1 })
      allow_any_instance_of(Enliterator::Audit::Examiner).to receive(:examine!)
        .and_return(Enliterator::Audit.new(claim: claim, verdict: "supported", rationale: "LOGMARK reason"))
      expect { run_task("enliterator:audit") }.to output(/claim: LOGMARK value.*examiner: LOGMARK reason/m).to_stdout
      expect(lines.grep(/SUPPORTED .*claim ##{claim.id} /).size).to eq(1)
      expect(lines.join).not_to include("LOGMARK")
    end
  end

  # A lint, not a proof: it finds a message printed directly. The examples above and in the chat, MCP and context
  # specs watch the log itself. When you add a log line, print counts, ids and settings.
  # The whole engine, not a list of folders: a new file is covered the day it is written.
  describe "every log call in the engine" do
    let(:sources) do
      Dir[Enliterator::Engine.root.join("{app,lib}/**/*.{rb,rake}")].to_h { |file| [ file.delete_prefix("#{Enliterator::Engine.root}/"), File.read(file) ] }
    end

    it "prints no error message" do
      calls = sources.flat_map do |name, code|
        code.scan(/(?:logger&?\.\w+|\blog(?:_event|\.call)?)\((?:[^()]|\((?:[^()]|\([^()]*\))*\))*\)/m).map { |call| [ name, call ] }
      end
      expect(calls.size).to be > 100
      quoting = calls.select { |_, call| call.match?(/\.(?:full_)?message\b/) }
      expect(quoting).to be_empty
    end

    it "copies no warning that carries an error message" do
      copied = sources.select { |_, code| code.match?(/\.message[^\n]*\n\s*log\(run_warnings\.last\)/) }
      expect(copied.keys).to be_empty
    end
  end
end
