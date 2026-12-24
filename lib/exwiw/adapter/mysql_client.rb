# frozen_string_literal: true

module Exwiw
  module Adapter
    # Thin wrapper over the MySQL driver so MysqlAdapter does not care whether the
    # host app ships the `mysql2` gem or the `trilogy` gem. exwiw only runs simple
    # SELECT / EXPLAIN queries, so both drivers are normalized to the same shape:
    # rows as arrays of String|nil plus the column names.
    #
    # Both drivers run with casting off, so every value is the text the server sent
    # and is quoted uniformly downstream (see MysqlAdapter#escape_value). Ruby types
    # cannot represent every MySQL value: a zero date, or a TIME that is negative or
    # above 24 hours, would not survive the round trip.
    class MysqlClient
      # Immutable value object: a query's column names and its rows.
      Result = Data.define(:fields, :rows)

      DRIVERS = [:mysql2, :trilogy].freeze

      SSL_MODES = %w[disabled preferred required verify_ca verify_identity].freeze

      TRILOGY_SSL_MODE_CONSTANTS = {
        "disabled" => :SSL_DISABLED,
        "preferred" => :SSL_PREFERRED_NOVERIFY,
        "required" => :SSL_REQUIRED_NOVERIFY,
        "verify_ca" => :SSL_VERIFY_CA,
        "verify_identity" => :SSL_VERIFY_IDENTITY,
      }.freeze

      # Pick the available driver, preferring mysql2 (exwiw's historical default).
      # require returns false when already loaded, so this is safe to call repeatedly.
      #
      # Set EXWIW_MYSQL_DRIVER=trilogy to force the pure-Ruby trilogy driver. This
      # is useful when the mysql2 gem is linked against a libmysqlclient that can
      # no longer load the server's auth plugin (e.g. MySQL 9.x client dropped the
      # `mysql_native_password` plugin .so, raising "Authentication plugin
      # 'mysql_native_password' cannot be loaded" on connect).
      def self.detect_driver
        forced = ENV['EXWIW_MYSQL_DRIVER']
        if forced && !forced.empty?
          sym = forced.to_sym
          unless DRIVERS.include?(sym)
            raise ArgumentError,
                  "EXWIW_MYSQL_DRIVER must be one of #{DRIVERS.join(', ')}, got #{forced.inspect}."
          end
          return sym
        end

        require 'mysql2'
        :mysql2
      rescue LoadError
        begin
          require 'trilogy'
          :trilogy
        rescue LoadError
          raise LoadError,
                "exwiw needs the 'mysql2' or 'trilogy' gem to connect to MySQL. " \
                "Add `gem \"mysql2\"` (or `gem \"trilogy\"`) to your Gemfile."
        end
      end

      # Re-tag a value string as UTF-8 when it comes back as ASCII-8BIT (BINARY).
      # Both drivers tag values from binary-collation / VARBINARY / BLOB columns
      # as ASCII-8BIT even when the bytes are really UTF-8 text. When exwiw runs
      # inside a host process whose Encoding.default_internal is UTF-8 (e.g. a
      # Rails app, or RUBYOPT=-EUTF-8), IO#write enables conversion, so writing
      # such a binary string carrying multi-byte bytes (e.g. Japanese "\xE4...")
      # to the INSERT file raises "\xE4 from ASCII-8BIT to UTF-8"
      # (Encoding::UndefinedConversionError). Re-tagging makes that write a
      # UTF-8 -> UTF-8 no-op; only the tag changes, the bytes pass through.
      def self.normalize_encoding(str)
        return str if str.nil? || str.encoding != Encoding::ASCII_8BIT

        str.dup.force_encoding(Encoding::UTF_8)
      end

      attr_reader :driver

      # `driver:` is mainly a test seam to force a specific driver; in normal use
      # it is auto-detected. `raw:` wraps a client the caller already holds, and its class decides the driver.
      def initialize(connection_config, driver: nil, raw: nil)
        @connection_config = connection_config
        @driver = (driver || (raw && driver_of(raw)) || self.class.detect_driver).to_sym
        ensure_driver_loaded!
        @raw = raw
      end

      # @param sql [String]
      # @return [Result] fields (Array<String>) and rows (Array<Array<String|nil>>)
      def query(sql)
        case @driver
        when :mysql2
          res = raw.query(sql, cast: false, as: :array)
          # mysql2 returns nil for a statement with no result set (SET, DDL, ...).
          return Result.new([], []) if res.nil?

          # mysql2 frees the MYSQL_RES once every row is fetched; #fields after that is a use-after-free.
          fields = res.fields
          rows = res.to_a.map { |row| row.map { |value| self.class.normalize_encoding(value) } }
          Result.new(fields, rows)
        when :trilogy
          res = raw.query_with_flags(sql, Trilogy::QUERY_FLAGS_NONE)
          rows = res.rows.map { |row| row.map { |value| self.class.normalize_encoding(value) } }
          Result.new(res.fields, rows)
        else
          raise "Unsupported MySQL driver: #{@driver.inspect}"
        end
      end

      # Stream a query's rows one at a time, yielding each as an
      # Array<String|nil> (the same row shape as #query) instead of buffering
      # the whole result set. This keeps a large dump's dominant memory cost — a
      # Ruby array as big as the table — from materializing.
      #
      # mysql2 streams server-side (`stream: true` + `cache_rows: false`).
      # Its contract: a streamed result MUST be fully consumed before the next
      # query on this connection, or the driver raises "Commands out of sync".
      # The Runner consumes every row (it writes them all), but if the consumer
      # block raises mid-stream we drain the remaining rows so the same
      # connection is still usable for the next table's query.
      #
      # trilogy reads the whole result set before returning, so it buffers here.
      # MysqlAdapter keeps each of its results small instead; see KeySlicedResult.
      #
      # @param sql [String]
      # @yieldparam row [Array<String|nil>]
      def stream_rows(sql)
        return enum_for(:stream_rows, sql) unless block_given?

        case @driver
        when :mysql2
          res = raw.query(sql, cast: false, as: :array, stream: true, cache_rows: false)
          begin
            res.each { |row| yield row.map { |value| self.class.normalize_encoding(value) } }
          rescue StandardError
            begin
              res.each { |_row| } # drain the remainder so the connection stays usable
            rescue StandardError
              nil
            end
            raise
          end
        when :trilogy
          raw.query_with_flags(sql, Trilogy::QUERY_FLAGS_NONE).rows.each { |row| yield row.map { |value| self.class.normalize_encoding(value) } }
        else
          raise "Unsupported MySQL driver: #{@driver.inspect}"
        end
        self
      end

      private def driver_of(raw)
        if defined?(::Mysql2::Client) && raw.is_a?(::Mysql2::Client) then :mysql2
        elsif defined?(::Trilogy) && raw.is_a?(::Trilogy) then :trilogy
        else raise ArgumentError, "Unsupported MySQL client: #{raw.class}"
        end
      end

      private def ensure_driver_loaded!
        case @driver
        when :mysql2 then require 'mysql2'
        when :trilogy then require 'trilogy'
        else raise "Unsupported MySQL driver: #{@driver.inspect}"
        end
      end

      private def raw
        @raw ||= build_raw
      end

      private def build_raw
        options = {
          host: @connection_config.host,
          port: @connection_config.port&.to_i,
          username: @connection_config.user,
          password: @connection_config.password,
          database: @connection_config.database_name,
        }.compact

        case @driver
        when :mysql2 then Mysql2::Client.new(options.merge(mysql2_ssl_options))
        when :trilogy then Trilogy.new(options.merge(trilogy_ssl_options))
        end
      end

      private def mysql2_ssl_options
        { ssl_mode: mysql2_ssl_mode, sslca: @connection_config.ssl_ca }.compact
      end

      # mysql2 linked against MariaDB Connector/C defines unsupported modes as 0 and
      # ignores them with a warning, so fall back to the nearest mode it supports.
      private def mysql2_ssl_mode
        mode = @connection_config.ssl_mode
        return mode if mode.nil? || !Mysql2::Client.const_get("SSL_MODE_#{mode.upcase}").zero?

        "verify_identity" if mode == "verify_ca"
      end

      private def trilogy_ssl_options
        mode = @connection_config.ssl_mode
        {
          ssl_mode: mode && Trilogy.const_get(TRILOGY_SSL_MODE_CONSTANTS.fetch(mode)),
          ssl_ca: @connection_config.ssl_ca,
        }.compact
      end
    end
  end
end
