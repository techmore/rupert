# frozen_string_literal: true

require 'test_helper'

# The vendor list shows two purchase-order counts per row; they must not cost queries per row.
class VendorListQueriesTest < ActionDispatch::IntegrationTest
  setup do
    Current.tenant = tenants(:default_tenant)
    users(:regular_user).update!(role: 'admin')
    sign_in(users(:regular_user))
    @busy = Purchasing::Vendor.create!(name: 'Busy Botanicals')
    %w[draft ordered received cancelled].each_with_index do |status, i|
      order = @busy.purchase_orders.create!(order_number: "PO-#{i}")
      order.update_columns(status: status)
    end
    @idle = Purchasing::Vendor.create!(name: 'Idle Imports')
  end

  teardown { Current.reset }

  test 'the list counts purchase orders in one query however many vendors there are' do
    few = order_queries { get purchasing_vendors_path }
    assert_response :success
    10.times { |i| Purchasing::Vendor.create!(name: "Vendor #{i}") }
    many = order_queries { get purchasing_vendors_path }

    assert_equal [1, 1], [few, many], 'purchase-order queries with 2 vendors, then with 12'
  end

  test 'each row shows all orders and the open ones' do
    get purchasing_vendors_path
    cells = css_select('tbody tr').to_h { |row| row.css('td').map { |cell| cell.text.squish }.then { |texts| [texts.first, texts.last(2)] } }
    assert_equal ['4', '2 open'], cells['Busy Botanicals']
    assert_equal ['0', '—'], cells['Idle Imports']
  end

  private

  def order_queries(&)
    count = 0
    counter = ->(*, payload) { count += 1 if !payload[:cached] && payload[:sql].match?(/\ASELECT.*FROM "purchase_orders"/m) }
    ActiveSupport::Notifications.subscribed(counter, 'sql.active_record', &)
    count
  end
end
