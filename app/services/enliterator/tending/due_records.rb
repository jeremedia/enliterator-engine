# frozen_string_literal: true

module Enliterator
  module Tending
    # Which records of one model `rake enliterator:tend` enqueues for one facet, at
    # most +batch+. Due is a record without a completed reading inside stale_after.
    #
    # Those that have waited longest come first: since their last try, or since they
    # were made if there was none. So a record that keeps failing goes to the back of
    # the line, and new records and old ones take turns.
    #
    #   failed a short while ago    held back until the pause is over
    #   no model may read it        passed over. The reading would be refused before
    #                               there is a visit, so nothing would ever move the
    #                               record back in line.
    class DueRecords
      # Under a day, unlike the planner's pause: after 24 hours, a daily run would find
      # yesterday's failure minutes too young and skip a day.
      PAUSE = 20.hours

      # held: how many were held back. passed_over: how many were met on the way that no
      # model may read. first_refusal: what stands in the way of the first of them.
      attr_reader :records, :held, :passed_over, :first_refusal

      def initialize(model, facet, batch:, stale_after: Enliterator.configuration.stale_after)
        @model       = model
        @facet       = facet.to_s
        @batch       = batch
        @cutoff      = Time.current - stale_after
        @held        = 0
        @passed_over = 0
        find!
      end

      # Are there more than fit into the batch?
      def capped? = @capped

      private

      # Down the line until the batch is full and one more shows that there is more.
      def find!
        found = []
        in_line.each_slice(@batch + 1) do |keys|
          records = @model.where(key => keys).index_by { |record| record.public_send(key) }
          keys.filter_map { |k| records[k] }.each do |record|
            break if found.size > @batch
            readable?(record) ? found << record : @passed_over += 1
          end
          break if found.size > @batch
        end
        @capped  = found.size > @batch
        @records = found.first(@batch)
      end

      def readable?(record)
        refusal = Enliterator::Tending::Visitor.new(record, facet: @facet).refusal or return true
        @first_refusal ||= refusal
        false
      end

      # The keys of the due records, longest waiting first.
      def in_line
        due    = @model.joins("LEFT JOIN (#{tries.to_sql}) tries ON tries.tendable_id = CAST(#{column(key)} AS TEXT)")
                       .where("tries.last_read IS NULL OR tries.last_read < ?", @cutoff)
        paused = due.where("tries.last_failure > ?", PAUSE.ago)
        @held  = paused.count

        since = [ "tries.last_try" ]
        since << column("created_at") if @model.column_names.include?("created_at")
        due.where("tries.last_failure IS NULL OR tries.last_failure <= ?", PAUSE.ago)
           .reorder(Arel.sql("COALESCE(#{since.join(', ')}) ASC NULLS FIRST, #{column(key)}"))
           .pluck(Arel.sql(column(key)))
      end

      # One row per record that was ever tried on this facet. Joined once, on purpose:
      # with Postgres' default work_mem, NOT IN over 300,000 records ran past 20
      # seconds; this takes half a second.
      def tries
        Enliterator::Visit.where(tendable_type: @model.name, facet: @facet).group(:tendable_id).select(<<~SQL)
          tendable_id,
          MAX(created_at) AS last_try,
          MAX(finished_at) FILTER (WHERE status = 'succeeded' AND applied) AS last_read,
          MAX(created_at) FILTER (WHERE status = 'failed' AND context_id IS NULL) AS last_failure
        SQL
      end

      def key = @model.primary_key
      def column(name) = "#{@model.quoted_table_name}.#{@model.connection.quote_column_name(name)}"
    end
  end
end
