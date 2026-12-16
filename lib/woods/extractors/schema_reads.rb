# frozen_string_literal: true

module Woods
  module Extractors
    # Successful index and foreign-key reads shared within an extraction run.
    # Key by the actual pool: a configuration name can identify multiple pools,
    # and a model's current role and shard determine which pool it reads.
    class SchemaReads
      class Table
        def initialize
          @values = {}
          @lock = Mutex.new
        end

        def snapshot
          @lock.synchronize { @values.dup }
        end

        # The caller already holds a connection. Taking the lock after checkout
        # lets a caller that holds the pool's only connection complete the read.
        # Failed reads leave no entry, so the next consumer can try again.
        def fetch(kind)
          @lock.synchronize do
            return @values[kind] if @values.key?(kind)

            value = yield
            @values[kind] = value unless value.nil?
            value
          end
        end
      end

      def initialize
        @pools = {}.compare_by_identity
        @lock = Mutex.new
      end

      def for_table(pool, name)
        @lock.synchronize do
          tables = (@pools[pool] ||= {})
          tables[name] ||= Table.new
        end
      end
    end
  end
end
