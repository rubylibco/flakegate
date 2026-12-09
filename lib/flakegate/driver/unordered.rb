# typed: true
# frozen_string_literal: true

module Flakegate
  module Driver
    # Unordered shuffles results whose order nothing promises, as NonDex does
    # for Java's unordered collections (Gyori et al., FSE 2016): rows from a
    # SQL query with no ORDER BY, which Postgres returns in whatever order its
    # plan gives, and Dir.children, Dir.entries and Dir.each_child, which list
    # files in the file system's order. A test that assumes their order passes
    # where that order happens to hold, as on a developer's machine, and fails
    # elsewhere; shuffled, it fails now.
    module Unordered
      class << self
        def on?
          @on == true
        end

        def enable(seed)
          @rng = Random.new(seed ^ 0x5EED)
          install
          @on = true
        end

        def disable
          @on = false
        end

        def shuffle(list)
          on? && list.is_a?(Array) ? list.shuffle(random: @rng) : list
        end

        private

        def install
          unless @dir
            Dir.singleton_class.prepend(DirOrder)
            Dir.prepend(DirInstanceOrder)
            @dir = true
          end
          # ActiveRecord may load after the driver: install once it is there.
          return if @active_record || !Object.const_defined?(:ActiveRecord)

          ar = Object.const_get(:ActiveRecord)
          return unless ar.const_defined?(:Relation)

          require_relative "unordered_active_record"
          ar.const_get(:Relation).prepend(Object.const_get(:FlakegateRelationOrder))
          ar.const_get(:Base).singleton_class.prepend(Object.const_get(:FlakegateFindByOrder)) if ar.const_defined?(:Base)
          @active_record = true
        end
      end

      # DirOrder shuffles Dir's class methods that list a directory. They
      # pass their arguments on as given, keywords (encoding:) included:
      # ruby2_keywords keeps them keywords from Ruby 2.7 on, as 2.6 does anyway.
      module DirOrder
        def children(*args)
          Unordered.shuffle(super)
        end

        def entries(*args)
          Unordered.shuffle(super)
        end

        def each_child(*args, &block)
          return super unless Unordered.on? && block

          names = []
          super { |name| names << name } # the same arguments, collected
          Unordered.shuffle(names).each(&block)
          nil
        end

        %i[children entries each_child].each { |m| ruby2_keywords(m) } if respond_to?(:ruby2_keywords, true)
      end

      # DirInstanceOrder shuffles Dir#children and Dir#each_child.
      module DirInstanceOrder
        def children
          Unordered.shuffle(super)
        end

        def each_child(&block)
          return super unless Unordered.on? && block

          children.each(&block)
          self
        end
      end
    end
  end
end
