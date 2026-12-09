# typed: false
# frozen_string_literal: true

# Loaded by unordered.rb once ActiveRecord is: not typed, as it calls
# ActiveRecord::Relation's own methods, which the drivers have no RBI for.

# FlakegateRelationOrder orders an ActiveRecord query with no ORDER BY at
# random, while Flakegate::Driver::Unordered is on. Queries whose SQL would
# not allow it (DISTINCT, GROUP BY, HAVING, a FROM subquery) are left alone:
# a failed statement would abort the test's transaction.
module FlakegateRelationOrder
  private

  def exec_queries(&block)
    return super unless Flakegate::Driver::Unordered.on? && flakegate_shufflable?

    random = klass.connection.adapter_name.to_s.match?(/mysql|trilogy/i) ? "RAND()" : "RANDOM()"
    spawn.order(Object.const_get(:Arel).sql(random)).send(:exec_queries, &block)
  end

  def flakegate_shufflable?
    order_values.empty? && !distinct_value && group_values.empty? && having_clause.empty? && from_clause.empty?
  rescue StandardError
    false
  end
end

# FlakegateFindByOrder sends find_by and find_by! through a relation while
# Flakegate::Driver::Unordered is on: ActiveRecord answers them from a cached
# statement, which FlakegateRelationOrder does not see.
module FlakegateFindByOrder
  def find_by(*args)
    return super unless Flakegate::Driver::Unordered.on?

    where(*args).take
  end

  def find_by!(*args)
    return super unless Flakegate::Driver::Unordered.on?

    where(*args).take!
  end

  %i[find_by find_by!].each { |m| ruby2_keywords(m) } if respond_to?(:ruby2_keywords, true)
end
