# frozen_string_literal: true

module Enliterator
  # IN-HOUSE ONLY: records whose text, and whatever was learned from it, reaches
  # no model outside the policy's `on_prem_tiers`.
  #
  #   class Interview < ApplicationRecord
  #     include Enliterator::Tendable
  #     scope :enliterator_on_prem_only, -> { where(restricted: true) }   # which records
  #     def enliterator_on_prem_only? = restricted?                       # this record?
  #   end
  #
  # Every path that calls a model asks here first. A path that handles one
  # record refuses it or leaves it out (`permits?`, `check!`). A path that reads
  # the whole collection (chat, the considerer, tool calls) runs inside
  # `outside`, an audience scope without the marked records; that needs the
  # class method, so a model with the instance method alone is refused there.
  # No model carries the mark ⇒ nothing here runs a query or opens a scope.
  module InHouse
    # A model was about to be given a record it may not see.
    class Refused < ConfigurationError
      # Its messages hold a class, an id and what to do, nothing of a record's content.
      def for_log = message
    end

    MARK = :enliterator_on_prem_only?
    LIST = :enliterator_on_prem_only

    module_function

    # Is this record marked? A Part carries its record's mark.
    def only?(record)
      if record.is_a?(Enliterator::Part)
        return in_use? if record.record.nil?   # nothing says whose text it is
        record = record.record
      end
      record.respond_to?(MARK) && !!record.public_send(MARK)
    end

    # May this adapter be given marked records? Its own `on_prem?` decides when
    # it has one; else the name it goes by must be one of the in-house tiers.
    def allows?(adapter)
      return !!adapter.on_prem? if adapter.respond_to?(:on_prem?)
      adapter.respond_to?(:model_id) && Enliterator.staffing.on_prem_tiers.include?(adapter.model_id.to_s)
    end

    def permits?(record, adapter) = !only?(record) || allows?(adapter)

    def check!(record, adapter, tier: nil)
      return if permits?(record, adapter)
      name  = adapter.model_id.to_s if adapter.respond_to?(:model_id)
      model = name.present? ? "the model #{name.inspect}" : "the model"
      raise Refused, refusal(record, tier ? "#{model} at tier #{tier.to_s.inspect}" : model)
    end

    def refusal(record, model = "the model")
      "#{record.class.name}/#{record.id} is in-house only, and #{model} is not known as in-house. " \
      "If it is, put its model_id into on_prem_tiers or let the adapter answer on_prem? with true"
    end

    # Run the block with the marked records out of sight, unless every one of
    # +adapters+ is in-house. No adapter given: nobody knows who is asking, so
    # they are out of sight. An audience scope around it stays in force.
    def outside(*adapters, &block)
      return yield if adapters.any? && adapters.all? { |a| allows?(a) }
      return yield unless in_use?
      Enliterator::MemberScope.with(unmarked_relations, &block)
    end

    # Does any tended model define the mark?
    def in_use? = tended_classes.any? { |klass| marks?(klass) }

    def marks?(klass) = klass.method_defined?(MARK)

    # The registry fills as models load. Where the host loads them lazily, the
    # visit log names the ones not loaded yet.
    def tended_classes
      return Enliterator.tendable_models if Rails.application&.config&.eager_load
      Enliterator.tendable_models | Enliterator::Visit.host_tendable_types.filter_map(&:safe_constantize)
    end

    # What may be seen now, minus the marked records.
    def unmarked_relations
      seen = Enliterator::MemberScope.current || tended_classes.map(&:all)
      seen.map do |rel|
        klass = rel.klass
        next rel unless marks?(klass)
        unless klass.respond_to?(LIST)
          raise Refused, "#{klass.name} defines #{MARK} but not #{klass.name}.#{LIST} (a scope of the marked " \
                         "records), so they can't be kept from a model that reads the whole collection"
        end
        key = klass.primary_key
        rel.where.not(key => klass.unscoped.merge(klass.public_send(LIST)).select(key))
      end
    end
  end
end
