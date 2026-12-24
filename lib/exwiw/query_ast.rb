# frozen_string_literal: true

module Exwiw
  module QueryAst
    # Whether `query` (a Select) reads `table_name` anywhere — as its FROM, as a
    # join, or inside a nested scope subquery. Used to detect the two shapes a
    # self-referencing scope subquery creates: a polymorphic arm whose target is
    # scoped through the very table the arms belong to (QueryAstBuilder), and a
    # DELETE whose subquery reads the table being deleted from, which MySQL
    # rejects outright (MysqlAdapter).
    def self.reads_table?(query, table_name)
      return true if query.from_table_name == table_name
      return true if query.join_clauses.any? { |j| j.join_table_name == table_name || j.base_table_name == table_name }

      query.where_clauses.any? do |where_clause|
        next false unless where_clause.is_a?(WhereClause)

        case where_clause.value
        when SelectSubquery
          reads_table?(where_clause.value.query, table_name)
        when UnionSubquery
          where_clause.value.queries.any? { |q| reads_table?(q, table_name) }
        when RecursiveAncestorSubquery
          where_clause.value.table_name == table_name || reads_table?(where_clause.value.base, table_name)
        else
          false
        end
      end
    end

    # The ID spaces whose values `query` filters by, anywhere in it.
    def self.id_spaces(query)
      where_clauses = query.where_clauses +
        query.join_clauses.flat_map { |j| j.where_clauses + j.base_where_clauses }

      where_clauses.flat_map do |where_clause|
        next [] unless where_clause.is_a?(WhereClause)

        own = where_clause.is_a?(ScopeWhereClause) ? [where_clause.id_space] : []
        nested =
          case where_clause.value
          when SelectSubquery then id_spaces(where_clause.value.query)
          when UnionSubquery then where_clause.value.queries.flat_map { |q| id_spaces(q) }
          when RecursiveAncestorSubquery then id_spaces(where_clause.value.base)
          else []
          end
        own + nested
      end.uniq
    end

    class JoinClause
      # `where_clauses` is compiled against this join's join_table_name (the
      # joined-to table). `base_where_clauses`, on the other hand, is compiled
      # against base_table_name (the joined-from table). The latter is used for
      # the case where the source table polymorphically belongs_to the joined-to
      # table and the type column (foreign_type) lives on the source table.
      attr_reader :base_table_name, :foreign_key, :join_table_name, :primary_key, :where_clauses, :base_where_clauses

      def initialize(base_table_name:, foreign_key:, join_table_name:, primary_key:, where_clauses: [], base_where_clauses: [])
        @base_table_name = base_table_name
        @foreign_key = foreign_key
        @join_table_name = join_table_name
        @primary_key = primary_key
        @where_clauses = where_clauses
        @base_where_clauses = base_where_clauses
      end

      def to_h
        hash = {
          base_table_name: base_table_name,
          foreign_key: foreign_key,
          join_table_name: join_table_name,
          primary_key: primary_key,
        }
        if where_clauses.size.positive?
          hash[:where_clauses] = where_clauses.map { |wc| wc.is_a?(String) ? wc : wc.to_h }
        end
        if base_where_clauses.size.positive?
          hash[:base_where_clauses] = base_where_clauses.map { |wc| wc.is_a?(String) ? wc : wc.to_h }
        end
        hash
      end
    end

    WhereClause = Struct.new(:column_name, :operator, :value, keyword_init: true) do
      def to_h
        {
          column_name: column_name,
          operator: operator,
          value: SUBQUERY_VALUE_TYPES.any? { |type| value.is_a?(type) } ? value.to_h : value,
        }
      end
    end

    # A scope-column filter. It compiles like any WhereClause; `id_space` records
    # which ID space its values come from, so a query mixing spaces can be found.
    ScopeWhereClause = Class.new(WhereClause) do
      attr_accessor :id_space
    end

    # Resolves a set of values on `where_column` to the rows' `select_column`
    # via a nested SELECT. Used as the `value` of a WhereClause whose operator
    # is `:in_subquery`, so a non primary-key `ids_field` can filter related
    # tables through the target table's primary key:
    #
    #   <table>.<fk> IN (SELECT <table_name>.<select_column>
    #                    FROM <table_name>
    #                    WHERE <table_name>.<where_column> IN (<where_values>))
    Subquery = Struct.new(:table_name, :select_column, :where_column, :where_values, keyword_init: true) do
      def to_h
        {
          table_name: table_name,
          select_column: select_column,
          where_column: where_column,
          where_values: where_values,
        }
      end
    end

    # A subquery whose body is a full `Select`, projected down to a single
    # column. Unlike the flat `Subquery` above (one column = one IN-list), this
    # carries the referencing table's complete extraction query — joins,
    # multiple where conditions, polymorphic type filters and all. Used by the
    # reverse / "referenced_by" extraction so a parent table with no belongs_to
    # path to the dump target (e.g. active_storage_blobs) is constrained to only
    # the rows referenced by an extractable child table:
    #
    #   <parent>.<pk> IN (SELECT <child>.<fk> FROM <child> WHERE <child filters>)
    #
    # `query` is the child's `Select` already projected to the foreign-key
    # column that points at the parent.
    SelectSubquery = Struct.new(:query, keyword_init: true) do
      def to_h
        { query: query.to_h }
      end
    end

    # A subquery that UNIONs several single-column `Select`s into one id set.
    # Used by *multi-referencer* reverse / "referenced_by" extraction
    # (TableConfig#reverse_scope): a parent table referenced by many scoped
    # tables is constrained to the union of every referencer's projected foreign
    # key, rather than falling back to dumping every row:
    #
    #   <parent>.<pk> IN (
    #     SELECT <ref1>.<col1> FROM <ref1> WHERE <ref1 scope> AND <col1> IS NOT NULL
    #     UNION SELECT <ref2>.<col2> FROM <ref2> WHERE <ref2 scope> AND <col2> IS NOT NULL
    #   )
    #
    # Each `queries` element is a `Select` already projected to the foreign-key
    # column that points at the parent (with a NULL-excluding filter).
    UnionSubquery = Struct.new(:queries, keyword_init: true) do
      def to_h
        { union: queries.map(&:to_h) }
      end
    end

    # The primary keys of the rows `base` keeps plus every ancestor reachable
    # through the table's own self-referencing foreign keys (`links`), so a tree
    # table never keeps a row whose parent was left out:
    #
    #   WITH RECURSIVE exwiw_ancestors (<pk>, <fk>...) AS (
    #     <base projected to pk and every link's fk>
    #     UNION
    #     SELECT <table>.<pk>, <table>.<fk>... FROM <table>
    #       JOIN exwiw_ancestors ON <table>.<ref> = exwiw_ancestors.<fk> OR ...
    #   ) SELECT <pk> FROM exwiw_ancestors
    #
    # UNION (not UNION ALL) stops the walk on cyclic data.
    RecursiveAncestorSubquery = Struct.new(:base, :table_name, :primary_key, :links, keyword_init: true) do
      def to_h
        {
          ancestors_of: base.to_h,
          table_name: table_name,
          primary_key: primary_key,
          links: links.map(&:to_h),
        }
      end
    end

    # One self-referencing foreign key of a RecursiveAncestorSubquery.
    # `references` is the column the foreign key points at (the primary key
    # unless the belongs_to says otherwise).
    AncestorLink = Struct.new(:foreign_key, :references, keyword_init: true)

    SUBQUERY_VALUE_TYPES = [Subquery, SelectSubquery, UnionSubquery, RecursiveAncestorSubquery].freeze

    module ColumnValue
      Base = Struct.new(:name, :value, keyword_init: true)
      Plain = Class.new(Base)
      ReplaceWith = Class.new(Base)
      RawSql = Class.new(Base)
    end

    class Select
      attr_reader :from_table_name, :columns, :where_clauses, :join_clauses, :select_all

      # The column identifying a row of from_table_name, or nil when the query does not carry one.
      attr_accessor :primary_key

      def initialize
        @from_table_name = nil
        @columns = []
        @where_clauses = []
        @join_clauses = []
        @select_all = false
      end

      def from(table)
        @from_table_name = table
      end

      def select(columns)
        @columns = map_column_value(columns)
      end

      def select_all!
        @select_all = true
      end

      def where(where_clause)
        @where_clauses << where_clause
      end

      def join(join_clause)
        @join_clauses << join_clause
      end

      def to_h
        {
          from: from_table_name,
          columns: select_all ? "*" : columns.map { |c| { name: c.name, value: c.value } },
          joins: join_clauses.map(&:to_h),
          where: where_clauses.map { |w| w.is_a?(String) ? w : w.to_h },
        }
      end

      private def map_column_value(columns)
        columns.map do |c|
          if c.unset
            QueryAst::ColumnValue::RawSql.new(name: c.name, value: "NULL")
          elsif c.raw_sql
            QueryAst::ColumnValue::RawSql.new(name: c.name, value: c.raw_sql)
          elsif !c.replace_with.nil?
            QueryAst::ColumnValue::ReplaceWith.new(name: c.name, value: c.replace_with)
          else
            QueryAst::ColumnValue::Plain.new(name: c.name, value: c.name)
          end
        end
      end
    end
  end
end
