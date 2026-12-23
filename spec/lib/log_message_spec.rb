# frozen_string_literal: true
require "rails_helper"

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

  # The whole engine, not a list of folders: a new file is covered the day it is written.
  describe "every log call in the engine" do
    let(:sources) do
      Dir[Enliterator::Engine.root.join("{app,lib}/**/*.{rb,rake}")].to_h { |file| [ File.basename(file), File.read(file) ] }
    end

    it "prints no error message" do
      calls = sources.flat_map do |name, code|
        code.scan(/(?:logger&?\.\w+|\blog(?:_event|\.call)?)\((?:[^()]|\((?:[^()]|\([^()]*\))*\))*\)/m).map { |call| [ name, call ] }
      end
      expect(calls.size).to be > 100
      quoting = calls.select { |_, call| call.match?(/\.(?:full_)?message\b/) }
      # The stand-down is raised by the heartbeat itself and names another process, not a record.
      expect(quoting).to eq([ [ "heartbeat.rb", 'log("standing down: #{e.message}")' ] ])
    end

    it "copies no warning that carries an error message" do
      copied = sources.select { |_, code| code.match?(/\.message[^\n]*\n\s*log\(run_warnings\.last\)/) }
      expect(copied.keys).to be_empty
    end
  end
end
