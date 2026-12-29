# frozen_string_literal: true

require "rails_helper"

# Does a passage a reader copied really stand in the text it was given, and where?
RSpec.describe Enliterator::PassageFinder do
  def find(source, passage) = described_class.find(source, passage)

  def self.found(what, source:, passage:, quote: passage)
    it "finds #{what}" do
      place = find(source, passage)
      expect(place).to be_present, "not found"
      expect(place.quote).to eq(quote)
      expect(source[place.at, place.chars]).to include(place.quote.split(" … ").first)
    end
  end

  def self.refused(what, source:, passage:)
    it("refuses #{what}") { expect(find(source, passage)).to be_nil }
  end

  describe "the words" do
    source = "Title page. The council met in the old town hall on Monday. It adjourned at noon."

    found   "an exact passage", source: source, passage: "met in the old town hall on Monday"
    refused "an invented passage", source: source, passage: "met in the new town hall on Monday"
    refused "a passage with a word left out", source: source, passage: "met in the town hall on Monday"
    refused "a passage in other letter case", source: source, passage: "MET IN THE OLD TOWN HALL"
    refused "a paraphrase that shares most words", source: source, passage: "On Monday the council met in the old hall"

    it "says where it stands" do
      place = find(source, "It adjourned at noon.")
      expect(source[place.at, place.chars]).to eq("It adjourned at noon.")
      expect(place.occurrences).to eq(1)
    end

    it "takes the first place of a passage that stands there twice, and says so" do
      twice = "Be prepared. Some text. Be prepared. More text."
      place = find(twice, "Be prepared.")
      expect(place.at).to eq(0)
      expect(place.occurrences).to eq(2)
    end

    it "finds nothing for a passage without a letter or number" do
      expect(find("He paused … and left.", "…")).to be_nil
      expect(find("He paused — and left.", " — ")).to be_nil
    end

    it "doesn't raise on broken or other encodings" do
      expect(find("The old caf\xE9 is closed.", "is closed")).to be_present
      expect(find("The old café is closed.".encode("ISO-8859-1"), "The old café").quote).to eq("The old café")
      expect(find("The old café is closed.", "The old caf\xE9")).to be_nil
    end

    it "finds nothing for an empty or missing passage or source" do
      [ [ source, "" ], [ source, "  \n" ], [ source, nil ], [ source, 12 ], [ source, "…" ], [ "", "x" ], [ nil, "x" ] ].each do |s, p|
        expect(find(s, p)).to be_nil, "#{s.inspect} / #{p.inspect}"
      end
    end
  end

  describe "whole words and numbers only" do
    refused "a name inside a longer name",     source: "Edited by Jane Doering, 1950.", passage: "by Jane Doe"
    refused "a word's tail",                    source: "The department closed.", passage: "apartment closed"[1..]
    refused "a number inside a longer number",  source: "Built in 1950 by hand.", passage: "Built in 195"
    refused "the tail of a grouped number",     source: "Some 10,000 people came.", passage: "000 people came"
    refused "the head of a decimal number",     source: "It rose by 1.5 percent.", passage: "It rose by 1"
    found   "a number at the end of a sentence", source: "It rose by 15. Then it fell.", passage: "It rose by 15"
    found   "a number before a comma",          source: "In 1950, it rose.", passage: "In 1950"
  end

  # Cut here, the words would say something the source doesn't.
  describe "a passage cut out of a longer expression" do
    refused "the rest of a word broken at a line end", source: "It is un-\nacceptable for the state.", passage: "acceptable for the state"
    refused "the rest after a soft hyphen at a line end", source: "It is un\u00AD\nacceptable for the state.", passage: "acceptable for the state"
    refused "the rest of a hyphenated word",    source: "They were non-compliant with the rule.", passage: "compliant with the rule"
    refused "the rest of a word whose start is cut off", source: "-compliant with the rule.", passage: "compliant with the rule"
    refused "the start of a word broken at a line end", source: "The plan is cost-\neffective.", passage: "The plan is cost"
    refused "the start of a range over a line end", source: "It rose by 5–\n10 percent.", passage: "It rose by 5"
    refused "the start of a hyphenated word",   source: "The plan is cost-effective.", passage: "The plan is cost"
    refused "a verb without its n't",           source: "In short, we can't agree.", passage: "In short, we can"
    refused "the same with a curly apostrophe", source: "In short, we can’t agree.", passage: "In short, we can"
    refused "a number without its minus sign",  source: "It changed by −5 percent.", passage: "5 percent"
    refused "a number without a typed minus",   source: "It changed by -5 percent.", passage: "5 percent"
    refused "the end of a range",               source: "It rose by 5–10 percent.", passage: "10 percent"
    refused "the end of a range over a line end", source: "It rose by 5–\n10 percent.", passage: "10 percent"
    refused "the end of a range with a long dash", source: "It rose by 5—10 percent.", passage: "10 percent"
    refused "the start of a range with a long dash", source: "It rose by 5—10 percent.", passage: "It rose by 5"
    found   "a number after a long dash",       source: "It rose—5 percent in all.", passage: "5 percent in all"
    refused "the start of a range",             source: "It rose by 5-10 percent.", passage: "It rose by 5"
    refused "the tail of a number grouped by a space", source: "Some 12 500 people came.", passage: "500 people came"
    refused "the head of a number grouped by a space", source: "The total was 12 500.", passage: "The total was 12"
    refused "the tail of a number grouped by an apostrophe", source: "Some 12’500 people came.", passage: "500 people came"
    found   "a year after another number",      source: "Of the 12 1950 was the best.", passage: "1950 was the best"
    refused "the end of a fraction",            source: "About 1/3 of them left.", passage: "3 of them left"
    refused "a decimal without its point",      source: "It rose by .5 percent.", passage: "5 percent"
    refused "a cut piece beside an omission",   source: "It is un-\nacceptable for the state, said the council.",
            passage: "acceptable for … said the council"

    # Beside a number only what ends a number may stand; whatever else comes is refused.
    { "a fraction sign" => [ "It rose to 3⁄4 of it.", "It rose to 3", "4 of it" ], "a middle dot" => [ "It rose 3·5 percent.", "It rose 3", "5 percent" ],
      "an Arabic decimal sign" => [ "بلغت النسبة ٣٫٥ في المئة", "بلغت النسبة ٣", "٥ في المئة" ],
      "a power of ten" => [ "There are 5×10³ people.", "There are 5", "10³ people" ], "one with spaces" => [ "There are 5 × 10³ people.", "There are 5", "10³ people" ],
      "a caret" => [ "It is 2^10 bytes.", "It is 2", "10 bytes" ], "a time" => [ "It began at 12:30 sharp.", "It began at 12", "30 sharp" ],
      "a mixed number" => [ "It is 5 1/2 miles.", "It is 5", "1/2 miles" ], "a mixed number with one sign" => [ "It is 5 ½ miles.", "It is 5", "½ miles" ],
      "a range with units" => [ "It rose by 5%-10% there.", "It rose by 5", "10% there" ],
      "a Chinese ten thousand" => [ "共有5万人参加", "共有5", "万人" ],
      "something unknown" => [ "It is 5¦7 there.", "It is 5", "7 there" ] }.each do |what, (source, head, tail)|
      refused "the start of a number cut at #{what}", source: source, passage: head
      refused "the rest of a number cut at #{what}", source: source, passage: tail unless tail == "万人"
    end
    # Not a list of examples: every mark, symbol, number sign and invisible character.
    it "refuses a number cut at any character that stands directly between two numbers" do
      between = (1..0x1FFFF).lazy.reject { |cp| (0xD800..0xDFFF).cover?(cp) }.map { |cp| [ cp ].pack("U") }
                            .select { |c| c.match?(/[\p{P}\p{S}\p{N}\p{Cf}]/) }.to_a + [ "...", "--", "点", "万", "年" ]
      expect(between.size).to be > 5_000
      cut = between.select do |c|
        finder = described_class.new("It rose 3#{c}5 percent")
        finder.find("It rose 3") || finder.find("5 percent")
      end
      expect(cut).to be_empty
    end
    refused "a negative amount without its sign", source: "It cost -$5 million.", passage: "5 million"
    refused "a negative number in Chinese",       source: "气温为负5度左右", passage: "5度左右"

    found   "a number before a semicolon or bracket", source: "(It rose to 3); then on.", passage: "It rose to 3"
    found   "a number before a quotation mark",   source: "He said “then 4”, then 5!", passage: "then 4"
    found   "a number before a colon and a space", source: "Then 6: and 7.", passage: "Then 6"
    found   "a number before a unit sign",        source: "It rose to 3% there.", passage: "It rose to 3"
    found   "a number after a currency sign",     source: "It cost €500 million.", passage: "500 million"
    found   "a number after a bracket",           source: "Some (12 of them) left.", passage: "12 of them"
    found   "a number inside Chinese text",       source: "会议共有500人参加。", passage: "500人参加"
    found   "a number after a hyphen in a list",  source: "- 5 apples\n- 6 pears", passage: "5 apples"
    found   "a whole mixed number",               source: "It is 5 1/2 miles.", passage: "It is 5 1/2 miles"

    found "a sentence after a long dash",       source: "He left—she stayed at home.", passage: "she stayed at home"
    found "a sentence after two hyphens",       source: "He left--she stayed at home.", passage: "she stayed at home"
    found "a sentence before a long dash",      source: "He left the hall—she stayed.", passage: "He left the hall"
    found "a sentence after a long dash at a line end", source: "He left—\nshe stayed at home.", passage: "she stayed at home"
    found "a whole hyphenated word",            source: "They were non-compliant with the rule.", passage: "non-compliant with"
    found "a number with its minus sign",       source: "It changed by −5 percent.", passage: "-5 percent", quote: "−5 percent"
    found "a name before a possessive s",       source: "This is Jane Doe's report.", passage: "This is Jane Doe"
    found "a passage in quotation marks",       source: "She said 'we can go' twice.", passage: "we can go"
    found "a long dash copied as a hyphen",     source: "He left—she stayed.", passage: "He left-she stayed", quote: "He left—she stayed"
  end

  # What may stand between a number at a passage's edge and what is next to it. For each
  # sign four spellings: "3/4", "3 / 4", "3 /4", "3/ 4". + is found, - is not.
  describe "a sign beside the number at a passage's edge" do
    spellings = [ "%s", " %s ", " %s", "%s " ]
    signs = {
      #                      another number    a letter
      #                      end    begin      end    begin
      "/ ⁄ - –"         => [ "----", "----",   "-++-", "-+-+" ],
      "—"               => [ "----", "----",   "++++", "++++" ],
      ": . ,"           => [ "---+", "---+",   "++++", "-+-+" ],
      # Refused beside a word too, on purpose: "3 × n" cut to "3" says something else.
      # A quote refused by mistake costs less than one that changes the meaning.
      "· × ^ ~ ±"       => [ "----", "----",   "----", "----" ]
    }
    cases = signs.flat_map { |row, answers| row.split.map { |sign| [ sign, answers ] } }

    cases.each do |sign, answers|
      spellings.each_with_index do |spelling, i|
        between = format(spelling, sign)
        [ [ "It rose to 3#{between}4 of it then", "It rose to 3" ],
          [ "It rose to 3#{between}4 of it then", "4 of it then" ],
          [ "It rose to 3#{between}all of it then", "It rose to 3" ],
          [ "It rose to all#{between}4 of it then", "4 of it then" ] ].each_with_index do |(source, passage), column|
          expected = answers[column][i] == "+"
          it "#{expected ? "finds" : "doesn't find"} #{passage.inspect} in #{source.inspect}" do
            expect(find(source, passage).present?).to be(expected)
          end
        end
      end
    end

    found   "a number before a word",           source: "It rose to 3 all of it", passage: "It rose to 3"
    found   "a number after a word",            source: "It rose to all 4 of it", passage: "4 of it"
    found   "one number of two with a space",   source: "It rose to 3 4 of it",   passage: "It rose to 3"
    found   "the other number of the two",      source: "It rose to 3 4 of it",   passage: "4 of it"
    refused "a number with a letter behind it", source: "It rose to 3all of it",  passage: "It rose to 3"
    refused "a number with a letter before it", source: "It rose to all4 of it",  passage: "4 of it"
    refused "the head of a longer number",      source: "It rose to 34 of it",    passage: "It rose to 3"
    refused "the tail of a longer number",      source: "It rose to 34 of it",    passage: "4 of it"

    refused "a range with a typed long dash",       source: "It rose by 5 -- 10 percent", passage: "It rose by 5"
    refused "the end of that range",                source: "It rose by 5 -- 10 percent", passage: "10 percent"
    refused "a range of sums of money",             source: "It rose by 5 – €10 million", passage: "It rose by 5"
    refused "the end of a range of sums of money",  source: "It rose by €5 – €10 million", passage: "10 million"
    found   "a thought between two long dashes",    source: "There were 5 – a record – last year", passage: "There were 5"
  end

  # Language models like to end a quotation with a full stop, also where the source goes on.
  describe "a sign at the edge that belongs to the passage" do
    # Between two numbers the answer is the same as without the sign (see the table above).
    # Beside a word the passage shows its sign, so nothing is hidden.
    cases_with_sign = { "/ ⁄ - – — · × ^ ~ ±" => "----", ": . ," => "---+" }
                      .flat_map { |row, answers| row.split.map { |sign| [ sign, answers ] } }
    cases_with_sign.each do |sign, answers|
      [ "%s", " %s ", " %s", "%s " ].each_with_index do |spelling, i|
        between = format(spelling, sign)
        [ [ "It rose to 3#{between}4 of it then",   "It rose to 3#{between.rstrip}", answers[i] ],
          [ "It rose to 3#{between}4 of it then",   "#{between.lstrip}4 of it then", answers[i] ],
          [ "It rose to 3#{between}all of it then", "It rose to 3#{between.rstrip}", "+" ],
          [ "It rose to all#{between}4 of it then", "#{between.lstrip}4 of it then", "+" ] ].each do |source, passage, answer|
          it "#{answer == "+" ? "finds" : "doesn't find"} #{passage.inspect} in #{source.inspect}" do
            expect(find(source, passage).present?).to be(answer == "+")
          end
        end
      end
    end

    refused "a decimal cut after its point",        source: "The rate was 3.5 percent last year.", passage: "The rate was 3."
    refused "a decimal cut before its point",       source: "The rate was 3.5 percent last year.", passage: ".5 percent"
    refused "a grouped number cut after its comma", source: "Some 10,000 people came.", passage: "Some 10,"
    refused "a time cut after its colon",           source: "It began at 12:30 sharp.", passage: "It began at 12:"
    refused "the end of a range that reads as a minus", source: "It rose by 3 – 5 percent.", passage: "– 5 percent"
    refused "a cut piece beside an omission",       source: "The rate was 3.5 percent, said the council.", passage: "The rate was 3. … said the council"
    found   "a number and its full stop",           source: "The rate was 3. In 2019 it rose.", passage: "The rate was 3."
    found   "the same before a sentence that starts with a number", source: "The rate was 3. 4 people left.", passage: "The rate was 3."
    found   "a number and its full stop at the end", source: "The rate was 3.", passage: "The rate was 3."
    found   "a number, its full stop and a quotation mark", source: "She said “it was 3.” Then 4 left.", passage: "“it was 3.”"
    found   "a decimal with its point first",       source: "It rose by .5 percent.", passage: ".5 percent"
    found   "an item of a list with its hyphen",    source: "- 5 apples\n- 6 pears", passage: "- 6 pears"
    found   "a negative number in a list of numbers", source: "It gave 3, -5 percent and 7.", passage: "-5 percent"
    found   "a number in a bracket after a year",   source: "In 2019 (12 of them) left.", passage: "(12 of them)"
    found   "a number with a sign the rule doesn't know", source: "It cost 5¢ then.", passage: "It cost 5¢"
    found   "a number with a footnote mark",        source: "It rose to 5* then.", passage: "It rose to 5*"
  end

  describe "sums and shares" do
    refused "a range of sums with a space after the sign",  source: "It rose by 5 – € 10 million", passage: "It rose by 5"
    refused "the end of that range",                        source: "It rose by 5 – € 10 million", passage: "10 million"
    refused "that end with its sign",                       source: "It rose by 5 – € 10 million", passage: "€ 10 million"
    refused "a range over a long dash, with that space",    source: "It rose by 5—€ 10 million", passage: "It rose by 5"
    refused "a range of percentages",                       source: "It rose by 5% – 10% there", passage: "It rose by 5"
    refused "that range, with the sign",                    source: "It rose by 5% – 10% there", passage: "It rose by 5%"
    refused "the end of a range of percentages",            source: "It rose by 5% – 10% there", passage: "10% there"
    refused "a range of percentages without spaces",        source: "It rose by 5%-10% there", passage: "It rose by 5%"
    refused "a negative sum without its minus",             source: "It cost -$5 million.", passage: "$5 million"
    refused "an estimated sum without its sign",            source: "It cost ~$5 million.", passage: "$5 million"
    refused "the end of a product",                         source: "It cost 5 × $3 million.", passage: "$3 million"
    found   "a sum after a year",                           source: "In 1990, €5 million went there.", passage: "€5 million"
    found   "a sum after a long dash",                      source: "It cost a lot—$5 million.", passage: "$5 million"
    found   "a sum after two hyphens",                      source: "It cost a lot--$5 million.", passage: "$5 million"
    found   "a bracket after a hyphen",                     source: "The post-(5 of them) era began.", passage: "(5 of them) era"
    found   "a percentage before a thought",                source: "It rose by 5% – a record.", passage: "It rose by 5%"
    found   "percentages in a list",                        source: "It rose by 5%, 10% and 15%.", passage: "It rose by 5%"
    found   "a later percentage in that list",              source: "It rose by 5%, 10% and 15%.", passage: "10% and 15%"
  end

  # The closed table: what stands in front of a sum or number the passage begins with.
  describe "a sign in front that belongs to the sum" do
    calculating = [ "×", "·", "~", "±", "^", "−" ]
    in_front    = calculating.product([ "", " " ]).map(&:join) + [ "-", "–" ]
    in_front.product([ "$", "$ ", "" ]).each do |sign, money|
      source = "It cost 5 #{sign}#{money}3 million then."
      after_a_word = "It cost all #{sign}#{money}3 million then."
      [ "#{money}3 million", "3 million" ].uniq.each do |passage|
        refused "#{passage.inspect} from #{source.inspect}", source: source, passage: passage
        refused "#{passage.inspect} from #{after_a_word.inspect}", source: after_a_word, passage: passage
      end
    end

    # A hyphen or dash with a space is a dash. Only the minus sign itself calculates there.
    [ "-", "–", "—" ].product([ "$", "$ ", "" ]).each do |dash, money|
      source = "It was a loss #{dash} #{money}5 million #{dash} last year."
      [ "#{money}5 million", "5 million" ].uniq.each { |passage| found "#{passage.inspect} from #{source.inspect}", source: source, passage: passage }
    end

    [ "It cost $3 million.", "It had a cost: $3 million.", "It cost more ($3 million) then.", "It cost a lot--$3 million.", "It cost a lot—$3 million." ].each do |source|
      [ "$3 million", "3 million" ].each { |passage| found "#{passage.inspect} from #{source.inspect}", source: source, passage: passage }
    end
  end

  describe "a range with a unit on both sides" do
    [ "5% – 10%", "5 % – 10 %", "5%–10%", "5 %–10 %", "5% - 10%", "5 % − 10 %", "5 € – 10 €" ].each do |range|
      source = "It rose by #{range} there"
      first, last = range.split(/ ?[–−-] ?/)
      [ "It rose by 5", "It rose by #{first}", last, "#{last} there" ].uniq.each do |passage|
        refused "#{passage.inspect} from #{source.inspect}", source: source, passage: passage
      end
      found "the whole of #{range.inspect}", source: source, passage: "It rose by #{range} there"
    end
    found "a share with a space before its sign",  source: "It rose by 5 % – a record.", passage: "It rose by 5 %"
    found "that share without its sign",           source: "It rose by 5 % – a record.", passage: "It rose by 5"
    found "a later share of a list, with spaces",  source: "It rose by 5 %, 10 % and 15 %.", passage: "10 % and 15 %"
  end

  # True, and refused all the same: a lost citation costs less than a wrong one.
  describe "known, and left as it is" do
    refused "a sum with its own sign right after a year", source: "By 2025 ~$3 billion will flow.", passage: "~$3 billion will flow"
    found   "the same after a comma",                     source: "By 2025, ~$3 billion will flow.", passage: "~$3 billion will flow"
    refused "a number before a minus sign used as a dash", source: "In 2020 − a hard year − sales fell.", passage: "In 2020"
    found   "the same before a dash",                     source: "In 2020 – a hard year – sales fell.", passage: "In 2020"
    refused "a number after a minus sign used as a dash",  source: "It was a loss − 5 million − last year.", passage: "5 million"
    refused "a decimal with its point first after a year", source: "It rose in 1990 .5 percent.", passage: ".5 percent"
  end

  describe "a minus sign" do
    found   "copied as a hyphen",                 source: "It changed by −5 percent.", passage: "by -5 percent", quote: "by −5 percent"
    found   "copied for a hyphen",                source: "It changed by -5 percent.", passage: "by −5 percent", quote: "by -5 percent"
    found   "copied as a dash between two words", source: "He left − she stayed.", passage: "He left – she stayed", quote: "He left − she stayed"
    found   "at a line end",                      source: "from 1990−\n1995 only", passage: "from 1990-1995", quote: "from 1990−\n1995"
    refused "in a word that is cut",              source: "It is non−compliant now.", passage: "compliant now"
    refused "in a word cut before it",            source: "It is non−compliant now.", passage: "It is non"
  end

  describe "what counts as the same character" do
    found "text across line breaks and runs of spaces",
          source: "the old\n   town\thall", passage: "the old town hall", quote: "the old\n   town\thall"
    found "straight quotes for curly ones",
          source: "She said “it’s over” twice.", passage: %q(said "it's over" twice), quote: "said “it’s over” twice"
    found "a hyphen for a long dash",
          source: "the years 1990–1995 were dry", passage: "the years 1990-1995", quote: "the years 1990–1995"
    found "a letter stored as letter plus accent",
          source: "Le cafe\u0301 est ferme\u0301.", passage: "Le café est", quote: "Le cafe\u0301 est"
    found "joined letters from a typesetter",
          source: "The ﬁrst oﬃce opened.", passage: "The first office", quote: "The ﬁrst oﬃce"
    refused "another letter that looks alike", source: "The сouncil met.", passage: "The council met"
    refused "a missing accent", source: "Le résumé est long.", passage: "Le resume est"
  end

  describe "words broken at a line end" do
    found "the joined word",      source: "all the infor-\nmation we have", passage: "all the information we", quote: "all the infor-\nmation we"
    found "it with a soft hyphen", source: "all the infor\u00AD\nmation we", passage: "all the information", quote: "all the infor\u00AD\nmation"
    found "a soft hyphen inside a line", source: "all the infor\u00ADmation we", passage: "all the information", quote: "all the infor\u00ADmation"
    found "a real hyphen at the line end", source: "a well-\nknown fact", passage: "a well-known fact", quote: "a well-\nknown fact"
    found "the break as it stands", source: "a well-\nknown fact", passage: "a well-\nknown fact"
    found "a range broken after its dash", source: "from 1990–\n1995 only", passage: "from 1990–1995", quote: "from 1990–\n1995"
    refused "a word joined where the source has a real hyphen in the line", source: "a well-known fact", passage: "a wellknown fact"
    refused "a hyphen the source doesn't have", source: "all the information", passage: "all the infor-mation"
    refused "two numbers joined over a line end", source: "call 555-\n1234 now", passage: "call 5551234 now"
    refused "two words joined over a long dash at the line end", source: "he left—\nshe stayed", passage: "he leftshe stayed"
    refused "a word broken without a hyphen", source: "all the infor\nmation", passage: "all the information"
  end

  describe "omissions" do
    it "finds a piece that overlaps itself in the text" do
      source = "The witness said very very very clearly. The hearing ended."
      place  = find(source, "The witness said very … very very … The hearing ended")
      expect(place.quote).to eq("The witness said very … very very … The hearing ended")
      expect(find("so it was very very very clear", "very very").occurrences).to eq(2)
    end

    source = "The council met on Monday in the old town hall, after a long delay, and adjourned at noon."

    [ "…", "...", "[…]", "[...]", "(...)" ].each do |mark|
      found "two pieces joined by #{mark}", source: source,
            passage: "The council met on Monday #{mark} and adjourned at noon.",
            quote: "The council met on Monday … and adjourned at noon."
    end

    it "gives the whole stretch, and the pieces" do
      place = find(source, "The council met … adjourned at noon")
      expect(source[place.at, place.chars]).to start_with("The council met on").and end_with("adjourned at noon")
      expect(place.pieces.map { |at, chars| source[at, chars] }).to eq([ "The council met", "adjourned at noon" ])
    end

    refused "pieces in the wrong order", source: source, passage: "and adjourned at noon … The council met on Monday"
    refused "a true piece beside an invented one", source: source, passage: "The council met on Monday … and voted for war."
    refused "pieces too small to mean anything", source: source, passage: "The council met on Monday … at … noon"
    refused "pieces from far apart", source: "The council met on Monday. #{'Other matters followed. ' * 100}It adjourned at noon.",
            passage: "The council met on Monday. … It adjourned at noon."

    it "uses the place of the first piece that the second one follows" do
      far = "The council met on Monday. #{'Other matters followed. ' * 100}The council met on Monday. It adjourned at noon."
      place = find(far, "The council met on Monday … adjourned at noon")
      expect(place.at).to be > 2_000
    end

    it "finds two omissions when the middle piece also stands too early" do
      filler = "Other matters followed. " * 30
      text   = "The committee met. The report was signed. #{filler}The report was signed. #{filler}The plan was approved."
      place  = find(text, "The committee met … The report was signed … The plan was approved")
      expect(place).to be_present
      expect(place.pieces[1].first).to be > 600
      expect(place.pieces.each_cons(2).map { |(at, chars), (after, _)| after - at - chars }).to all(be <= 1_000)
    end

    found "dots at the edges, as a sign of a cut", source: source, passage: "… in the old town hall …", quote: "in the old town hall"
    found "dots that the source has itself", source: "He paused... and then he left.", passage: "He paused... and then"
    found "the same dots written as one character", source: "He paused... and then he left.", passage: "He paused… and then", quote: "He paused... and then"
  end

  # A page header repeated thousands of times, in a text that isn't plain ASCII.
  it "stays quick in a long text that repeats itself" do
    finder = described_class.new("The council met on Monday in the old café and adjourned. " * 8_000 + "One last word stands here.")
    time   = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
    start  = time.call
    expect(finder.find("The council met on Monday … One last word")).to be_present
    expect(finder.find("The council met on Monday … never there at all")).to be_nil
    expect(finder.find("The council met on Monday … in the old café … and adjourned … One last word")).to be_present
    expect(finder.find("in the old café").occurrences).to eq(8_000)
    expect(time.call - start).to be < 2
  end

  describe "other scripts" do
    found "Chinese inside a run of text", source: "市议会星期一在旧市政厅开会，中午休会。", passage: "星期一在旧市政厅开会"
    found "Japanese",  source: "委員会は月曜日に古い市役所で開かれた。", passage: "月曜日に古い市役所で"
    found "Arabic",    source: "اجتمع المجلس يوم الاثنين في القاعة القديمة.", passage: "المجلس يوم الاثنين"
    found "Russian",   source: "Совет собрался в понедельник в старой ратуше.", passage: "собрался в понедельник"
    found "Hindi",     source: "परिषद की बैठक सोमवार को हुई।", passage: "बैठक सोमवार को"
    refused "a Russian word's head", source: "Советский народ", passage: "Совет"
  end

  describe ".long_enough?" do
    def long_enough?(quote, value) = described_class.long_enough?(quote, value)

    it "wants 20 characters, not counting runs of spaces" do
      expect(long_enough?("met in the old town hall", "a claim")).to be(true)
      expect(long_enough?("in the hall", "a claim")).to be(false)
      expect(long_enough?("in      the          hall", "a claim")).to be(false)
    end

    it "accepts a short passage that holds the value itself, in any letter case" do
      expect(long_enough?("By Jane Doe", "Jane Doe")).to be(true)
      expect(long_enough?("BY JANE DOE", "Jane Doe")).to be(true)
      expect(long_enough?("By Jane Doe", [ "Ann Roe", "Jane Doe" ])).to be(true)
      expect(long_enough?("in 1950", 1950)).to be(true)
    end

    it "is not fooled by an empty value or a part of a word" do
      expect(long_enough?("By Jane Doe", "")).to be(false)
      expect(long_enough?("By Jane Doe", nil)).to be(false)
      expect(long_enough?("By Jane Doering", "Jane Doe")).to be(false)
    end
  end

  describe ".numbers_missing" do
    def missing(value, *quotes) = described_class.numbers_missing(value, quotes)

    it "names the numbers of a value that stand in none of its passages" do
      expect(missing("Founded in 1950 with 12 members", "founded in 1950")).to eq([ "12" ])
      expect(missing("Founded in 1950 with 12 members", "founded in 1950", "its 12 members")).to be_empty
      expect(missing("No numbers here", "none")).to be_empty
    end

    it "compares whole numbers, with or without grouping" do
      expect(missing("10000 people", "some 10,000 people")).to be_empty
      expect(missing("195 people", "in 1950")).to eq([ "195" ])
      expect(missing("1.5 percent", "15 percent")).to eq([ "1.5" ])
    end

    it "looks inside lists and objects" do
      expect(missing([ "in 1950", { "count" => 12 } ], "in 1950")).to eq([ "12" ])
    end
  end
end
