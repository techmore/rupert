# frozen_string_literal: true

require 'test_helper'

# The status-bar chat badge asks for messages on every page an administrator opens. It shows the
# room counts and one line of the latest message, so it must not fetch a whole page of history.
class TeamChatBadgePollTest < ActionDispatch::IntegrationTest
  setup do
    Rack::Attack.cache.store.clear if defined?(Rack::Attack)
    Current.tenant = tenants(:default_tenant)
    @admin = users(:regular_user)
    @other = User.create!(tenant: Current.tenant, email: 'badge-other@example.com', role: 'manager', password: 'password123', name: 'Mo Manager')
    sign_in(@admin)
    get team_chat_path # makes the default rooms
    @room = TeamChat::Room.find_by!(slug: 'admins')
    60.times { |i| @room.messages.create!(user: @other, body: "Message #{i} #{'about the tea shelf ' * 10}") }
    @room.messages.create!(user: @admin, body: 'My own reply')
  end

  teardown do
    Current.reset
    Rack::Attack.cache.store.clear if defined?(Rack::Attack)
  end

  test 'the page polls with the badge parameter' do
    get customers_path
    url = css_select('[data-team-chat-badge-url-value]').first['data-team-chat-badge-url-value']
    get url, as: :json
    size = response.body.bytesize
    messages = response.parsed_body['messages'].size

    assert_operator size, :<, 3_000, "badge poll answered #{messages} messages, #{size} bytes"
    assert_equal ["Message 59 #{'about the tea shelf ' * 10}".strip], response.parsed_body['messages'].map { |row| row['body'].strip }
    assert_equal 60, response.parsed_body['rooms'].find { |row| row['slug'] == 'admins' }['unread']
  end

  test 'later badge polls still report a new message, and the chat page still gets its history' do
    get team_chat_messages_path('admins', badge: 1), as: :json
    since = response.parsed_body['now']
    @room.messages.create!(user: @other, body: 'Newest')
    get team_chat_messages_path('admins', badge: 1, since: since), as: :json
    assert_includes response.parsed_body['messages'].pluck('body'), 'Newest'

    get team_chat_messages_path('admins'), as: :json
    assert_equal 50, response.parsed_body['messages'].size
    assert response.parsed_body.key?('presence')
  end
end
