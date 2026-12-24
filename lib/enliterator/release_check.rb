# frozen_string_literal: true

module Enliterator
  # The release guard behind `rake release` (engine Rakefile only; hosts never load
  # this file). Enliterator::VERSION is the single source of the release, so a
  # release may only be cut once VERSION names a new one. When the tag already
  # exists, Bundler's `release:source_control_push` skips the tag AND the push and
  # still ends without an error: the release looks done, and nothing went out.
  # This stops with the reason instead. (Tags through v0.90.2 all carry VERSION
  # "0.1.0", so this task did not make them.)
  module ReleaseCheck
    # One grammar for VERSION and the release tags: numbers only, so a prerelease
    # tag can never exist unseen by this check.
    NUMBER_RX = /\A\d+(?:\.\d+)*\z/
    TAG_RX    = /\Av(\d+(?:\.\d+)*)\z/

    module_function

    # Problems with cutting a release of +version+ given the repo's +tags+.
    # Empty means the release may be cut.
    def problems(version:, tags:)
      unless Gem::Version.correct?(version)
        return [ "VERSION #{version.inspect} is not a valid version (lib/enliterator/version.rb)" ]
      end
      unless version.match?(NUMBER_RX)
        return [ "VERSION #{version.inspect} is not a release number (numbers and dots only, no prerelease)" ]
      end

      current  = Gem::Version.new(version)
      released = tags.filter_map { |t| t[TAG_RX, 1] }.map { |v| Gem::Version.new(v) }
      latest   = released.max

      if released.include?(current)
        [ "v#{version} is already tagged; bump VERSION in lib/enliterator/version.rb to the release being cut" ]
      elsif latest && current < latest
        [ "VERSION #{version} is behind the latest release tag v#{latest}; bump it to the release being cut" ]
      else
        []
      end
    end

    # Tag names out of `git ls-remote --tags`. The remote's list, not the checkout's:
    # a clone that never fetched a tag would approve its number a second time.
    def remote_tags(listing)
      listing.lines.filter_map { |line| line[%r{\trefs/tags/(\S+?)(?:\^\{\})?$}, 1] }.uniq
    end

    # Every tag that counts: the remote's AND the checkout's. A local tag that was
    # never pushed matters too: Bundler finds it and skips the release without an
    # error, and a later `git push --tags` would publish whatever commit it is on.
    def known_tags(remote_listing:, local_listing:) = remote_tags(remote_listing) | local_listing.split

    # Problems with the place a release is cut from. `rake release` pushes the branch
    # that is checked out, so only main may be, and it must hold all the remote has.
    def place_problems(branch:, remote_main:, contains_remote_main:)
      return [ "releases are cut only from main, not from #{branch.empty? ? 'a detached HEAD' : branch}" ] unless branch == "main"
      return [ "the remote's main could not be read" ] if remote_main.nil?
      return [ "main does not contain the remote's main (#{remote_main[0, 7]}); fetch and merge first" ] unless contains_remote_main

      []
    end
  end
end
