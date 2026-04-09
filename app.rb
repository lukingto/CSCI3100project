require 'sinatra'
require 'active_record'
require 'csv'
require 'json'
require 'rack/utils'

ActiveRecord::Base.establish_connection(
  adapter: 'sqlite3',
  database: File.expand_path('db/development.sqlite3', __dir__)
)

unless ActiveRecord::Base.connection.data_source_exists?('items')
  ActiveRecord::Schema.define do
    create_table :items do |t|
      t.string :name
      t.text :description
      t.decimal :price, precision: 10, scale: 2
      t.string :category
      t.boolean :available, default: true
      t.string :status, default: 'available', null: false
      t.string :community, default: 'General', null: false
      t.string :seller_name, default: 'Unknown seller', null: false
      t.timestamps
    end
  end
end

unless ActiveRecord::Base.connection.column_exists?(:items, :status)
  ActiveRecord::Schema.define do
    add_column :items, :status, :string, default: 'available', null: false
  end

  ActiveRecord::Base.connection.execute(<<~SQL)
    UPDATE items
    SET status = CASE
      WHEN available = 1 THEN 'available'
      ELSE 'sold'
    END
  SQL
end

unless ActiveRecord::Base.connection.column_exists?(:items, :community)
  ActiveRecord::Schema.define do
    add_column :items, :community, :string, default: 'General', null: false
  end

  ActiveRecord::Base.connection.execute("UPDATE items SET community = 'General' WHERE community IS NULL OR community = ''")
end

unless ActiveRecord::Base.connection.column_exists?(:items, :seller_name)
  ActiveRecord::Schema.define do
    add_column :items, :seller_name, :string, default: 'Unknown seller', null: false
  end

  ActiveRecord::Base.connection.execute("UPDATE items SET seller_name = 'Unknown seller' WHERE seller_name IS NULL OR seller_name = ''")
end

unless ActiveRecord::Base.connection.data_source_exists?('bids')
  ActiveRecord::Schema.define do
    create_table :bids do |t|
      t.references :item, null: false
      t.decimal :amount, precision: 10, scale: 2, null: false
      t.string :bidder_name, null: false
      t.timestamps
    end
  end
end

unless ActiveRecord::Base.connection.data_source_exists?('search_logs')
  ActiveRecord::Schema.define do
    create_table :search_logs do |t|
      t.string :keyword, null: false
      t.string :community, default: 'All Communities', null: false
      t.timestamps
    end
  end
end

class ApplicationRecord < ActiveRecord::Base
  self.abstract_class = true
end

require_relative 'app/models/item'
require_relative 'app/models/bid'
require_relative 'app/models/search_log'

