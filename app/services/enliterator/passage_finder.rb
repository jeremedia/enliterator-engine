# frozen_string_literal: true

module Enliterator
  # Does a passage a reader copied stand in the text it was given, and where?
  # No model and no guessing: the words are there in order, or the answer is nil.
  # It says nothing about whether the passage SUPPORTS a claim.
  #
  # Counts as the same character:
  #   * any run of white space
  #   * typographic variants of quotation marks and dashes, "…" and "...",
  #     typesetters' joined letters (ﬁ), and a letter with its accent stored apart
  #   * a word broken at a line end, joined ("infor-\nmation" and "information") or
  #     with its hyphen ("well-\nknown" and "well-known"). Only words: numbers never
  #     join.
  # Letter case, accents and everything else must match.
  #
  # A passage starts and ends at whole expressions, or it could say what the source
  # doesn't: "Jane Doe" does not stand in "Jane Doering", "acceptable" not in
  # "un-\nacceptable", "compliant" not in "non-compliant", "we can" not in "we can't",
  # "5 percent" not in "-5 percent" or "2.5 percent", "500 people" not in "12 500 people".
  # Beside a number only what is known to end one may stand (NUMBER_BEGINS, NUMBER_ENDS);
  # every other character means "not found". A refusal costs a citation, a wrong find
  # makes a false one. A sign that belongs to the passage doesn't hide its number:
  # "The rate was 3." does not stand in "The rate was 3.5 percent".
  #
  # Known, and refused though true: a passage that begins with its own calculating sign
  # right after a number ("~$3 billion" in "By 2025 ~$3 billion"), a number beside a minus
  # sign that is used as a dash ("In 2020" in "In 2020 − a hard year"), and ".5 percent"
  # right after a year. Known, and not seen: a number more than five signs before.
  #
  # A passage may leave something out, marked with "…": the pieces must stand in
  # order, each at most MAX_GAP characters after the one before.
  #
  # Building one folds the whole text, so keep it for all passages of one reading.
  class PassageFinder
    # at, chars: the whole stretch in the source, omitted parts included.
    # quote: the source's own words, with " … " where the passage left something out.
    # pieces: [at, chars] of each piece. occurrences: how often the passage stands there,
    # overlapping places included.
    Place = Data.define(:at, :chars, :quote, :pieces, :occurrences)

    MIN_CHARS  = 20
    MIN_PIECE  = 8       # characters without spaces, for each piece around an omission
    MAX_GAP    = 1_000

    SINGLE_QUOTES = "‘’‚‛′`´"
    DOUBLE_QUOTES = "“”„‟″«»"
    HYPHENS       = "-‐‑\u00AD"
    DASHES        = "‒–"
    MINUS         = "−"
    LONG_DASHES   = "—―"
    LIGATURES     = { "ﬀ" => "ff", "ﬁ" => "fi", "ﬂ" => "fl", "ﬃ" => "ffi", "ﬄ" => "ffl", "ﬅ" => "st", "ﬆ" => "st" }.freeze
    INVISIBLE     = "\u00AD\u200B\uFEFF\u0001\u0002\u0003"

    # Stand in the folded text for a line end after a hyphen or dash.
    BROKEN_WORD = "\u0001"   # a hyphen: the word before and after it may be one
    BROKEN_DASH = "\u0002"   # a dash: it stays
    # Stands for a long dash, which parts two thoughts. It equals a hyphen when
    # copied, but unlike a hyphen it may stand right beside a passage.
    LONG_DASH   = "\u0003"
    # What a copied hyphen may stand for. The minus sign stays itself, because it
    # calculates also where a hyphen with a space would be a dash.
    ANY_DASH    = "[-#{LONG_DASH}#{MINUS}]"

    OMISSION = /\s*(?:\[\.{3}\]|\(\.{3}\)|\.{3,})\s*/
    NUMBER   = /\p{Nd}+(?:[.,]\p{Nd}+)*/
    # Letters, accents and digits of scripts that put spaces between words.
    WORD     = /[[\p{L}\p{M}\p{N}]&&[^\p{Han}\p{Hiragana}\p{Katakana}\p{Thai}\p{Lao}\p{Khmer}\p{Myanmar}]]/

    # Signs that join two numbers into one expression ("3/4", "5 – 10", "3 : 4"), with or
    # without spaces, and also stand between a number and a word, where they join nothing.
    # Punctuation set the usual way ("in 1990, 40 people") joins nothing either.
    JOINS       = [ "[\\/⁄\\-#{LONG_DASH}#{MINUS}]", "--" ].freeze
    PUNCTUATION = "[:.,]"
    # Signs that calculate or estimate. The expression goes on whatever follows them.
    CALCULATES  = "[[\\p{Sm}·^]&&[^⁄]]"
    MONEY       = "[€$£¥]"
    UNIT        = "[%‰°€$£¥]"
    SIGN        = "[^\\p{L}\\p{M}\\p{N}]"   # neither letter nor number, spaces included

    # A lookbehind can't hold "maybe a space", so each spelling is written out.
    NOT_JOINED  = [ *JOINS.flat_map { |sign| [ sign, "#{sign} ", " #{sign}", " #{sign} " ] }, " #{PUNCTUATION} " ]
                  .flat_map { |between| [ between, "#{between}#{MONEY}", "#{between}#{MONEY} " ] }
                  .flat_map { |between| [ "(?<!\\p{N}#{between})", "(?<!\\p{N}#{UNIT}#{between})", "(?<!\\p{N} #{UNIT}#{between})" ] }.join

    # On to the next number of a range: " – 10", "–€ 10".
    TO_THE_NEXT = " ?(?:#{JOINS.join("|")}) ?(?:#{MONEY} ?)?\\p{N}"

    # A sign of currency hides nothing either: "3 million" is no more in "5 × $3 million"
    # or "-$3 million" than "$3 million" is. Two hyphens are a typed long dash.
    SIGNED      = [ "", MONEY, "#{MONEY} " ].flat_map { |money|
                    [ CALCULATES, "#{CALCULATES} ", "\\A-", "[^-]-" ].map { |sign| "(?<!#{sign}#{money})" }
                  }.join

    # Right before a number: the start, a space, an opening mark, a sign of currency or
    # count, a letter of a script without spaces, a long dash. Never when another number
    # stands directly before that, or before a sign that joins the two.
    NUMBER_BEGINS = "(?<=\\A|[ \"'(\\[{€$£¥#№§]|[\\p{Han}\\p{Hiragana}\\p{Katakana}\\p{Thai}\\p{Lao}\\p{Khmer}\\p{Myanmar}]|#{LONG_DASH}|--)" \
                    "(?<!\\p{N}[^ ])#{SIGNED}(?<![负負])#{NOT_JOINED}"
    # Right after one: the end, a space, a closing mark or long dash, a unit. Not when a
    # number follows the mark, nor a space before a group of three digits, a fraction, a
    # sum, or a sign that joins it to the next number.
    NUMBER_ENDS   = "(?=\\z| (?!\\p{Nd}{3}(?!\\p{Nd})|\\p{Nd}+[\\/⁄]|\\p{No}|#{CALCULATES}|#{UNIT}#{TO_THE_NEXT}" \
                    "|(?:#{JOINS.join("|")}|#{PUNCTUATION}) ?(?:#{MONEY} ?)?\\p{N})" \
                    "|[.,;:!?\"')\\]}]++(?!\\p{N})|(?:#{LONG_DASH}|--)(?! ?(?:#{MONEY} ?)?\\p{N})" \
                    "|#{UNIT}(?!\\p{N}|#{TO_THE_NEXT}))"

    # The same two for a number with signs of the passage's own on its outer side ("– 5",
    # "3."). They matter only where another number stands beyond those signs. In front that
    # may be a few signs away, or done with ("3, -5"): a lookbehind has a fixed length.
    NO_NUMBER_BEFORE = "(?:#{(0..5).map { |n| "(?<!\\p{N}#{SIGN}{#{n}})" }.join}|(?<=[^ ][.,;:!?\"')\\]}] ))"
    NO_NUMBER_AFTER  = "(?!#{SIGN}*+\\p{N})"

    class << self
      def find(source, passage) = new(source).find(passage)

      # Long enough to mean something, or short but holding the claim's value itself.
      def long_enough?(quote, value)
        folded = new(quote).folded.strip
        return true if folded.length >= MIN_CHARS

        finder = new(quote.to_s.downcase)
        texts_of(value).any? { |text| finder.find(text.downcase) }
      end

      # Numbers of the value that stand in none of the passages. A note for a person,
      # not an error: "three authors" is true of a text that never writes the number.
      def numbers_missing(value, quotes)
        numbers_in(texts_of(value)) - numbers_in(quotes)
      end

      private

      def texts_of(value)
        case value
        when Hash    then value.values.flat_map { |v| texts_of(v) }
        when Array   then value.flat_map { |v| texts_of(v) }
        when String  then value.strip.empty? ? [] : [ value ]
        when Numeric then [ value.to_s ]
        else []
        end
      end

      def numbers_in(texts)
        texts.flat_map { |t| t.scan(NUMBER) }
             .map { |n| n.match?(/\A\p{Nd}{1,3}(?:,\p{Nd}{3})+(?:\.\p{Nd}+)?\z/) ? n.delete(",") : n }
             .uniq
      end
    end

    attr_reader :folded

    def initialize(source)
      @source = source.is_a?(String) ? source.encode(Encoding::UTF_8, invalid: :replace, undef: :replace) : ""
      fold!
    end

    # @return [Place, nil]
    def find(passage)
      wanted = self.class.new(passage).folded.strip
      return nil unless wanted.match?(/[\p{L}\p{N}]/)

      # The dots may be the source's own; only then are they read as an omission.
      place_of([ wanted ]) || begin
        pieces = wanted.split(OMISSION).reject(&:empty?)
        whole  = pieces.one? || pieces.all? { |piece| piece.delete(" ").length >= MIN_PIECE }
        place_of(pieces) if pieces != [ wanted ] && whole
      end
    end

    private

    # The folded text, and for each of its BYTES the stretch of the source it came
    # from. Bytes, because Ruby counts a match's place in characters from the start of
    # the text every time, which is slow where a passage stands thousands of times.
    def fold!
      @folded, @starts, @ends = +"", [], []
      clusters = @source.each_grapheme_cluster.to_a
      at = i = 0
      while i < clusters.length
        cluster = clusters[i]
        used    = 1
        text    =
          if space?(cluster)
            used += 1 while i + used < clusters.length && space?(clusters[i + used])
            " "
          elsif (HYPHENS + DASHES + MINUS + LONG_DASHES).include?(cluster) && (broken = line_end_after(clusters, i))
            used = broken
            HYPHENS.include?(cluster) ? BROKEN_WORD : BROKEN_DASH
          else
            fold(cluster)
          end
        length = clusters[i, used].sum(&:length)
        text.each_byte { @starts << at; @ends << at + length }
        @folded << text
        at += length
        i  += used
      end
    end

    def space?(cluster) = cluster.match?(/\A[[:space:]]+\z/)

    # How many clusters a dash and the line end after it take, when a word or number
    # stands on both sides; else nil.
    def line_end_after(clusters, i)
      j = i + 1
      j += 1 while j < clusters.length && space?(clusters[j])
      return nil if j == clusters.length || i.zero?
      return nil unless clusters[i + 1...j].any? { |c| c.match?(/[\r\n\u2028\u2029]/) }

      j - i if [ clusters[i - 1], clusters[j] ].all? { |c| c.match?(/[\p{L}\p{N}]/) }
    end

    def fold(cluster)
      return "" if INVISIBLE.include?(cluster)
      return "'" if SINGLE_QUOTES.include?(cluster)
      return '"' if DOUBLE_QUOTES.include?(cluster)
      return "-" if HYPHENS.include?(cluster) || DASHES.include?(cluster)
      return LONG_DASH if LONG_DASHES.include?(cluster)
      return "..." if cluster == "…"

      LIGATURES[cluster] || (cluster.ascii_only? ? cluster : cluster.unicode_normalize(:nfc))
    end

    def place_of(pieces)
      return nil if pieces.empty?

      first, *rest = pieces.map { |piece| matches(pattern_for(piece)) }
      rest   = reachable(rest)
      places = first.filter_map { |span| follow(span, rest) }
      return nil if places.empty?

      spans = places.first.map { |from, to| [ @starts[from], @ends[to - 1] ] }
      at    = spans.first.first
      Place.new(at: at, chars: spans.last.last - at,
                quote: spans.map { |from, to| @source[from...to] }.join(" … "),
                pieces: spans.map { |from, to| [ from, to - from ] },
                occurrences: places.length)
    end

    # Every place of the pattern in the folded text, in order, as byte offsets. Looking
    # ahead takes no text, so places that overlap are all there.
    def matches(pattern)
      @folded.to_enum(:scan, /(?=(#{pattern}))/).map { Regexp.last_match.byteoffset(1) }
    end

    # A place for every further piece, each within reach of the one before, or nil.
    def follow(span, rest)
      rest.reduce([ span ]) { |spans, places| spans << (next_place(spans.last, places) || (return nil)) }
    end

    # Of each piece only the places from which all later pieces can be reached. Then the
    # nearest one is always right, also when the piece stands too early as well.
    def reachable(rest)
      rest.reverse.reduce([]) do |later, places|
        [ later.empty? ? places : places.select { |place| next_place(place, later.first) }, *later ]
      end
    end

    def next_place((_, from), places)
      near = places.bsearch { |place| place.first >= from }
      near if near && @starts[near.first] - @ends[from - 1] <= MAX_GAP
    end

    def pattern_for(piece)
      # The signs at both ends, and what stands between them.
      lead, core, tail = piece.match(/\A(#{SIGN}*+)(.*?)(#{SIGN}*)\z/m).captures
      return Regexp.new(body_of(lead)) if core.empty?

      Regexp.new("#{start_of(lead, core)}#{body_of(core)}#{end_of(core, tail)}")
    end

    def body_of(text)
      tokens = text.scan(/#{ANY_DASH} |./m)
      tokens.each_with_index.map { |a, i|
        # Between two letters the source may have broken the word.
        letters = a.match?(/\A[\p{L}\p{M}]\z/) && tokens[i + 1]&.match?(/\A\p{L}\z/)
        letters ? "#{token(a)}#{BROKEN_WORD}?" : token(a)
      }.join
    end

    def start_of(lead, core)
      return edge_before(core) if lead.empty?

      signs = body_of(lead)
      return signs unless core[0].match?(/\p{N}/)
      "#{SIGNED if lead.match?(/\A#{MONEY}/)}(?:#{NO_NUMBER_BEFORE}|(?=#{signs}#{edge_before(core)}))#{signs}"
    end

    def end_of(core, tail)
      return edge_after(core[-1]) if tail.empty?

      signs = body_of(tail)
      core[-1].match?(/\p{N}/) ? "(?:#{NO_NUMBER_AFTER}|#{NUMBER_ENDS})#{signs}" : signs
    end

    def token(chars)
      case chars[0]
      when "-", MINUS, LONG_DASH    then "(?:#{ANY_DASH}#{chars[1]}|[#{BROKEN_WORD}#{BROKEN_DASH}])"
      when BROKEN_WORD, BROKEN_DASH then "(?:[#{BROKEN_WORD}#{BROKEN_DASH}]|#{ANY_DASH} ?)"
      else Regexp.escape(chars)
      end
    end

    # What must not stand right before a passage that starts with a word or number.
    # Two hyphens are a typed long dash.
    def edge_before(piece)
      return "" unless piece[0].match?(WORD)
      return "(?<!#{WORD.source})(?<!#{BROKEN_WORD})(?<!\\A-)(?<![^-]-)(?<!#{MINUS})" unless piece[0].match?(/\p{N}/)

      # The rest of a grouped or mixed number: "500" in "12 500", "1/2" in "5 1/2".
      rest = piece.match?(/\A(?:\p{Nd}{3}(?!\p{Nd})|\p{Nd}+[\/⁄]|\p{No})/)
      rest ? "#{NUMBER_BEGINS}(?<!\\p{N} )" : NUMBER_BEGINS
    end

    # And right after one that ends with a word or number. "Doe's" still holds "Doe".
    def edge_after(char)
      return "" unless char.match?(WORD)
      return NUMBER_ENDS if char.match?(/\p{N}/)

      "(?!#{WORD.source}|#{BROKEN_WORD}|[-#{MINUS}]#{WORD.source}|'(?!s(?!#{WORD.source}))\\p{L})"
    end
  end
end
