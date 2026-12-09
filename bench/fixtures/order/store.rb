# frozen_string_literal: true

# BenchStore is app state the order cases share.
module BenchStore
  @items = []
  @discount = 1.0
  class << self
    attr_reader :items
    attr_accessor :discount
  end
end
