# frozen_string_literal: true
require "rails_helper"

# The watch in spec/support/log_watch.rb guards every other example, so it is proven here against a real logger.
RSpec.describe LogWatch, log_watch: false do
  let(:sink) { StringIO.new }
  let(:logger) { Logger.new(sink, level: Logger::INFO) }

  before { Enliterator::Context.create!(key: "logmark-private-title", name: "Shelf") }

  def seen = LogWatch.private_texts.any? { |text| LogWatch::LINES.any? { |line| line.include?(text) } }

  it "sees a message given as text" do
    logger.info("[enliterator] tending logmark-private-title")
    expect(sink.string).to include("logmark")
    expect(seen).to be(true)
  end

  it "sees a message given as a block" do
    logger.info { "[enliterator] tending logmark-private-title" }
    expect(sink.string).to include("logmark")
    expect(seen).to be(true)
  end

  it "sees what the host's own logger writes, broadcast included" do
    ActiveSupport::BroadcastLogger.new(logger).warn("[enliterator] logmark-private-title")
    expect(seen).to be(true)
  end

  it "ignores a line the logger never writes" do
    logger.debug { "[enliterator] tending logmark-private-title" }
    expect(sink.string).to be_empty
    expect(seen).to be(false)
  end
end
