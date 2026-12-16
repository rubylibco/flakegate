# frozen_string_literal: true

# StateFramework stands in for a framework that keeps its own instance
# variables on the app's classes and sets them as it warms up, as
# ActiveRecord loads each model's schema on first use.
module StateFramework
  def self.cold(klass)
    klass.instance_variable_set(:@schema_loaded, false)
  end

  def self.warm(klass)
    klass.instance_variable_set(:@schema_loaded, true)
  end
end