class MyApp < Sinatra::Base
  set :views, File.expand_path('app/views', __dir__)
  set :host_authorization, { permitted_hosts: [] }

  helpers do
    def parse_date(value)
      stripped = value.to_s.strip
      return if stripped.empty?

      Date.parse(stripped)
    rescue ArgumentError
      nil
    end

    def apply_time_range(scope, column_name, start_date, end_date)
      if start_date && end_date
        scope.where(column_name => start_date.beginning_of_day..end_date.end_of_day)
      elsif start_date
        scope.where("#{column_name} >= ?", start_date.beginning_of_day)
      elsif end_date
        scope.where("#{column_name} <= ?", end_date.end_of_day)
      else
        scope
      end
    end

    def normalize_label(value, fallback)
      label = value.to_s.strip
      label.empty? ? fallback : label
    end

    def normalize_count_hash(hash, fallback)
      normalized = Hash.new(0)
      hash.each do |key, count|
        normalized[normalize_label(key, fallback)] += count
      end
      normalized
    end

    def h(text)
      Rack::Utils.escape_html(text.to_s)
    end

    def number_to_currency(value)
      return '$0.00' if value.nil?

      format('$%.2f', value.to_f)
    end

    def format_datetime(value)
      return '-' if value.nil?

      value.strftime('%Y-%m-%d %H:%M:%S')
    end

    def format_percentage(value)
      format('%.1f%%', value.to_f)
    end
  end

  get '/' do
    redirect '/items'
  end

  get '/items' do
    @items = Item.order(created_at: :desc)
    erb :'items/index'
  end

  get '/analytics' do
    @available_communities = Item.distinct.order(:community).pluck(:community).map { |value| normalize_label(value, 'General') }
    @selected_community = params['community'].to_s.strip
    @selected_start_date = parse_date(params['start_date'])
    @selected_end_date = parse_date(params['end_date'])

    filtered_items = Item.all
    if !@selected_community.empty?
      filtered_items = filtered_items.where(community: @selected_community)
    end
    filtered_items = apply_time_range(filtered_items, :created_at, @selected_start_date, @selected_end_date)

    filtered_bids = Bid.joins(:item)
    if !@selected_community.empty?
      filtered_bids = filtered_bids.where(items: { community: @selected_community })
    end
    filtered_bids = apply_time_range(filtered_bids, :created_at, @selected_start_date, @selected_end_date)

    filtered_search_logs = SearchLog.all
    if !@selected_community.empty?
      filtered_search_logs = filtered_search_logs.where(community: [@selected_community, 'All Communities'])
    end
    filtered_search_logs = apply_time_range(filtered_search_logs, :created_at, @selected_start_date, @selected_end_date)

    today_range = Time.now.beginning_of_day..Time.now.end_of_day
    community_items_today = Item.all
    community_items_today = community_items_today.where(community: @selected_community) if !@selected_community.empty?

    status_counts = normalize_count_hash(filtered_items.group(:status).count, 'available')
    @status_overview = {
      'Available' => status_counts['available'],
      'Reserved' => status_counts['reserved'],
      'Sold' => status_counts['sold']
    }

    seller_names = filtered_items.where.not(seller_name: [nil, '']).distinct.pluck(:seller_name)
    buyer_names = filtered_bids.where.not(bidder_name: [nil, '']).distinct.pluck(:bidder_name)

    @total_items = filtered_items.count
    @total_users = (seller_names + buyer_names).uniq.count
    @new_items_today = community_items_today.where(created_at: today_range).count
    @transactions_today = community_items_today.where(status: 'sold', updated_at: today_range).count
    @filter_summary = []
    @filter_summary << (@selected_community.empty? ? 'All colleges' : @selected_community)
    if @selected_start_date || @selected_end_date
      range_text = [@selected_start_date&.strftime('%Y-%m-%d') || 'Beginning', @selected_end_date&.strftime('%Y-%m-%d') || 'Today'].join(' → ')
      @filter_summary << range_text
    else
      @filter_summary << 'All dates'
    end

    @status_chart = {
      labels: @status_overview.keys,
      values: @status_overview.values
    }

    sold_by_category = normalize_count_hash(filtered_items.where(status: 'sold').group(:category).count, 'Uncategorized')
    sorted_categories = sold_by_category.sort_by { |category, count| [-count, category] }
    @category_sales_chart = {
      labels: sorted_categories.map(&:first),
      values: sorted_categories.map(&:last)
    }

    community_items = Item.all
    community_items = apply_time_range(community_items, :created_at, @selected_start_date, @selected_end_date)
    community_items = community_items.where(community: @selected_community) if !@selected_community.empty?

    community_bids = Bid.joins(:item)
    community_bids = apply_time_range(community_bids, :created_at, @selected_start_date, @selected_end_date)
    community_bids = community_bids.where(items: { community: @selected_community }) if !@selected_community.empty?

    listings_by_community = normalize_count_hash(community_items.group(:community).count, 'General')
    transactions_by_community = normalize_count_hash(community_items.where(status: 'sold').group(:community).count, 'General')
    bids_by_community = normalize_count_hash(community_bids.group('items.community').count, 'General')
    community_names = (listings_by_community.keys + transactions_by_community.keys + bids_by_community.keys).uniq.sort

    @community_comparison_chart = {
      labels: community_names,
      listings: community_names.map { |name| listings_by_community[name] },
      transactions: community_names.map { |name| transactions_by_community[name] }
    }

    community_activity_rows = community_names.map do |name|
      listings_count = listings_by_community[name]
      transaction_count = transactions_by_community[name]
      bid_count = bids_by_community[name]
      activity_score = listings_count + bid_count + (transaction_count * 2)
      {
        name: name,
        listings: listings_count,
        transactions: transaction_count,
        bids: bid_count,
        score: activity_score
      }
    end.sort_by { |entry| [-entry[:score], -entry[:transactions], -entry[:listings], entry[:name]] }

    @community_activity = community_activity_rows.first(5)
    @community_activity_chart = {
      labels: @community_activity.map { |entry| entry[:name] },
      scores: @community_activity.map { |entry| entry[:score] }
    }

    keyword_counts = normalize_count_hash(filtered_search_logs.group(:keyword).count, 'Unknown keyword')
                      .reject { |keyword, _| keyword == 'Unknown keyword' }
    @popular_searches = keyword_counts.sort_by { |keyword, count| [-count, keyword] }.first(5)

    @buyer_activity = normalize_count_hash(filtered_bids.group(:bidder_name).count, 'Anonymous buyer')
                       .sort_by { |name, count| [-count, name] }
                       .first(5)
    @seller_activity = normalize_count_hash(filtered_items.group(:seller_name).count, 'Unknown seller')
                        .sort_by { |name, count| [-count, name] }
                        .first(5)

    @search_behavior_chart = {
      labels: @popular_searches.map(&:first),
      values: @popular_searches.map(&:last)
    }

    if params['export'] == 'csv'
      content_type 'text/csv'
      attachment 'analytics-dashboard.csv'

      return CSV.generate do |csv|
        csv << ['Section', 'Metric', 'Value']
        csv << ['Overview', 'Total items', @total_items]
        csv << ['Overview', 'Available items', @status_overview['Available']]
        csv << ['Overview', 'Reserved items', @status_overview['Reserved']]
        csv << ['Overview', 'Sold items', @status_overview['Sold']]
        csv << ['Overview', 'Total users', @total_users]
        csv << ['Overview', 'New items today', @new_items_today]
        csv << ['Overview', 'Transactions today', @transactions_today]

        @category_sales_chart[:labels].zip(@category_sales_chart[:values]).each do |label, value|
          csv << ['Category sales ranking', label, value]
        end

        @community_activity.each do |entry|
          csv << ['Community activity', entry[:name], entry[:score]]
        end

        @popular_searches.each do |keyword, count|
          csv << ['Popular search keywords', keyword, count]
        end

        @buyer_activity.each do |name, count|
          csv << ['Buyer activity', name, count]
        end

        @seller_activity.each do |name, count|
          csv << ['Seller activity', name, count]
        end
      end
    end

    erb :'analytics/index'
  end

  post '/items' do
    item_params = params.fetch('item', {})
    status = normalize_label(item_params['status'], 'available').downcase
    status = 'available' unless %w[available reserved sold].include?(status)
    available = status == 'available'

    item = Item.new(
      name: item_params['name'],
      description: item_params['description'],
      price: item_params['price'],
      category: item_params['category'],
      available: available,
      status: status,
      community: normalize_label(item_params['community'], 'General'),
      seller_name: normalize_label(item_params['seller_name'], 'Unknown seller')
    )

    if item.save
      redirect '/items?notice=Item+created+successfully'
    else
      @items = Item.order(created_at: :desc)
      @error_messages = item.errors.full_messages
      erb :'items/index'
    end
  end

  get '/items/search' do
    query = params['query'].to_s.strip
    community = params['community'].to_s.strip

    @items = Item.search_by_fulltext(query)
    @items = @items.where(community: community) unless community.empty?
    @items = @items.order(created_at: :desc)

    SearchLog.create(keyword: query, community: community.empty? ? 'All Communities' : community) unless query.empty?

    erb :'items/index'
  end

  get '/items/:id' do
    @item = Item.find(params['id'])
    @bids = @item.bids.order(amount: :desc, created_at: :asc)
    @highest_bid = @bids.first
    erb :'items/show'
  end

  post '/items/:id/bids' do
    @item = Item.find(params['id'])
    bid_params = params.fetch('bid', {})

    bid = @item.bids.build(
      amount: bid_params['amount'],
      bidder_name: bid_params['bidder_name']
    )

    current_highest = @item.bids.maximum(:amount).to_f
    if bid.amount.to_f <= current_highest
      bid.errors.add(:amount, 'must be greater than current highest bid')
    end

    if bid.errors.empty? && bid.save
      redirect "/items/#{@item.id}?notice=Bid+placed+successfully"
    else
      @bids = @item.bids.order(amount: :desc, created_at: :asc)
      @highest_bid = @bids.first
      @bid_errors = bid.errors.full_messages
      erb :'items/show'
    end
  end
end