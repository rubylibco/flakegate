# frozen_string_literal: true

# OrderCache is shared state the order fixtures' tests leave behind or depend on.
OrderCache = {} unless defined?(OrderCache) # rubocop:disable Style/MutableConstant
