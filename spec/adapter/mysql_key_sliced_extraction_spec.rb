# frozen_string_literal: true

require "spec_helper"
require "stringio"

module Exwiw
  # trilogy reads a whole result set into Ruby, so MysqlAdapter extracts a table
  # in slices of its primary key there. The rows must be the ones the single
  # streamed query returns through mysql2.
  RSpec.describe "extracting MySQL rows in primary key slices" do
    let(:connection_config) do
      ConnectionConfig.new(
        adapter: "mysql", database_name: "exwiw_test",
        host: "127.0.0.1", port: 3306, user: "root", password: "rootpassword",
      )
    end
    let(:log) { StringIO.new }
    let(:database) { Adapter::MysqlClient.new(connection_config, driver: :mysql2) }

    before { stub_const("Exwiw::Adapter::MysqlAdapter::KeySlicedResult::SLICE_SIZE", 3) }

    after { database.query("DROP TABLE IF EXISTS sliced_tags, sliced_posts") }

    def adapter_for(driver)
      client = Adapter::MysqlClient.new(connection_config, driver: driver)
      Adapter::MysqlAdapter.new(connection_config, ::Logger.new(log)).tap do |adapter|
        allow(adapter).to receive(:connection).and_return(client)
      end
    end

    def select(table, columns, primary_key: "id")
      QueryAst::Select.new.tap do |ast|
        ast.from(table)
        ast.select(columns.map { |name| TableColumn.from_symbol_keys(name: name) })
        ast.primary_key = primary_key
        yield ast if block_given?
      end
    end

    def rows_by_driver(ast)
      %i[mysql2 trilogy].map { |driver| adapter_for(driver).execute(ast).to_a }
    end

    def create_posts(definition, keys)
      database.query("CREATE TABLE sliced_posts (id #{definition}, title VARCHAR(32))")
      values = keys.each_with_index.map { |key, i| "(#{key}, 'post #{i}')" }
      database.query("INSERT INTO sliced_posts VALUES #{values.join(', ')}")
    end

    it "returns every row once, a slice per query, by the stored key even when that column is masked" do
      create_posts("VARCHAR(32) PRIMARY KEY", (1..10).map { |i| "'it''s \\\\ #{i} お'" })
      ast = select("sliced_posts", [])
      ast.select([TableColumn.from_symbol_keys(name: "id", replace_with: "masked"), TableColumn.from_symbol_keys(name: "title")])
      adapter = adapter_for(:trilogy)
      client = adapter.send(:connection)
      allow(client).to receive(:stream_rows).and_call_original
      expect(client).to receive(:stream_rows).with(/ WHERE /).exactly(4).times.and_call_original

      rows = adapter.execute(ast).to_a

      expect(rows).to match_array((0..9).map { |i| ["masked", "post #{i}"] })
    end

    it "keeps the rows a join repeats" do
      create_posts("INT PRIMARY KEY", 1..10)
      database.query("CREATE TABLE sliced_tags (id INT PRIMARY KEY, post_id INT)")
      database.query("INSERT INTO sliced_tags VALUES (1, 1), (2, 1), (3, 2), (4, 5), (5, 5), (6, 9), (7, 10)")
      ast = select("sliced_posts", %w[id title]) do |query|
        query.join(QueryAst::JoinClause.new(
          base_table_name: "sliced_posts", foreign_key: "id",
          join_table_name: "sliced_tags", primary_key: "post_id",
        ))
      end

      streamed, sliced = rows_by_driver(ast)

      expect(sliced.map(&:first)).to match_array(%w[1 1 2 5 5 9 10])
      expect(sliced).to match_array(streamed)
    end

    it "warns about rows deleted after their keys were read" do
      create_posts("INT PRIMARY KEY", 1..5)
      rows = []

      adapter_for(:trilogy).execute(select("sliced_posts", %w[id])).each do |row|
        database.query("DELETE FROM sliced_posts WHERE id = 5") if rows.empty?
        rows << row.first
      end

      expect(rows).to eq(%w[1 2 3 4])
      expect(log.string).to include("sliced_posts: 1 row(s) were deleted or left the scope")
    end

    {
      "is binary" => ["BINARY(2) PRIMARY KEY", %w[X'FF01' X'FF02' X'FF03' X'FF04'], { raw_sql: "HEX(sliced_posts.id)" }],
      "is not the table's primary key" => ["VARCHAR(8) COLLATE utf8mb4_0900_ai_ci", %w['a' 'b' 'c' 'A' NULL], {}],
      "is masked with a window function" => ["INT PRIMARY KEY", 1..4, { raw_sql: "ROW_NUMBER() OVER (ORDER BY sliced_posts.id)" }],
    }.each do |label, (definition, keys, mask)|
      it "reads the table with one query when the key #{label}" do
        create_posts(definition, keys)
        ast = select("sliced_posts", [])
        ast.select([TableColumn.from_symbol_keys(name: "id", **mask), TableColumn.from_symbol_keys(name: "title")])

        streamed, buffered = rows_by_driver(ast)

        expect(buffered).to match_array(streamed)
      end
    end
  end
end
