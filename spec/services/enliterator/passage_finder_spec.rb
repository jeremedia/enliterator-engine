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
