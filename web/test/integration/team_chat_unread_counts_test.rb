# frozen_string_literal: true

require 'test_helper'

# Every open chat tab polls the room list's unread and mention counts every few seconds, so their
# cost must not grow with the number of rooms.
class TeamChatUnreadCountsTest < ActionDispatch::IntegrationTest
  setup do
    Rack::Attack.cache.store.clear if defined?(Rack::Attack)
    Current.tenant = tenants(:default_tenant)
    @admin = users(:regular_user)
    @other = User.create!(tenant: Current.tenant, email: 'chat-other@example.com', role: 'manager', password: 'password123', name: 'Mo Manager')
    sign_in(@admin)
    get team_chat_path # makes the default rooms
  end

  teardown do
    Current.reset
    Rack::Attack.cache.store.clear if defined?(Rack::Attack)
  end

  test 'counting unread messages takes one query however many rooms there are' do
    few = message_count_queries { get team_chat_unread_path, as: :json }
    8.times { |i| room("extra-#{i}").messages.create!(user: @other, body: 'hello') }
    many = message_count_queries { get team_chat_unread_path, as: :json }

    assert_equal 8, response.parsed_body['unread']
    assert_equal [1, 1], [few.size, many.size], "message queries with the default rooms, then with 8 more:\n#{(few + many).join("\n")}"
  end

  test 'counts leave out read, deleted, pending and own messages, and keep threads to mentions' do
    read = room('read')
    read.messages.create!(user: @other, body: 'seen')
    read.membership_for(@admin).mark_read!(read.messages.maximum(:id))
    read.membership_for(@other)
    root = read.messages.create!(user: @other, body: 'new', mentions: [@admin.id])
    read.messages.create!(user: @other, body: 'in a thread', parent: root, mentions: [@other.id, @admin.id])
    read.messages.create!(user: @other, body: 'someone else', parent: root, mentions: [@admin.id + 1000])
    read.messages.create!(user: @admin, body: 'mine')
    read.messages.create!(author_kind: 'assistant', body: 'from Rupert')
    read.messages.create!(author_kind: 'assistant', status: 'pending', body: '')
    read.messages.create!(user: @other, body: 'gone', deleted_at: Time.current)
    never_opened = room('never-opened')
    never_opened.messages.create!(user: @other, body: 'hi')

    get team_chat_messages_path('admins'), as: :json
    rooms = response.parsed_body['rooms'].index_by { |row| row['slug'] }
    assert_equal [2, 2], rooms['read'].values_at('unread', 'mentions')
    assert_equal [1, 0], rooms['never-opened'].values_at('unread', 'mentions')
    assert_equal [0, 0], rooms['admins'].values_at('unread', 'mentions')
  end

  private

  def room(name)
    TeamChat::Room.create!(name: name, created_by: @other)
  end

  # The statements that read chat messages, leaving out Rails looking up the table's columns.
  def message_count_queries(&)
    statements = []
    counter = lambda do |*, payload|
      statements << payload[:sql] if !payload[:cached] && payload[:name] != 'SCHEMA' && payload[:sql].match?(/\ASELECT.*chat_messages/m)
    end
    ActiveSupport::Notifications.subscribed(counter, 'sql.active_record', &)
    statements
  end
end
