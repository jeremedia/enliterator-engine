# frozen_string_literal: true

# A host's log is read by other people than its records. Reading every log call finds the lines one thinks of; this
# watches the ones that are really written: after each example, no line the engine logged may hold a context's key or
# name, a claim's text, a record's title or body, or an error stored on a row, as they stand in that example's database.
# An example that has to log such text says so: `log_watch: false`, with the reason beside it.
#
# What it doesn't see: text already cut or escaped, claims that aren't plain strings, values gone before the example
# ends, chat questions and answers (their own specs send markers), and specs that replace the logger with a double.
module LogWatch
  LINES = []
  # Where a Logger turns a message into the line it writes: after the severity check, with a block already called.
  module Tap
    private

    def format_message(severity, datetime, progname, message)
      LINES << message.to_s if message.to_s.include?("[enliterator")
      super
    end
  end
  Logger.prepend(Tap)

  def self.private_texts
    texts = Enliterator::Context.pluck(:key, :name).flatten
    texts += Enliterator::Claim.pluck(:value).select { |value| value.is_a?(String) }
    texts += Widget.pluck(:title, :body).flatten
    texts += [ Enliterator::Visit, Enliterator::Heartbeat ].flat_map { |model| model.where.not(error: nil).pluck(:error) }
    # Short ones ("x", "root", "finished") also occur in the engine's own sentences.
    texts.compact.map(&:to_s).select { |text| text.length > 8 }.uniq
  end
end

RSpec.configure do |config|
  config.before { LogWatch::LINES.clear }
  config.after do |example|
    next if LogWatch::LINES.empty? || example.metadata[:log_watch] == false || example.exception

    found = LogWatch.private_texts.filter_map { |text| (line = LogWatch::LINES.find { |l| l.include?(text) }) && "#{text.inspect} in: #{line[0, 200]}" }
    expect(found).to be_empty, "the engine logged a record's text:\n  #{found.first(3).join("\n  ")}"
  end
end
