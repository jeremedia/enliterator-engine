# frozen_string_literal: true

module Enliterator
  module Chat
    # v0.39: a retained chat session (the dev/demo backend's conversations).
    class Conversation < Enliterator::ApplicationRecord
      self.table_name = "enliterator_chat_conversations"

      has_many :turns, -> { order(:ordinal) }, class_name: "Enliterator::Chat::Turn",
               foreign_key: :conversation_id, dependent: :destroy, inverse_of: :conversation

      validates :token, presence: true, uniqueness: true

      SOURCES = %w[live eval].freeze

      # The token opens a conversation for reading: it stands in the replay link and is
      # passed on with it. Adding to the conversation takes a TICKET, the token signed by
      # this app. The chat page gets one for a new conversation each time it is rendered,
      # and no link holds it. So a browser can neither choose a token nor add to a
      # conversation it only has the link of.
      class << self
        def new_ticket = tickets.generate(SecureRandom.uuid)

        # The token in a ticket, or nil if this app didn't sign it.
        def token_in(ticket) = tickets.verified(ticket.to_s)

        # The conversation with this token, made if there is none yet. If another
        # question makes it at the same moment, that one is used: Rails would hand
        # back an unsaved copy, because the token's uniqueness is a validation too.
        def with_token(token, **attributes)
          conversation = find_or_create_by(token: token) { |c| c.assign_attributes(attributes) }
          conversation.persisted? ? conversation : uncached { find_by!(token: token) }
        end

        private

        def tickets = Rails.application.message_verifier("enliterator/chat/conversation")
      end
    end
  end
end
