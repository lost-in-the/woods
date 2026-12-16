# frozen_string_literal: true

module Woods
  module Extractors
    # Thread-safe per-run cache of successful schema reads (intended for
    # `:indexes` and `:foreign_keys`, though kind keys are not enforced).
    #
    # Entries are keyed first by connection pool object identity
    # (`Hash#compare_by_identity`) and then by exact table-name key: a
    # configuration name can identify multiple pools, and a model's current
    # role and shard determine which pool it reads. Different tables read
    # concurrently; reads on the same {Table} are serialized by its mutex.
    #
    # Cached values (typically arrays of index or foreign-key definitions) are
    # shared directly across callers and must not be mutated by consumers.
    class SchemaReads
      # Per-table synchronized cache of successful schema reads for one
      # `(pool, table_name)` slot.
      #
      # Intended keys are `:indexes` and `:foreign_keys`, though any Hash key
      # is accepted without validation. Concurrent {#fetch} and {#snapshot}
      # calls on the same table are serialized by an internal `Mutex`, while
      # separate {Table} instances read independently.
      #
      # Returned values are the shared cached objects themselves; consumers
      # must not mutate returned arrays or their elements.
      class Table
        # Create an empty synchronized table read cache.
        def initialize
          @values = {}
          @lock = Mutex.new
        end

        # Return a shallow copy of the cached values recorded for this table.
        #
        # Synchronized with {#fetch}. Because only the outer Hash is duplicated,
        # the cached arrays and objects inside remain shared; consumers must not
        # mutate returned values.
        #
        # @return [Hash{Object => Object}] shallow copy mapping cached kind keys
        #   (intended: `:indexes`, `:foreign_keys`) to their shared non-nil
        #   values
        def snapshot
          @lock.synchronize { @values.dup }
        end

        # Return the cached schema read for `kind`, or yield once to compute it.
        #
        # Callers must check out their database connection before calling
        # {#fetch}. Acquiring the per-table lock after checkout prevents
        # pool-exhaustion deadlock when the pool has only one connection,
        # letting the connection holder complete the read while other threads
        # wait on the mutex.
        #
        # Non-nil results (including empty arrays) are stored and returned as
        # the same shared object to subsequent callers; consumers must not
        # mutate returned arrays or objects. If the block returns `nil` or
        # raises, no entry is stored and `nil` is returned or the exception
        # propagates without automatic retry, allowing a later call to retry.
        #
        # @param kind [Symbol, Object] schema read kind (intended: `:indexes` or
        #   `:foreign_keys`; not enforced)
        # @yield compute the schema read value on a cache miss while holding the
        #   per-table lock
        # @yieldreturn [Object, nil] value to cache if non-nil
        # @return [Object, nil] the cached shared value, or the block's result
        #   (including `nil` when not cached)
        def fetch(kind)
          @lock.synchronize do
            return @values[kind] if @values.key?(kind)

            value = yield
            @values[kind] = value unless value.nil?
            value
          end
        end
      end

      # Create an empty per-run schema read cache keyed by pool object identity.
      def initialize
        @pools = {}.compare_by_identity
        @lock = Mutex.new
      end

      # Return the synchronized {Table} cache for `pool` and `name`, creating it
      # on first access.
      #
      # Thread-safe: table-slot lookup and creation are serialized by an
      # internal `Mutex`. Pools are keyed by object identity
      # (`compare_by_identity`), so distinct pool instances never share entries
      # even when they share a configuration name. Table names are keyed by
      # exact Hash equality (`name` is not normalized or coerced).
      #
      # @param pool [Object] connection pool instance (keyed by object identity)
      # @param name [String, Object] exact table-name key
      # @return [Table] the shared {Table} cache for `(pool, name)`
      def for_table(pool, name)
        @lock.synchronize do
          tables = (@pools[pool] ||= {})
          tables[name] ||= Table.new
        end
      end
    end
  end
end
