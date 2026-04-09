class Bid < ApplicationRecord
  belongs_to :item

  validates :bidder_name, presence: true
  validates :amount, numericality: { greater_than: 0 }
end
