# frozen_string_literal: true

# A host's log is read by other people than its records. Reading every log call finds the lines one thinks of; this
# watches the ones that are really written: after each example, no line the engine logged may hold a context's key or
# name, a claim's text, a record's title or body, or an error stored on a row, as they stand in that example's database.
# An example that has to log such text says so: `log_watch: false`, with the reason beside it.
module LogWatch
  LINES = []
  module Tap
    def add(severity, message = nil, progname = nil)
      text = (message || (block_given? ? nil : progname)).to_s
      LINES << text if text.include?("[enliterator")
      super
    end
  end
  Logger.prepend(Tap)

  def self.private_texts
    texts = Enliterator::Context.pluck(:key, :name).flatten
    texts += Enliterator::Claim.pluck(:value).select { |value| value.is_a?(String) }
    texts += Widget.pluck(:title, :body).flatten
    texts += [ Enliterator::Visit, Enliterator::Heartbeat ].flat_map { |model| model.where.not(error: nil).pluck(:error) }
    # Short ones ("x", "root") also occur in ordinary words.
    texts.compact.map(&:to_s).select { |text| text.length > 5 }.uniq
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
