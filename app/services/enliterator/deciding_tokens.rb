module Enliterator
  # Counts the tokens of #decide calls. A reading's tokens are on its Visit; a
  # decision (considerer, conservator, examiner) has no row of its own, so a cycle
  # collects them here and keeps them on its ledger row, under "deciding".
  #
  #   Enliterator::DecidingTokens.collect(tally, as: "considerer") { ... }
  #   tally  # => { "total" => 1000, "calls" => 1, "considerer" => 1000 }
  #
  # The adapter notes each answer as it arrives, before it is read, so an answer
  # nobody could use is counted as well. An answer without a token count adds to
  # "uncounted". Outside a collect block a note goes nowhere.
  module DecidingTokens
    KEY = :enliterator_deciding_tokens

    def self.collect(tally, as:)
      before = Thread.current[KEY]
      Thread.current[KEY] = [ tally, as.to_s ]
      yield
    ensure
      Thread.current[KEY] = before
    end

    def self.note(tokens)
      tally, name = Thread.current[KEY]
      return unless tally

      used  = tokens.is_a?(Hash) ? (tokens["total"] || tokens[:total]) : nil
      total = used.to_i
      tally["total"] = tally["total"].to_i + total
      tally["calls"] = tally["calls"].to_i + 1
      tally[name]    = tally[name].to_i + total
      tally["uncounted"] = tally["uncounted"].to_i + 1 if used.nil?
    end
  end
end
