# frozen_string_literal: true

module Ruact
  module ServerFunctions
    # Issue #149 — what a live validation builds and validates, run so that
    # nothing it writes stays.
    module LiveValidationRollback
      # Runs the block inside a transaction on the base pool and on every other
      # pool of the current role, connected yet or not, each rolled back
      # however the block ends: the first validation of a process, before any
      # query reached a second database, is covered too. Neither the
      # connection nor the transaction touches a database the block does not
      # query (Active Record connects and begins lazily), so a database that
      # is down and not used by the validation does not fail it.
      # `requires_new` makes it a savepoint inside a transaction the app
      # already opened (an `around_action`), which a plain nested transaction
      # would not roll back. Without Active Record, or with no pool, as is.
      #
      # @return what the block returns
      def self.call(&work)
        pools.reverse.reduce(work) do |inner, pool|
          -> { rolled_back_on(pool, &inner) }
        end.call
      end

      def self.rolled_back_on(pool)
        result = nil
        pool.with_connection do |connection|
          connection.transaction(requires_new: true) do
            result = yield
            raise ::ActiveRecord::Rollback
          end
        end
        result
      end

      def self.pools
        return [] unless defined?(::ActiveRecord::Base)

        base = begin
          ::ActiveRecord::Base.connection_pool
        rescue ::ActiveRecord::ConnectionNotEstablished
          nil
        end
        others = ::ActiveRecord::Base.connection_handler.connection_pool_list(::ActiveRecord::Base.current_role)
        [base, *others].compact.uniq
      end
      private_class_method :rolled_back_on, :pools
    end
  end
end
