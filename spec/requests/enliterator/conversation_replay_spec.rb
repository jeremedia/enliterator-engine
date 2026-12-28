# frozen_string_literal: true
require "rails_helper"
RSpec.describe "Conversation replay", type: :request do
  after { Enliterator.configuration.chat_retention = nil }

  def make_conversation(token = "rtok")
    conv = Enliterator::Chat::Conversation.create!(token: token, source: "live")
    conv.turns.create!(ordinal: 1, question: "q one",
      events: [ { "event" => "token", "data" => { "t" => "answer one" } },
                { "event" => "done",  "data" => {} } ])
    conv.turns.create!(ordinal: 2, question: "q two",
      events: [ { "event" => "followups", "data" => { "items" => [ "next?" ] } },
                { "event" => "done", "data" => {} } ])
    conv
  end

  it "404s when chat_retention is off" do
    Enliterator.configuration.chat_retention = nil
    make_conversation
    get "/enliterator/chat/replay/rtok"
    expect(response).to have_http_status(:not_found)
  end

  it "re-emits the stored events with replay_user markers and replay_end" do
    Enliterator.configuration.chat_retention = true
    make_conversation
    get "/enliterator/chat/replay/rtok"
    body = response.body
    expect(body.scan("event: replay_user").size).to eq(2)   # one per turn
    expect(body).to include("q one").and include("q two")
    expect(body).to include("answer one")
    expect(body).to include("event: followups")
    expect(body).to include("event: replay_end")
  end

  it "opens the conversation with exactly this token, never one by its number" do
    Enliterator.configuration.chat_retention = true
    first = make_conversation
    get "/enliterator/chat/replay/#{first.id}"
    expect(response).to have_http_status(:not_found)

    # Rails reads "17f0-…" as the number 17 where it expects one.
    token  = "#{first.id}f0-made-up"
    second = make_conversation(token)
    second.turns.first.update!(question: "asked in the second")
    get "/enliterator/chat/replay/#{token}"
    expect(response.body).to include("asked in the second")
    expect(response.body).not_to include("q one")
  end

  it "is what the list of conversations links to" do
    Enliterator.configuration.chat_retention = true
    make_conversation("a-token")
    get "/enliterator/conversations"
    expect(response.body).to include("replay=a-token")
  end

  it "404s for an unknown id/token" do
    Enliterator.configuration.chat_retention = true
    get "/enliterator/chat/replay/nope"
    expect(response).to have_http_status(:not_found)
  end
end
