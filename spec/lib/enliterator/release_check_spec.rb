# frozen_string_literal: true

require "rails_helper"
require "enliterator/release_check"

# The release is Enliterator::VERSION (hub ledger 1e2df0, option A): the gemspec
# reads it and `rake release` refuses to tag unless it names a new release.
RSpec.describe Enliterator::ReleaseCheck do
  let(:tags) { %w[v0.89 v0.90 v0.90.1 not-a-release v0.9] }

  it "passes a VERSION newer than every release tag" do
    expect(described_class.problems(version: "0.91.0", tags: tags)).to eq([])
  end

  it "refuses a VERSION that is already tagged (the unbumped release)" do
    expect(described_class.problems(version: "0.90.1", tags: tags).first).to include("already tagged")
  end

  it "refuses a VERSION behind the latest release tag" do
    expect(described_class.problems(version: "0.1.0", tags: tags).first).to include("behind the latest release tag v0.90.1")
  end

  it "compares versions numerically, not as strings" do
    expect(described_class.problems(version: "0.10.0", tags: %w[v0.9])).to eq([])
  end

  it "ignores tags that do not name a release" do
    expect(described_class.problems(version: "0.1.0", tags: %w[not-a-release vnext])).to eq([])
  end

  it "refuses a prerelease VERSION, tagged or not: release tags are numbers only" do
    expect(described_class.problems(version: "0.91.0.pre", tags: tags).first).to include("not a release number")
    expect(described_class.problems(version: "0.90.4.pre", tags: %w[v0.90.4.pre]).first).to include("not a release number")
  end

  it "reads the tags the REMOTE lists, peeled entries included" do
    listing = "aaa\trefs/tags/v0.90\nbbb\trefs/tags/v0.90^{}\nccc\trefs/tags/v0.90.1\nddd\trefs/tags/not-a-release\n"
    expect(described_class.remote_tags(listing)).to eq(%w[v0.90 v0.90.1 not-a-release])
  end

  it "refuses a number that only a LOCAL tag holds: Bundler would skip the release without an error" do
    remote = "aaa\trefs/heads/main\nbbb\trefs/tags/v0.90.2\n"
    known  = described_class.known_tags(remote_listing: remote, local_listing: "v0.90.2\nv0.90.3\n")
    expect(known).to eq(%w[v0.90.2 v0.90.3])
    expect(described_class.problems(version: "0.90.3", tags: known).first).to include("already tagged")
  end

  it "still refuses a number that only the REMOTE holds" do
    known = described_class.known_tags(remote_listing: "bbb\trefs/tags/v0.90.3\n", local_listing: "")
    expect(described_class.problems(version: "0.90.3", tags: known).first).to include("already tagged")
  end

  describe "the place a release may be cut from" do
    let(:good) { { branch: "main", remote_main: "abc123", contains_remote_main: true } }

    it "passes main when it contains the remote's main" do
      expect(described_class.place_problems(**good)).to eq([])
    end

    it "refuses any other branch, and a detached HEAD" do
      expect(described_class.place_problems(**good, branch: "feature").first).to include("only from main")
      expect(described_class.place_problems(**good, branch: "").first).to include("only from main")
    end

    it "refuses when the remote has no main to compare with" do
      expect(described_class.place_problems(**good, remote_main: nil).first).to include("could not be read")
    end

    it "refuses a main that lacks commits the remote has" do
      expect(described_class.place_problems(**good, contains_remote_main: false).first).to include("does not contain")
    end
  end

  it "refuses an invalid VERSION" do
    expect(described_class.problems(version: "next", tags: tags).first).to include("not a valid version")
  end

  it "is the version the gemspec ships" do
    spec = Gem::Specification.load(File.expand_path("../../../enliterator.gemspec", __dir__))
    expect(spec.version.to_s).to eq(Enliterator::VERSION)
  end
end
