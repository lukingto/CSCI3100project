class SearchLog < ApplicationRecord
  validates :keyword, presence: true
end
