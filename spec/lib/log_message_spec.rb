# frozen_string_literal: true
require "rails_helper"

# A host's log is read by other people than its records. The engine names what happened there, never a record's text.
RSpec.describe "Enliterator.log_message" do
  let(:error) do
    Enliterator::Adapters::LLM::ProviderSerializationError.new(
      "claims arrived as an unparseable JSON string (finish_reason=stop). Snippet: \"LOGMARK private words\"")
  end

  it "keeps the reason and drops the quoted answer" do
    expect(Enliterator.log_message(error)).to eq("claims arrived as an unparseable JSON string (finish_reason=stop).")
    expect(Enliterator.log_message(StandardError.new("plain"))).to eq("plain")
    expect(Enliterator.log_message(StandardError.new(nil))).to eq("StandardError")
  end

  # Both adapters quote after the same word; one that quoted differently would pass by the function.
  it "every message that quotes an answer uses the word the function cuts at" do
    raises = Dir[Enliterator::Engine.root.join("app/services/enliterator/adapters/**/*.rb")].flat_map { |file| File.readlines(file).grep(/snippet\.inspect/) }
    expect(raises.size).to be >= 2
    expect(raises).to all(match(/Snippet: \#\{snippet\.inspect\}/))
  end

  it "no log line in the engine quotes a message that can hold an answer" do
    lines = Dir[Enliterator::Engine.root.join("app/{services,models}/enliterator/{tending,adapters,chat}/**/*.rb")].flat_map do |file|
      File.read(file).scan(/(?:logger&?\.\w+|log_event)\(.*?\)\s*$/m).grep(/\be(?:rror)?\.message/).map { |call| "#{File.basename(file)}: #{call.lines.first.strip}" }
    end
    expect(lines - [ "recorder.rb: #{RECORDER}", "loop.rb: #{SOURCES}" ]).to be_empty
  end
  RECORDER = 'logger&.warn("[enliterator] chat recorder failed: #{e.class}: #{e.message}")'
  SOURCES = 'logger&.warn("[enliterator] extract_sources(#{tool_name}) failed: #{e.class}: #{e.message}")'
end
