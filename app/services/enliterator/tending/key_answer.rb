# frozen_string_literal: true

module Enliterator
  module Tending
    # What one answer means for ONE key that a host has marked (Policy#keys_hold):
    # all entries for the key together, whatever their order, become one step against
    # the claim that stands. Decides only; the Visitor writes.
    #
    # An entry with a value beats every empty entry and DELETE. For :one the last of
    # several values counts. For :several they are joined into one list, which ADD adds
    # to the standing list and UPDATE (or a DELETE beside the values) puts in its place.
    class KeyAnswer
      # action: :keep, :write or :retire. value and from (the entries it came from)
      # belong to :write; joined says whether the standing claim's terms are in it.
      # notes: :several_values, :not_joined.
      Step = Data.define(:action, :value, :from, :joined, :notes)

      # entries: [{ op:, value:, raw: }], op resolved. standing: the live claim, or nil.
      def initialize(holding, entries, standing)
        @holding, @entries, @standing = holding, entries, standing
        @notes = []
      end

      def step
        return keep if @standing&.locked

        # "The claim still holds" proposes nothing while one stands.
        entries = @standing ? @entries.reject { |e| e[:op] == "NOOP" } : @entries
        valued  = entries.reject { |e| e[:op] == "DELETE" || blank?(e[:value]) }

        if valued.empty?
          without_a_value(entries)
        elsif @holding == :several
          several(valued, deleted: entries.any? { |e| e[:op] == "DELETE" })
        else
          @notes << :several_values if valued.map { |e| e[:value] }.uniq.size > 1
          replace(valued.last[:value], valued.last(1))
        end
      end

      private

      def without_a_value(entries)
        return keep if @standing.nil?
        return Step.new(action: :retire, value: nil, from: [], joined: false, notes: @notes) if entries.any? { |e| e[:op] == "DELETE" }

        emptied = entries.reverse.find { |e| e[:op] == "UPDATE" }
        emptied ? replace(emptied[:value], [ emptied ]) : keep
      end

      # An object outside a list (a term with its definition, say) is never wrapped or
      # joined: nobody can tell whether it is one term or the whole value.
      def several(valued, deleted:)
        bare, terms = valued.partition { |e| e[:value].is_a?(Hash) }
        replacing   = deleted || valued.any? { |e| e[:op] == "UPDATE" }
        standing    = @standing && !blank?(@standing.value) ? @standing.value : nil

        if terms.empty?
          @notes << :several_values if bare.map { |e| e[:value] }.uniq.size > 1
          return replace(bare.last[:value], bare.last(1)) if replacing || standing.nil?
          return not_joined
        end

        @notes << :not_joined if bare.any?
        list = join(terms.map { |e| e[:value] })
        return write(list, terms) if standing.nil? || (replacing && standing.is_a?(Hash))
        return not_joined if standing.is_a?(Hash)

        old, whole = join([ standing ]), join([ standing, list ])
        return whole.size == old.size ? keep : write(whole, terms, joined: true) unless replacing

        # A term that stands already keeps the spelling it has there.
        spelled = old.index_by { |term| same(term) }
        list    = list.map { |term| spelled.fetch(same(term), term) }
        return keep if list.size == old.size && whole.size == old.size

        # The whole standing list with more in it is what an ADD would have made.
        write(list, terms, joined: list.size == whole.size)
      end

      def join(values)
        values.flat_map { |v| v.is_a?(Array) ? v : [ v ] }.reject { |term| blank?(term) }
              .uniq { |term| same(term) }
      end

      # Two terms are the same if only letter case and outer spaces differ.
      def same(term) = term.is_a?(String) ? term.strip.downcase : term

      # The same value again is a survival, not a change: the claim keeps its origin.
      def replace(value, from) = @standing && @standing.value == value ? keep : write(value, from)

      def write(value, from, joined: false) = Step.new(action: :write, value: value, from: from, joined: joined, notes: @notes.uniq)
      def keep       = Step.new(action: :keep, value: nil, from: [], joined: false, notes: @notes.uniq)
      def not_joined = (@notes << :not_joined) && keep

      def blank?(value) = Enliterator::Claim.blank_value?(value)
    end
  end
end
