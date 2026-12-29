# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Exwiw::QueryAstBuilder do
  describe '.run' do
    let(:dump_target) { Exwiw::DumpTarget.new(table_name: 'shops', ids: [1]) }
    let(:all_tables) do
      [
        users_table(:sqlite),
        shops_table(:sqlite),
        products_table(:sqlite),
        orders_table(:sqlite),
        order_items_table(:sqlite),
        transactions_table(:sqlite),
        system_announcements_table(:sqlite),
      ]
    end
    let(:table_by_name) do
      all_tables.each_with_object({}) do |table, hash|
        hash[table.name] = table
      end
    end
    let(:logger) { Logger.new(nil) }
    let(:built_query_ast) { described_class.run(table.name, table_by_name, dump_target, logger) }

    def compile_sqlite(ast)
      Exwiw::Adapter::SqliteAdapter.new(
        Exwiw::ConnectionConfig.new(
          adapter: 'sqlite', database_name: 'tmp/test.sqlite3',
          host: nil, port: nil, user: nil, password: nil
        ),
        logger,
      ).compile_ast(ast)
    end

    def simply_columns(columns)
      columns.map do |c|
        case c
        when Exwiw::QueryAst::ColumnValue::Plain
          { name: c.name }
        when Exwiw::QueryAst::ColumnValue::ReplaceWith
          { name: c.name, replace_with: c.value }
        when Exwiw::QueryAst::ColumnValue::RawSql
          { name: c.name, raw_sql: c.value }
        end
      end
    end

    context 'when the table is same as dump target table' do
      let(:table) { shops_table(:sqlite) }

      it 'builds correct query ast' do
        expect(built_query_ast.from_table_name).to eq('shops')
        expect(simply_columns(built_query_ast.columns)).to eq([
          { name: 'id' },
          { name: 'name' },
          { name: 'updated_at' },
          { name: 'created_at' },
        ])
        expect(built_query_ast.join_clauses).to eq([])
        expect(built_query_ast.where_clauses.map(&:to_h)).to eq([
          { column_name: 'id', operator: :eq, value: [1] },
        ])
      end
    end

    context 'when dump_target.ids_field overrides the target table filter column' do
      let(:dump_target) { Exwiw::DumpTarget.new(table_name: 'shops', ids: ['acme'], ids_field: 'name') }
      let(:table) { shops_table(:sqlite) }

      it 'filters the target table on ids_field instead of the primary key' do
        expect(built_query_ast.where_clauses.map(&:to_h)).to eq([
          { column_name: 'name', operator: :eq, value: ['acme'] },
        ])
      end

      context 'for a table with a foreign key to the dump target' do
        let(:table) { users_table(:sqlite) }

        it 'resolves the foreign key through the target via a subquery' do
          expect(built_query_ast.where_clauses.map(&:to_h)).to eq([
            {
              column_name: 'shop_id',
              operator: :in_subquery,
              value: {
                table_name: 'shops',
                select_column: 'id',
                where_column: 'name',
                where_values: ['acme'],
              },
            },
          ])
        end
      end
    end

    context 'when the table has foreign key to dump target table' do
      let(:table) { users_table(:sqlite) }

      it 'builds correct query ast' do
        expect(built_query_ast.from_table_name).to eq('users')
        expect(simply_columns(built_query_ast.columns)).to eq([
          { name: 'id' },
          { name: 'name', raw_sql: "('masked' || users.id)" },
          { name: 'email', replace_with: 'masked{id}@example.com' },
          { name: 'shop_id' },
          { name: 'updated_at' },
          { name: 'created_at' },
        ])
        expect(built_query_ast.join_clauses.map(&:to_h)).to eq([])
        expect(built_query_ast.where_clauses.map(&:to_h)).to eq([
          { column_name: 'shop_id', operator: :eq, value: [1] },
        ])
      end
    end

    context 'when the table is N:M relation to dump target table' do
      let(:table) { order_items_table(:sqlite) }

      it 'builds correct query ast' do
        expect(built_query_ast.from_table_name).to eq('order_items')
        expect(simply_columns(built_query_ast.columns)).to eq([
          { name: 'id' },
          { name: 'quantity' },
          { name: 'order_id' },
          { name: 'product_id' },
          { name: 'updated_at' },
          { name: 'created_at' },
        ])
        # Verify join clause includes both the foreign key condition and the filter from orders table
        join_clauses = built_query_ast.join_clauses.map(&:to_h)
        expect(join_clauses.size).to eq(1)
        expect(join_clauses[0][:base_table_name]).to eq('order_items')
        expect(join_clauses[0][:foreign_key]).to eq('order_id')
        expect(join_clauses[0][:join_table_name]).to eq('orders')
        expect(join_clauses[0][:primary_key]).to eq('id')
        # The where_clauses should contain both the shop_id condition and the filter string
        expect(join_clauses[0][:where_clauses].size).to eq(2)
        expect(join_clauses[0][:where_clauses][0]).to eq({ column_name: 'shop_id', operator: :eq, value: [1] })
        expect(join_clauses[0][:where_clauses][1]).to eq('orders.id > 2')
        expect(built_query_ast.where_clauses.map(&:to_h)).to eq([])
      end
    end

    context 'when the table is indirect relation with dump target table' do
      let(:table) { transactions_table(:sqlite) }

      it 'builds correct query ast' do
        expect(built_query_ast.from_table_name).to eq('transactions')
        expect(simply_columns(built_query_ast.columns)).to eq([
          { name: 'id' },
          { name: 'type' },
          { name: 'amount' },
          { name: 'order_id' },
          { name: 'updated_at' },
          { name: 'created_at' },
        ])
        # Verify join clause includes both the foreign key condition and the filter from orders table
        join_clauses = built_query_ast.join_clauses.map(&:to_h)
        expect(join_clauses.size).to eq(1)
        expect(join_clauses[0][:base_table_name]).to eq('transactions')
        expect(join_clauses[0][:foreign_key]).to eq('order_id')
        expect(join_clauses[0][:join_table_name]).to eq('orders')
        expect(join_clauses[0][:primary_key]).to eq('id')
        # The where_clauses should contain both the shop_id condition and the filter string
        expect(join_clauses[0][:where_clauses].size).to eq(2)
        expect(join_clauses[0][:where_clauses][0]).to eq({ column_name: 'shop_id', operator: :eq, value: [1] })
        expect(join_clauses[0][:where_clauses][1]).to eq('orders.id > 2')
        expect(built_query_ast.where_clauses.map(&:to_h)).to eq([])
      end
    end

    context 'when the table has a polymorphic belongs_to to the dump target table' do
      let(:dump_target) { Exwiw::DumpTarget.new(table_name: 'products', ids: [1]) }
      let(:reviews_table) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'reviews',
          primary_key: 'id',
          belongs_tos: [
            { table_name: 'users', foreign_key: 'user_id' },
            {
              table_name: 'products',
              foreign_key: 'reviewable_id',
              foreign_type: 'reviewable_type',
              type_value: 'Product',
            },
          ],
          columns: [
            { name: 'id' },
            { name: 'reviewable_type' },
            { name: 'reviewable_id' },
            { name: 'user_id' },
          ],
        )
      end
      let(:all_tables) do
        [
          reviews_table,
          users_table(:sqlite),
          shops_table(:sqlite),
          products_table(:sqlite),
        ]
      end
      let(:table) { reviews_table }

      it 'filters by both the foreign key and the polymorphic type column' do
        expect(built_query_ast.from_table_name).to eq('reviews')
        expect(built_query_ast.join_clauses).to eq([])
        expect(built_query_ast.where_clauses.map(&:to_h)).to eq([
          { column_name: 'reviewable_id', operator: :eq, value: [1] },
          { column_name: 'reviewable_type', operator: :eq, value: ['Product'] },
        ])
      end
    end

    context 'when the table has polymorphic belongs_tos to multiple targets' do
      # reviews が products と shops の両方へ polymorphic に belongs_to するケース
      # products dump の shop は product の親として抽出されるだけなので、
      # その shop へのレビューは混入させない
      # shops dump では products が shop に belongs_to するので、
      # 店舗の商品へのレビューも含める
      let(:reviews_table) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'reviews',
          primary_key: 'id',
          belongs_tos: [
            { table_name: 'users', foreign_key: 'user_id' },
            {
              table_name: 'products',
              foreign_key: 'reviewable_id',
              foreign_type: 'reviewable_type',
              type_value: 'Product',
            },
            {
              table_name: 'shops',
              foreign_key: 'reviewable_id',
              foreign_type: 'reviewable_type',
              type_value: 'Shop',
            },
          ],
          columns: [
            { name: 'id' },
            { name: 'reviewable_type' },
            { name: 'reviewable_id' },
            { name: 'user_id' },
          ],
        )
      end
      let(:all_tables) do
        [
          reviews_table,
          users_table(:sqlite),
          shops_table(:sqlite),
          products_table(:sqlite),
        ]
      end
      let(:table) { reviews_table }

      context 'when dumping the Product target' do
        let(:dump_target) { Exwiw::DumpTarget.new(table_name: 'products', ids: [1]) }

        it 'filters by the Product type only' do
          expect(built_query_ast.from_table_name).to eq('reviews')
          expect(built_query_ast.join_clauses).to eq([])
          expect(built_query_ast.where_clauses.map(&:to_h)).to eq([
            { column_name: 'reviewable_id', operator: :eq, value: [1] },
            { column_name: 'reviewable_type', operator: :eq, value: ['Product'] },
          ])
        end
      end

      context 'when dumping the Shop target' do
        let(:dump_target) { Exwiw::DumpTarget.new(table_name: 'shops', ids: [1]) }

        it "unions the shop's own reviews with the reviews of its products" do
          expect(compile_sqlite(built_query_ast)).to eq(
            'SELECT reviews.id, reviews.reviewable_type, reviews.reviewable_id, reviews.user_id FROM reviews ' \
              'JOIN (SELECT DISTINCT exwiw_scope_src_0.id AS exwiw_scope_id FROM (' \
              'SELECT reviews.id FROM reviews ' \
              "JOIN products ON reviews.reviewable_id = products.id AND products.shop_id = 1 AND reviews.reviewable_type = 'Product'" \
              ' UNION ' \
              "SELECT reviews.id FROM reviews WHERE reviews.reviewable_id = 1 AND reviews.reviewable_type = 'Shop'" \
              ') AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ON reviews.id = exwiw_scope_ids_0.exwiw_scope_id'
          )
        end
      end
    end

    context 'when polymorphic arms share the type column but not the foreign key' do
      let(:tags_table) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'tags',
          primary_key: 'id',
          belongs_tos: [
            { table_name: 'products', foreign_key: 'product_id', foreign_type: 'tagged_type', type_value: 'Product' },
            { table_name: 'shops', foreign_key: 'shop_id', foreign_type: 'tagged_type', type_value: 'Shop' },
          ],
          columns: [{ name: 'id' }, { name: 'tagged_type' }, { name: 'product_id' }, { name: 'shop_id' }],
        )
      end
      let(:all_tables) { [tags_table, shops_table(:sqlite), products_table(:sqlite)] }
      let(:table) { tags_table }

      it 'unions the arms, each joined on its own foreign key' do
        expect(compile_sqlite(built_query_ast)).to eq(
          'SELECT tags.id, tags.tagged_type, tags.product_id, tags.shop_id FROM tags ' \
            'JOIN (SELECT DISTINCT exwiw_scope_src_0.id AS exwiw_scope_id FROM (' \
            'SELECT tags.id FROM tags ' \
            "JOIN products ON tags.product_id = products.id AND products.shop_id = 1 AND tags.tagged_type = 'Product'" \
            ' UNION ' \
            "SELECT tags.id FROM tags WHERE tags.shop_id = 1 AND tags.tagged_type = 'Shop'" \
            ') AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ON tags.id = exwiw_scope_ids_0.exwiw_scope_id'
        )
      end
    end

    context 'when polymorphic arms reach the dump target through a reverse_scope and a belongs_to cascade' do
      let(:memberships) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'memberships', primary_key: 'id',
          belongs_tos: [{ table_name: 'shops', foreign_key: 'shop_id' }],
          columns: [{ name: 'id' }, { name: 'shop_id' }, { name: 'account_id' }]
        )
      end
      let(:accounts) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'accounts', primary_key: 'id', belongs_tos: [],
          reverse_scope: { via: [{ table: 'memberships', column: 'account_id' }] },
          columns: [{ name: 'id' }]
        )
      end
      let(:photos) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'photos', primary_key: 'id',
          belongs_tos: [{ table_name: 'accounts', foreign_key: 'account_id' }],
          columns: [{ name: 'id' }, { name: 'account_id' }]
        )
      end
      let(:notes) do
        arm = ->(table_name, type_value) do
          { table_name: table_name, foreign_key: 'notable_id', foreign_type: 'notable_type', type_value: type_value }
        end
        Exwiw::TableConfig.from_symbol_keys(
          name: 'notes', primary_key: 'id',
          belongs_tos: [arm.('shops', 'Shop'), arm.('accounts', 'Account'), arm.('photos', 'Photo')],
          columns: [{ name: 'id' }, { name: 'notable_type' }, { name: 'notable_id' }]
        )
      end
      let(:all_tables) { [shops_table(:sqlite), memberships, accounts, photos, notes] }
      let(:table) { notes }

      context 'and a referencing table narrows the arm target before the cascade does' do
        # photos is extracted as the ids orders references (the automatic
        # referenced_by), not as every photo of the scoped accounts.
        let(:orders) do
          Exwiw::TableConfig.from_symbol_keys(
            name: 'orders', primary_key: 'id',
            belongs_tos: [{ table_name: 'shops', foreign_key: 'shop_id' }, { table_name: 'photos', foreign_key: 'photo_id' }],
            columns: [{ name: 'id' }, { name: 'shop_id' }, { name: 'photo_id' }]
          )
        end
        let(:all_tables) { [shops_table(:sqlite), memberships, accounts, photos, orders, notes] }

        it 'drops the arm instead of pointing at photos the dump leaves out' do
          sql = compile_sqlite(built_query_ast)

          expect(sql).to include("notes.notable_type = 'Shop'")
          expect(sql).to include("notes.notable_type = 'Account'")
          expect(sql).not_to include("'Photo'")
        end
      end

      it 'unions every arm, probing the ids of the targets that have no join path' do
        account_ids =
          'SELECT accounts.id FROM accounts ' \
          'JOIN (SELECT DISTINCT exwiw_scope_src_0.account_id AS exwiw_scope_id FROM (' \
          'SELECT memberships.account_id FROM memberships WHERE memberships.shop_id = 1 AND memberships.account_id IS NOT NULL' \
          ') AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ON accounts.id = exwiw_scope_ids_0.exwiw_scope_id'
        photo_ids =
          'SELECT photos.id FROM photos ' \
          "JOIN (SELECT DISTINCT exwiw_scope_src_0.id AS exwiw_scope_id FROM (#{account_ids}) AS exwiw_scope_src_0) AS exwiw_scope_ids_0 " \
          'ON photos.account_id = exwiw_scope_ids_0.exwiw_scope_id'
        probe = lambda do |ids_query, type_value|
          'SELECT notes.id FROM notes ' \
            "JOIN (SELECT DISTINCT exwiw_scope_src_0.id AS exwiw_scope_id FROM (#{ids_query}) AS exwiw_scope_src_0) AS exwiw_scope_ids_0 " \
            "ON notes.notable_id = exwiw_scope_ids_0.exwiw_scope_id WHERE notes.notable_type = '#{type_value}'"
        end

        expect(compile_sqlite(built_query_ast)).to eq(
          'SELECT notes.id, notes.notable_type, notes.notable_id FROM notes ' \
            'JOIN (SELECT DISTINCT exwiw_scope_src_0.id AS exwiw_scope_id FROM (' \
            "SELECT notes.id FROM notes WHERE notes.notable_id = 1 AND notes.notable_type = 'Shop'" \
            " UNION #{probe.(account_ids, 'Account')}" \
            " UNION #{probe.(photo_ids, 'Photo')}" \
            ') AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ON notes.id = exwiw_scope_ids_0.exwiw_scope_id'
        )
      end
    end

    context 'when the table joins through an intermediate polymorphic belongs_to to the dump target table' do
      let(:dump_target) { Exwiw::DumpTarget.new(table_name: 'products', ids: [1]) }
      let(:reviews_table) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'reviews',
          primary_key: 'id',
          belongs_tos: [
            {
              table_name: 'products',
              foreign_key: 'reviewable_id',
              foreign_type: 'reviewable_type',
              type_value: 'Product',
            },
          ],
          columns: [
            { name: 'id' },
            { name: 'reviewable_type' },
            { name: 'reviewable_id' },
          ],
        )
      end
      let(:comments_table) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'comments',
          primary_key: 'id',
          belongs_tos: [
            { table_name: 'reviews', foreign_key: 'review_id' },
          ],
          columns: [
            { name: 'id' },
            { name: 'review_id' },
          ],
        )
      end
      let(:all_tables) do
        [
          comments_table,
          reviews_table,
          products_table(:sqlite),
        ]
      end
      let(:table) { comments_table }

      it 'adds the polymorphic type filter to the join clause against the intermediate table' do
        expect(built_query_ast.from_table_name).to eq('comments')
        join_clauses = built_query_ast.join_clauses.map(&:to_h)
        expect(join_clauses.size).to eq(1)
        expect(join_clauses[0][:base_table_name]).to eq('comments')
        expect(join_clauses[0][:foreign_key]).to eq('review_id')
        expect(join_clauses[0][:join_table_name]).to eq('reviews')
        expect(join_clauses[0][:primary_key]).to eq('id')
        expect(join_clauses[0][:where_clauses]).to eq([
          { column_name: 'reviewable_id', operator: :eq, value: [1] },
          { column_name: 'reviewable_type', operator: :eq, value: ['Product'] },
        ])
        expect(built_query_ast.where_clauses.map(&:to_h)).to eq([])
      end
    end

    context 'when the table itself polymorphically belongs_to an intermediate table on the path' do
      let(:dump_target) { Exwiw::DumpTarget.new(table_name: 'users', ids: [1]) }
      let(:comments_table) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'comments',
          primary_key: 'id',
          belongs_tos: [
            {
              table_name: 'posts',
              foreign_key: 'commentable_id',
              foreign_type: 'commentable_type',
              type_value: 'Post',
            },
          ],
          columns: [
            { name: 'id' },
            { name: 'commentable_type' },
            { name: 'commentable_id' },
          ],
        )
      end
      let(:posts_table) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'posts',
          primary_key: 'id',
          belongs_tos: [
            { table_name: 'users', foreign_key: 'user_id' },
          ],
          columns: [
            { name: 'id' },
            { name: 'user_id' },
          ],
        )
      end
      let(:all_tables) do
        [
          comments_table,
          posts_table,
          users_table(:sqlite),
        ]
      end
      let(:table) { comments_table }

      it 'filters the base table by the polymorphic type column via base_where_clauses' do
        expect(built_query_ast.from_table_name).to eq('comments')
        join_clauses = built_query_ast.join_clauses.map(&:to_h)
        expect(join_clauses.size).to eq(1)
        expect(join_clauses[0][:base_table_name]).to eq('comments')
        expect(join_clauses[0][:foreign_key]).to eq('commentable_id')
        expect(join_clauses[0][:join_table_name]).to eq('posts')
        expect(join_clauses[0][:primary_key]).to eq('id')
        # The type column lives on the base table (comments), so it goes to base_where_clauses.
        expect(join_clauses[0][:base_where_clauses]).to eq([
          { column_name: 'commentable_type', operator: :eq, value: ['Post'] },
        ])
        # The regular FK constraint to the dump target lives on the join table (posts).
        expect(join_clauses[0][:where_clauses]).to eq([
          { column_name: 'user_id', operator: :eq, value: [1] },
        ])
        expect(built_query_ast.where_clauses.map(&:to_h)).to eq([])
      end
    end

    context 'when the table is referenced by an extractable child but has no relation of its own (ActiveStorage blobs)' do
      # Mirrors ActiveStorage: active_storage_blobs has no belongs_to, but
      # active_storage_attachments.blob_id references it AND attachments are
      # extractable via the polymorphic `record` belongs_to to the dump target.
      # The blobs query should be narrowed to just the referenced blob ids
      # instead of dumping every blob.
      let(:dump_target) { Exwiw::DumpTarget.new(table_name: 'as_users', ids: [1]) }
      let(:blobs_table) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'active_storage_blobs',
          primary_key: 'id',
          belongs_tos: [],
          columns: [{ name: 'id' }, { name: 'key' }, { name: 'filename' }],
        )
      end
      let(:attachments_table) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'active_storage_attachments',
          primary_key: 'id',
          belongs_tos: [
            { table_name: 'active_storage_blobs', foreign_key: 'blob_id' },
            {
              table_name: 'as_users',
              foreign_key: 'record_id',
              foreign_type: 'record_type',
              type_value: 'AsUser',
            },
          ],
          columns: [
            { name: 'id' },
            { name: 'name' },
            { name: 'record_type' },
            { name: 'record_id' },
            { name: 'blob_id' },
          ],
        )
      end
      let(:as_users_table) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'as_users',
          primary_key: 'id',
          belongs_tos: [],
          columns: [{ name: 'id' }, { name: 'name' }],
        )
      end
      let(:all_tables) { [blobs_table, attachments_table, as_users_table] }
      let(:table) { blobs_table }

      it 'constrains blobs to the ids referenced by the extracted attachments' do
        expect(built_query_ast.from_table_name).to eq('active_storage_blobs')
        expect(built_query_ast.join_clauses).to eq([])
        expect(built_query_ast.where_clauses.map(&:to_h)).to eq([
          {
            column_name: 'id',
            operator: :in_subquery,
            value: {
              query: {
                from: 'active_storage_attachments',
                columns: [{ name: 'blob_id', value: 'blob_id' }],
                joins: [],
                where: [
                  { column_name: 'record_id', operator: :eq, value: [1] },
                  { column_name: 'record_type', operator: :eq, value: ['AsUser'] },
                ],
              },
            },
          },
        ])
      end

      it 'compiles to a materialized derived-table JOIN for SQLite' do
        adapter = Exwiw::Adapter::SqliteAdapter.new(
          Exwiw::ConnectionConfig.new(
            adapter: 'sqlite', database_name: 'tmp/test.sqlite3',
            host: nil, port: nil, user: nil, password: nil
          ),
          logger,
        )

        expect(adapter.compile_ast(built_query_ast)).to eq(
          "SELECT active_storage_blobs.id, active_storage_blobs.key, active_storage_blobs.filename FROM active_storage_blobs JOIN (SELECT DISTINCT exwiw_scope_src_0.blob_id AS exwiw_scope_id FROM (SELECT active_storage_attachments.blob_id FROM active_storage_attachments WHERE active_storage_attachments.record_id = 1 AND active_storage_attachments.record_type = 'AsUser') AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ON active_storage_blobs.id = exwiw_scope_ids_0.exwiw_scope_id"
        )
      end

      context 'when the referencer is itself unconstrained (no path to the dump target)' do
        # If active_storage_attachments has no relation to the dump target, it
        # would dump all attachments, so reverse extraction cannot narrow blobs
        # and we fall back to dumping all blobs.
        let(:attachments_table) do
          Exwiw::TableConfig.from_symbol_keys(
            name: 'active_storage_attachments',
            primary_key: 'id',
            belongs_tos: [
              { table_name: 'active_storage_blobs', foreign_key: 'blob_id' },
            ],
            columns: [{ name: 'id' }, { name: 'blob_id' }],
          )
        end

        it 'falls back to dumping all blobs' do
          expect(built_query_ast.where_clauses).to eq([])
          expect(built_query_ast.join_clauses).to eq([])
        end
      end

      context 'when an additional unconstrained referencer exists (active_storage_variant_records)' do
        # Real ActiveStorage also has active_storage_variant_records.blob_id
        # pointing at blobs. On paper that makes blobs a *multi-referencer*
        # table, which the reverse-extraction guards against (multiple
        # referencers would need OR'd subqueries, not yet supported). But
        # variant_records has no path of its own to the dump target, so its
        # child query is unconstrained and filtered out as a candidate. blobs
        # therefore stays a single-referencer case (attachments only) and is
        # still narrowed correctly rather than dumping every blob.
        let(:variant_records_table) do
          Exwiw::TableConfig.from_symbol_keys(
            name: 'active_storage_variant_records',
            primary_key: 'id',
            belongs_tos: [
              { table_name: 'active_storage_blobs', foreign_key: 'blob_id' },
            ],
            columns: [
              { name: 'id' },
              { name: 'blob_id' },
              { name: 'variation_digest' },
            ],
          )
        end
        let(:all_tables) { [blobs_table, attachments_table, variant_records_table, as_users_table] }

        it 'still narrows blobs to the attachments-referenced ids only' do
          expect(built_query_ast.from_table_name).to eq('active_storage_blobs')
          expect(built_query_ast.join_clauses).to eq([])
          expect(built_query_ast.where_clauses.map(&:to_h)).to eq([
            {
              column_name: 'id',
              operator: :in_subquery,
              value: {
                query: {
                  from: 'active_storage_attachments',
                  columns: [{ name: 'blob_id', value: 'blob_id' }],
                  joins: [],
                  where: [
                    { column_name: 'record_id', operator: :eq, value: [1] },
                    { column_name: 'record_type', operator: :eq, value: ['AsUser'] },
                  ],
                },
              },
            },
          ])
        end
      end
    end

    context 'when the table has no relation with dump target table' do
      let(:table) { system_announcements_table(:sqlite) }

      it 'builds correct query ast' do
        expect(built_query_ast.from_table_name).to eq('system_announcements')
        expect(simply_columns(built_query_ast.columns)).to eq([
          { name: 'id' },
          { name: 'title' },
          { name: 'content' },
          { name: 'updated_at' },
          { name: 'created_at' },
        ])
        expect(built_query_ast.join_clauses).to eq([])
        expect(built_query_ast.where_clauses.map(&:to_h)).to eq([])
      end
    end
  end

  describe 'scope-column mode' do
    let(:logger) { Logger.new(nil) }
    # Filter every table by a shared `tenant_id`, values = ['t1']. No single
    # --target-table anchor.
    let(:dump_target) { Exwiw::DumpTarget.new(ids: ['t1'], scope_column: 'tenant_id') }

    # A top-level table that carries the scope column itself.
    let(:orders) do
      Exwiw::TableConfig.from_symbol_keys(
        name: 'orders', primary_key: 'id', belongs_tos: [],
        columns: [{ name: 'id' }, { name: 'tenant_id' }, { name: 'total' }]
      )
    end
    # A child that lacks the scope column; reachable via belongs_to to `orders`.
    let(:order_items) do
      Exwiw::TableConfig.from_symbol_keys(
        name: 'order_items', primary_key: 'id',
        belongs_tos: [{ table_name: 'orders', foreign_key: 'order_id' }],
        columns: [{ name: 'id' }, { name: 'order_id' }, { name: 'quantity' }]
      )
    end
    # A reference/master table with no scope linkage, intentionally full-dumped.
    let(:countries) do
      Exwiw::TableConfig.from_symbol_keys(
        name: 'countries', primary_key: 'id', scope_exempt: true, belongs_tos: [],
        columns: [{ name: 'id' }, { name: 'code' }]
      )
    end
    # Same scope value, but stored under a differently named column.
    let(:legacy_orders) do
      Exwiw::TableConfig.from_symbol_keys(
        name: 'legacy_orders', primary_key: 'id', scope_column: 'legacy_tenant', belongs_tos: [],
        columns: [{ name: 'id' }, { name: 'legacy_tenant' }, { name: 'amount' }]
      )
    end
    # No scope column, no belongs_to path to one: unscopable.
    let(:widgets) do
      Exwiw::TableConfig.from_symbol_keys(
        name: 'widgets', primary_key: 'id', belongs_tos: [],
        columns: [{ name: 'id' }, { name: 'name' }]
      )
    end
    let(:schema_migrations) do
      Exwiw::TableConfig.from_symbol_keys(name: 'schema_migrations', type: 'rails_managed_schema_migrations')
    end

    let(:all_tables) { [orders, order_items, countries, legacy_orders, widgets, schema_migrations] }
    let(:table_by_name) { all_tables.each_with_object({}) { |t, h| h[t.name] = t } }

    def build(name)
      described_class.run(name, table_by_name, dump_target, logger)
    end

    context 'a table that carries the scope column directly' do
      it 'filters by the scope column' do
        ast = build('orders')
        expect(ast.from_table_name).to eq('orders')
        expect(ast.join_clauses).to eq([])
        expect(ast.where_clauses.map(&:to_h)).to eq([
          { column_name: 'tenant_id', operator: :eq, value: ['t1'] },
        ])
      end

      it 'compiles to a WHERE on the scope column (sqlite)' do
        expect(sqlite_adapter.compile_ast(build('orders'))).to eq(
          "SELECT orders.id, orders.tenant_id, orders.total FROM orders WHERE orders.tenant_id = 't1'"
        )
      end
    end

    context 'a child reached via belongs_to to a scoped table' do
      it 'joins up to the scoped ancestor and filters there' do
        ast = build('order_items')
        expect(ast.from_table_name).to eq('order_items')
        joins = ast.join_clauses.map(&:to_h)
        expect(joins.size).to eq(1)
        expect(joins[0][:base_table_name]).to eq('order_items')
        expect(joins[0][:foreign_key]).to eq('order_id')
        expect(joins[0][:join_table_name]).to eq('orders')
        expect(joins[0][:primary_key]).to eq('id')
        expect(joins[0][:where_clauses]).to eq([
          { column_name: 'tenant_id', operator: :eq, value: ['t1'] },
        ])
        expect(ast.where_clauses).to eq([])
      end

      it 'compiles to a JOIN ending in the scope filter (sqlite)' do
        expect(sqlite_adapter.compile_ast(build('order_items'))).to eq(
          'SELECT order_items.id, order_items.order_id, order_items.quantity FROM order_items ' \
          "JOIN orders ON order_items.order_id = orders.id AND orders.tenant_id = 't1'"
        )
      end
    end

    context 'a table with a per-table scope_column override' do
      it 'filters on the overridden column name' do
        ast = build('legacy_orders')
        expect(ast.join_clauses).to eq([])
        expect(ast.where_clauses.map(&:to_h)).to eq([
          { column_name: 'legacy_tenant', operator: :eq, value: ['t1'] },
        ])
      end
    end

    context 'a scope_exempt reference table' do
      it 'is exported in full with no scope filter' do
        ast = build('countries')
        expect(ast.select_all).to eq(false)
        expect(ast.join_clauses).to eq([])
        expect(ast.where_clauses).to eq([])
      end
    end

    context 'a rails-managed table' do
      it 'is exported in full (treated as exempt)' do
        ast = build('schema_migrations')
        expect(ast.select_all).to eq(true)
        expect(ast.join_clauses).to eq([])
        expect(ast.where_clauses).to eq([])
      end
    end

    context 'an unscopable table built at top level' do
      it 'raises rather than emitting an unfiltered dump' do
        expect { build('widgets') }.to raise_error(ArgumentError, /cannot be scoped/)
      end
    end

    context 'a child whose belongs_to parent is itself scoped only via referenced_by' do
      # Mirrors CDP: `accounts` carries no scope column and has no belongs_to, but
      # `customers` references it AND carries tenant_id, so accounts is scoped via
      # referenced_by. `account_details` is a sibling under the same hub — it has
      # no scope column and no path to one, yet should be constrained to the
      # in-scope accounts rather than dumped in full.
      let(:accounts) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'accounts', primary_key: 'id', belongs_tos: [],
          columns: [{ name: 'id' }, { name: 'uuid' }]
        )
      end
      let(:customers) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'customers', primary_key: 'id',
          belongs_tos: [{ table_name: 'accounts', foreign_key: 'account_id' }],
          columns: [{ name: 'id' }, { name: 'account_id' }, { name: 'tenant_id' }]
        )
      end
      let(:account_details) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'account_details', primary_key: 'id',
          belongs_tos: [{ table_name: 'accounts', foreign_key: 'account_id' }],
          columns: [{ name: 'id' }, { name: 'account_id' }, { name: 'secret' }]
        )
      end
      let(:all_tables) { [accounts, customers, account_details, schema_migrations] }

      it 'classifies the sibling as :via_scoped_parent' do
        expect(described_class.scope_category('account_details', table_by_name, dump_target, logger)).to eq(:via_scoped_parent)
      end

      it 'constrains it to parent ids that are themselves in scope' do
        ast = build('account_details')
        expect(ast.from_table_name).to eq('account_details')
        expect(ast.join_clauses).to eq([])
        expect(ast.where_clauses.map(&:to_h)).to eq([
          {
            column_name: 'account_id',
            operator: :in_subquery,
            value: {
              query: {
                from: 'accounts',
                columns: [{ name: 'id', value: 'id' }],
                joins: [],
                where: [
                  {
                    column_name: 'id',
                    operator: :in_subquery,
                    value: {
                      query: {
                        from: 'customers',
                        columns: [{ name: 'account_id', value: 'account_id' }],
                        joins: [],
                        where: [{ column_name: 'tenant_id', operator: :eq, value: ['t1'] }],
                      },
                    },
                  },
                ],
              },
            },
          },
        ])
      end

      it 'compiles to nested materialized derived-table JOINs (sqlite)' do
        expect(sqlite_adapter.compile_ast(build('account_details'))).to eq(
          "SELECT account_details.id, account_details.account_id, account_details.secret FROM account_details JOIN (SELECT DISTINCT exwiw_scope_src_0.id AS exwiw_scope_id FROM (SELECT accounts.id FROM accounts JOIN (SELECT DISTINCT exwiw_scope_src_0.account_id AS exwiw_scope_id FROM (SELECT customers.account_id FROM customers WHERE customers.tenant_id = 't1') AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ON accounts.id = exwiw_scope_ids_0.exwiw_scope_id) AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ON account_details.account_id = exwiw_scope_ids_0.exwiw_scope_id"
        )
      end

      it 'passes validate_scope! (the sibling is no longer unscopable)' do
        expect {
          described_class.validate_scope!(all_tables, table_by_name, dump_target, logger)
        }.not_to raise_error
      end
    end

    describe '.validate_scope!' do
      it 'raises listing the unscopable table(s)' do
        expect {
          described_class.validate_scope!(all_tables, table_by_name, dump_target, logger)
        }.to raise_error(ArgumentError, /widgets/)
      end

      it 'passes once the unscopable table is marked ignore:true' do
        widgets.ignore = true
        expect {
          described_class.validate_scope!(all_tables, table_by_name, dump_target, logger)
        }.not_to raise_error
      end

      it 'passes once the unscopable table is marked scope_exempt:true' do
        widgets.scope_exempt = true
        expect {
          described_class.validate_scope!(all_tables, table_by_name, dump_target, logger)
        }.not_to raise_error
      end

      it 'passes, warning, when no table is filtered by a scope column (every table ignored or Rails-managed)' do
        [orders, order_items, countries, legacy_orders, widgets].each { |table| table.ignore = true }
        logger = instance_double(Logger, warn: nil, info: nil, debug: nil)
        expect {
          described_class.validate_scope!(all_tables, table_by_name, dump_target, logger)
        }.not_to raise_error
        expect(logger).to have_received(:warn).with(/no table is filtered by a scope_column/)
      end

      it 'still rejects ids for an ID space no table uses while another space is in use' do
        named = Exwiw::DumpTarget.new(ids: { 'default' => ['t1'], 'org' => ['o1'] }, scope_column: 'tenant_id')
        widgets.ignore = true
        expect {
          described_class.validate_scope!(all_tables, table_by_name, named, logger)
        }.to raise_error(ArgumentError, /'org'/)
      end

      it 'is a no-op outside scope-column mode' do
        target_mode = Exwiw::DumpTarget.new(table_name: 'orders', ids: ['t1'])
        expect {
          described_class.validate_scope!(all_tables, table_by_name, target_mode, logger)
        }.not_to raise_error
      end
    end

    # The preferred trigger: no --scope-column flag, but the named --target-table
    # declares a per-table scope_column, so the run is scope-column mode and the
    # target's --ids are scope values rather than primary keys.
    context 'scope-column mode triggered by a target that declares scope_column' do
      # legacy_orders declares scope_column: 'legacy_tenant'.
      let(:dump_target) { Exwiw::DumpTarget.new(table_name: 'legacy_orders', ids: ['t1']) }

      it 'reports scope_mode? for the declaring target' do
        expect(described_class.scope_mode?(table_by_name, dump_target)).to eq(true)
      end

      it 'scopes the target by its own scope_column, not by its primary key' do
        ast = build('legacy_orders')
        expect(ast.join_clauses).to eq([])
        expect(ast.where_clauses.map(&:to_h)).to eq([
          { column_name: 'legacy_tenant', operator: :eq, value: ['t1'] },
        ])
      end

      it 'still triggers validate_scope! so an unscopable table aborts' do
        expect {
          described_class.validate_scope!(all_tables, table_by_name, dump_target, logger)
        }.to raise_error(ArgumentError, /widgets/)
      end

      it 'is plain target mode when the target declares no scope_column' do
        # orders carries a tenant_id column but does not *declare* scope_column.
        target_mode = Exwiw::DumpTarget.new(table_name: 'orders', ids: ['1'])
        expect(described_class.scope_mode?(table_by_name, target_mode)).to eq(false)
      end
    end

    context 'with an explicit mode' do
      it 'reads the ids as primary keys of a target that declares scope_column when mode is primary_key' do
        target = Exwiw::DumpTarget.new(table_name: 'legacy_orders', ids: ['1'], mode: :primary_key)

        expect(described_class.scope_mode?(table_by_name, target)).to eq(false)
        ast = described_class.run('legacy_orders', table_by_name, target, logger)
        expect(ast.where_clauses.map(&:to_h)).to eq([{ column_name: 'id', operator: :eq, value: ['1'] }])
      end

      it 'is scope-column mode when mode is scope_column, even if the target declares nothing' do
        target = Exwiw::DumpTarget.new(table_name: 'orders', ids: ['t1'], mode: :scope_column)

        expect(described_class.scope_mode?(table_by_name, target)).to eq(true)
      end

      it 'rejects mode primary_key with the global --scope-column or with ids and no target' do
        with_flag = Exwiw::DumpTarget.new(table_name: 'orders', ids: ['1'], scope_column: 'tenant_id', mode: :primary_key)
        no_target = Exwiw::DumpTarget.new(ids: ['1'], mode: :primary_key)

        expect { described_class.validate_scope!(all_tables, table_by_name, with_flag, logger) }
          .to raise_error(ArgumentError, /--mode=primary-key cannot be combined with --scope-column/)
        expect { described_class.validate_scope!(all_tables, table_by_name, no_target, logger) }
          .to raise_error(ArgumentError, /--mode=primary-key needs --target-table/)
      end

      it 'rejects mode scope_column when no table declares a scope_column' do
        tables = { 'orders' => table_by_name.fetch('orders') }
        tables.each_value { |t| t.scope_column = nil }
        target = Exwiw::DumpTarget.new(table_name: 'orders', ids: ['t1'], mode: :scope_column)

        expect { described_class.validate_scope!(tables.values, tables, target, logger) }
          .to raise_error(ArgumentError, /--mode=scope-column was given, but no table in the schema declares `scope_column`/)
      end

      it 'accepts --recursive/--no-recursive in primary-key mode only' do
        primary = Exwiw::DumpTarget.new(table_name: 'orders', ids: ['1'], recursive: false)
        explicit_scope = Exwiw::DumpTarget.new(table_name: 'orders', ids: ['t1'], mode: :scope_column, recursive: false)
        declared_scope = Exwiw::DumpTarget.new(table_name: 'legacy_orders', ids: ['t1'], recursive: true)

        expect { described_class.validate_scope!(all_tables, table_by_name, primary, logger) }.not_to raise_error
        [explicit_scope, declared_scope].each do |target|
          expect { described_class.validate_scope!(all_tables, table_by_name, target, logger) }
            .to raise_error(ArgumentError, /only apply to --mode=primary-key; scope-column mode/)
        end
      end

      it 'rejects an unknown mode' do
        expect { Exwiw::DumpTarget.new(table_name: 'orders', mode: :tenant) }
          .to raise_error(ArgumentError, /mode must be one of primary_key, scope_column/)
      end
    end

    context 'scope-column mode triggered by --ids with no target named' do
      let(:dump_target) { Exwiw::DumpTarget.new(ids: ['t1']) }

      before { orders.scope_column = 'tenant_id' }

      it 'scopes every table from the schema declarations' do
        expect(described_class.scope_mode?(table_by_name, dump_target)).to eq(true)
        expect(build('orders').where_clauses.map(&:to_h)).to eq([
          { column_name: 'tenant_id', operator: :eq, value: ['t1'] },
        ])
        expect(build('legacy_orders').where_clauses.map(&:to_h)).to eq([
          { column_name: 'legacy_tenant', operator: :eq, value: ['t1'] },
        ])
        expect(sqlite_adapter.compile_ast(build('order_items'))).to eq(
          'SELECT order_items.id, order_items.order_id, order_items.quantity FROM order_items ' \
          "JOIN orders ON order_items.order_id = orders.id AND orders.tenant_id = 't1'"
        )
      end

      it 'still triggers validate_scope! so an unscopable table aborts' do
        expect {
          described_class.validate_scope!(all_tables, table_by_name, dump_target, logger)
        }.to raise_error(ArgumentError, /scope-column mode: 1 table\(s\) cannot be scoped: widgets/)
      end

      it 'is dump-all mode when no ids are given' do
        dump_all = Exwiw::DumpTarget.new(ids: [])
        expect(described_class.scope_mode?(table_by_name, dump_all)).to eq(false)
        expect {
          described_class.validate_scope!(all_tables, table_by_name, dump_all, logger)
        }.not_to raise_error
      end

      context 'when no extracted table declares scope_column' do
        before do
          orders.scope_column = nil
          legacy_orders.ignore = true
        end

        it 'raises naming both ways to anchor the ids' do
          expect(described_class.scope_mode?(table_by_name, dump_target)).to eq(false)
          expect {
            described_class.validate_scope!(all_tables, table_by_name, dump_target, logger)
          }.to raise_error(
            ArgumentError,
            /no table in the schema declares `scope_column`.*--target-table \(single-target mode\).*`scope_column: <column>`.*\(scope-column mode\)/
          )
        end
      end

      context 'when every extracted table is scope_exempt or Rails-managed' do
        before do
          orders.scope_column = nil
          [orders, order_items, legacy_orders, widgets].each { |table| table.ignore = true }
        end

        it 'runs in scope-column mode, warning that the ids narrow nothing' do
          logger = instance_double(Logger, warn: nil, info: nil, debug: nil)

          expect(described_class.scope_mode?(table_by_name, dump_target)).to eq(true)
          expect {
            described_class.validate_scope!(all_tables, table_by_name, dump_target, logger)
          }.not_to raise_error
          expect(logger).to have_received(:warn).with(/no table is filtered by a scope_column/)
          expect(build('countries').where_clauses).to eq([])
        end

        it 'accepts ids for a named ID space too' do
          named = Exwiw::DumpTarget.new(ids: { 'org' => ['o1'] })
          expect {
            described_class.validate_scope!(all_tables, table_by_name, named, logger)
          }.not_to raise_error
        end

        it 'accepts --mode=scope-column' do
          explicit = Exwiw::DumpTarget.new(ids: ['t1'], mode: :scope_column)
          expect {
            described_class.validate_scope!(all_tables, table_by_name, explicit, logger)
          }.not_to raise_error
        end
      end
    end

    def sqlite_adapter
      Exwiw::Adapter::SqliteAdapter.new(
        Exwiw::ConnectionConfig.new(
          adapter: 'sqlite', database_name: 'tmp/test.sqlite3',
          host: nil, port: nil, user: nil, password: nil
        ),
        logger,
      )
    end
  end

  # Two groups of tables that no foreign key connects, each scoped by its own
  # kind of id: tenants by integer ids (the default ID space) and organizations
  # by uuids (the `org` ID space).
  describe 'multiple ID spaces' do
    let(:logger) { Logger.new(nil) }
    let(:dump_target) do
      Exwiw::DumpTarget.new(table_name: 'tenants', ids: { 'default' => ['1'], 'org' => ['u1'] })
    end

    let(:tenants) do
      Exwiw::TableConfig.from_symbol_keys(
        name: 'tenants', primary_key: 'id', scope_column: 'id', belongs_tos: [],
        columns: [{ name: 'id' }, { name: 'name' }]
      )
    end
    let(:projects) do
      Exwiw::TableConfig.from_symbol_keys(
        name: 'projects', primary_key: 'id',
        belongs_tos: [{ table_name: 'tenants', foreign_key: 'tenant_id' }],
        columns: [{ name: 'id' }, { name: 'tenant_id' }, { name: 'owner_id' }]
      )
    end
    let(:organizations) do
      Exwiw::TableConfig.from_symbol_keys(
        name: 'organizations', primary_key: 'id', scope_column: 'id', id_space: 'org', belongs_tos: [],
        columns: [{ name: 'id' }, { name: 'name' }]
      )
    end
    let(:members) do
      Exwiw::TableConfig.from_symbol_keys(
        name: 'members', primary_key: 'id',
        belongs_tos: [{ table_name: 'organizations', foreign_key: 'organization_id' }],
        columns: [{ name: 'id' }, { name: 'organization_id' }, { name: 'user_id' }]
      )
    end

    let(:all_tables) { [tenants, projects, organizations, members] }
    let(:table_by_name) { all_tables.each_with_object({}) { |t, h| h[t.name] = t } }

    def build(name)
      described_class.run(name, table_by_name, dump_target, logger)
    end

    def validate(target = dump_target)
      described_class.validate_scope!(all_tables, table_by_name, target, logger)
    end

    it 'filters each table by the values of the ID space it reaches' do
      expect(build('tenants').where_clauses.map(&:to_h)).to eq([
        { column_name: 'id', operator: :eq, value: ['1'] },
      ])
      expect(build('organizations').where_clauses.map(&:to_h)).to eq([
        { column_name: 'id', operator: :eq, value: ['u1'] },
      ])
      expect(build('projects').join_clauses.map { |j| [j.join_table_name, j.where_clauses.map(&:to_h)] }).to eq([
        ['tenants', [{ column_name: 'id', operator: :eq, value: ['1'] }]],
      ])
      expect(build('members').join_clauses.map { |j| [j.join_table_name, j.where_clauses.map(&:to_h)] }).to eq([
        ['organizations', [{ column_name: 'id', operator: :eq, value: ['u1'] }]],
      ])
      expect { validate }.not_to raise_error
    end

    context 'when the table a group is scoped through is scope_exempt' do
      let(:organizations) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'organizations', primary_key: 'id', scope_column: 'id', id_space: 'org', scope_exempt: true,
          belongs_tos: [], columns: [{ name: 'id' }, { name: 'name' }]
        )
      end

      it 'counts its ID space as used by the tables reaching it' do
        expect { validate }.not_to raise_error
        expect(build('members').join_clauses.map { |j| [j.join_table_name, j.where_clauses.map(&:to_h)] }).to eq([
          ['organizations', [{ column_name: 'id', operator: :eq, value: ['u1'] }]],
        ])
      end

      it 'aborts when its ID space is given no values' do
        target = Exwiw::DumpTarget.new(table_name: 'tenants', ids: { 'default' => ['1'] })
        expect { validate(target) }.to raise_error(ArgumentError, /no ids were given for the ID space\(s\).*'org'/)
      end
    end

    it 'enters scope-column mode without --target-table whichever ID space the values are given for' do
      expect(described_class.scope_mode?(table_by_name, Exwiw::DumpTarget.new(ids: { 'org' => ['u1'] }))).to eq(true)
      expect(described_class.scope_mode?(table_by_name, Exwiw::DumpTarget.new(ids: ['1']))).to eq(true)
    end

    it 'aborts when an ID space a table is filtered by has no values' do
      target = Exwiw::DumpTarget.new(table_name: 'tenants', ids: ['1'])
      expect { validate(target) }.to raise_error(
        ArgumentError, /no ids were given .*'org' \(organizations; pass --ids=org=<ids>\)/
      )
    end

    it 'aborts when values are given for an ID space no table uses' do
      target = Exwiw::DumpTarget.new(table_name: 'tenants', ids: { 'default' => ['1'], 'org' => ['u1'], 'orgs' => ['u2'] })
      expect { validate(target) }.to raise_error(ArgumentError, /ids were given for the ID space\(s\) 'orgs'/)
    end

    it 'aborts when an ID space no table uses is given without values' do
      target = Exwiw::DumpTarget.new(table_name: 'tenants', ids: { 'default' => ['1'], 'org' => ['u1'], 'orgs' => [] })
      expect { validate(target) }.to raise_error(ArgumentError, /ids were given for the ID space\(s\) 'orgs'/)
    end

    it 'aborts in single-target mode, which uses only the default ID space' do
      target = Exwiw::DumpTarget.new(table_name: 'projects', ids: { 'default' => ['1'], 'org' => ['u1'] })
      expect { validate(target) }.to raise_error(ArgumentError, /'projects' declares no scope_column, so the run is single-target mode/)
    end

    it 'aborts in single-target mode when a named ID space is given without values' do
      target = Exwiw::DumpTarget.new(table_name: 'projects', ids: { 'default' => ['1'], 'org' => [] })
      expect { validate(target) }.to raise_error(ArgumentError, /'projects' declares no scope_column, so the run is single-target mode/)
    end

    context 'a table whose belongs_to reach scoped tables of both ID spaces' do
      # The join walk would settle on the nearer tenants and drop the route to
      # organizations without a word.
      let(:assignments) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'assignments', primary_key: 'id',
          belongs_tos: [
            { table_name: 'projects', foreign_key: 'project_id' },
            { table_name: 'organizations', foreign_key: 'organization_id' },
          ],
          columns: [{ name: 'id' }, { name: 'project_id' }, { name: 'organization_id' }]
        )
      end
      let(:all_tables) { [tenants, projects, organizations, members, assignments] }

      it 'aborts naming the table and the ID spaces it reaches' do
        expect { validate }.to raise_error(ArgumentError, /reach more than one ID space: assignments \(default, org\)/)
      end

      it 'passes when only one ID space is in use' do
        organizations.id_space = nil
        target = Exwiw::DumpTarget.new(table_name: 'tenants', ids: ['1'])
        expect { validate(target) }.not_to raise_error
      end
    end

    context 'a reverse_scope whose arms are scoped in different ID spaces' do
      let(:users) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'users', primary_key: 'id', belongs_tos: [],
          reverse_scope: { via: [{ table: 'projects', column: 'owner_id' }, { table: 'members', column: 'user_id' }] },
          columns: [{ name: 'id' }, { name: 'email' }]
        )
      end
      let(:all_tables) { [tenants, projects, organizations, members, users] }

      it 'aborts naming the table and the ID spaces its query filters by' do
        expect { validate }.to raise_error(ArgumentError, /reach more than one ID space: users \(default, org\)/)
      end

      it 'aborts the same way when the table also keeps the ancestors of a self-reference' do
        users.belongs_tos = [Exwiw::BelongsTo.from_symbol_keys(table_name: 'users', foreign_key: 'invited_by_id')]

        expect { validate }.to raise_error(ArgumentError, /reach more than one ID space: users \(default, org\)/)
      end
    end
  end

  describe 'polymorphic multi-arm scoping' do
    # A polymorphic belongs_to is stored as one entry per concrete target table.
    # Joining a single one of them (what the plain BFS picks) extracts only the
    # rows of that one `type_value` and silently drops every other type, so a
    # join table like active_storage_attachments came out with a single
    # `record_type = '<one owner>'` filter. Every arm that reaches the scope must
    # be extracted — and only those, so no other tenant's rows ride along.
    let(:logger) { Logger.new(nil) }
    let(:dump_target) { Exwiw::DumpTarget.new(ids: ['t1'], scope_column: 'tenant_id') }

    # Carries the scope column itself; the terminus of every arm below.
    let(:shops) do
      Exwiw::TableConfig.from_symbol_keys(
        name: 'shops', primary_key: 'id', belongs_tos: [],
        columns: [{ name: 'id' }, { name: 'tenant_id' }]
      )
    end
    let(:posts) do
      Exwiw::TableConfig.from_symbol_keys(
        name: 'posts', primary_key: 'id',
        belongs_tos: [{ table_name: 'shops', foreign_key: 'shop_id' }],
        columns: [{ name: 'id' }, { name: 'shop_id' }]
      )
    end
    let(:pages) do
      Exwiw::TableConfig.from_symbol_keys(
        name: 'pages', primary_key: 'id',
        belongs_tos: [{ table_name: 'shops', foreign_key: 'shop_id' }],
        columns: [{ name: 'id' }, { name: 'shop_id' }]
      )
    end
    # No scope column and no belongs_to path to one: unscopable on its own.
    let(:widgets) do
      Exwiw::TableConfig.from_symbol_keys(
        name: 'widgets', primary_key: 'id', scope_exempt: true, belongs_tos: [],
        columns: [{ name: 'id' }]
      )
    end
    let(:post_arm) do
      { table_name: 'posts', foreign_key: 'commentable_id',
        foreign_type: 'commentable_type', type_value: 'Post' }
    end
    let(:page_arm) do
      { table_name: 'pages', foreign_key: 'commentable_id',
        foreign_type: 'commentable_type', type_value: 'Page' }
    end
    let(:comment_arms) { [post_arm, page_arm] }
    let(:comment_columns) do
      [
        { name: 'id' }, { name: 'commentable_type' },
        { name: 'commentable_id' }, { name: 'body' }
      ]
    end
    let(:comments) do
      Exwiw::TableConfig.from_symbol_keys(
        name: 'comments', primary_key: 'id',
        belongs_tos: comment_arms,
        columns: comment_columns
      ).reject_ignored_members!
    end
    let(:all_tables) { [shops, posts, pages, widgets, comments] }
    let(:table_by_name) { all_tables.each_with_object({}) { |t, h| h[t.name] = t } }

    def build(name)
      described_class.run(name, table_by_name, dump_target, logger)
    end

    def compiled(name)
      sqlite_adapter.compile_ast(build(name))
    end

    def sqlite_adapter
      Exwiw::Adapter::SqliteAdapter.new(
        Exwiw::ConnectionConfig.new(
          adapter: 'sqlite', database_name: 'tmp/test.sqlite3',
          host: nil, port: nil, user: nil, password: nil
        ),
        logger,
      )
    end

    # The single-arm SQL, i.e. exactly what every release before multi-arm
    # support emitted. Asserted verbatim below so the one-arm shape can never
    # drift into the (heavier) UNION form.
    let(:single_arm_sql) do
      'SELECT comments.id, comments.commentable_type, comments.commentable_id, comments.body ' \
        'FROM comments ' \
        "JOIN posts ON comments.commentable_id = posts.id AND comments.commentable_type = 'Post' " \
        "JOIN shops ON posts.shop_id = shops.id AND shops.tenant_id = 't1'"
    end

    context 'with several arms that all reach the scope' do
      it 'constrains the table to the UNION of every arm, one per type_value' do
        ast = build('comments')

        expect(ast.join_clauses).to eq([])
        expect(ast.where_clauses.size).to eq(1)
        clause = ast.where_clauses.first
        expect(clause.column_name).to eq('id')
        expect(clause.operator).to eq(:in_subquery)
        expect(clause.value).to be_a(Exwiw::QueryAst::UnionSubquery)

        arms = clause.value.queries
        expect(arms.map(&:from_table_name)).to eq(%w[comments comments])
        expect(arms.map { |q| q.columns.map(&:name) }).to eq([['id'], ['id']])
        expect(arms.map { |q| q.join_clauses.map(&:join_table_name) }).to eq([
          %w[posts shops],
          %w[pages shops],
        ])
        # Each arm carries its own type filter on the source (base) table.
        expect(arms.map { |q| q.join_clauses.first.base_where_clauses.map(&:to_h) }).to eq([
          [{ column_name: 'commentable_type', operator: :eq, value: ['Post'] }],
          [{ column_name: 'commentable_type', operator: :eq, value: ['Page'] }],
        ])
      end

      it 'compiles to a materialized UNION id-set JOIN (sqlite)' do
        expect(compiled('comments')).to eq(
          'SELECT comments.id, comments.commentable_type, comments.commentable_id, comments.body ' \
            'FROM comments ' \
            'JOIN (SELECT DISTINCT exwiw_scope_src_0.id AS exwiw_scope_id FROM (' \
            'SELECT comments.id FROM comments ' \
            "JOIN posts ON comments.commentable_id = posts.id AND comments.commentable_type = 'Post' " \
            "JOIN shops ON posts.shop_id = shops.id AND shops.tenant_id = 't1'" \
            ' UNION ' \
            'SELECT comments.id FROM comments ' \
            "JOIN pages ON comments.commentable_id = pages.id AND comments.commentable_type = 'Page' " \
            "JOIN shops ON pages.shop_id = shops.id AND shops.tenant_id = 't1'" \
            ') AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ON comments.id = exwiw_scope_ids_0.exwiw_scope_id'
        )
      end

      it 'terminates every arm in the scope filter (no unscoped arm)' do
        sql = compiled('comments')
        arms = sql[/FROM \((.*)\) AS exwiw_scope_src_0/m, 1].split(' UNION ')

        expect(arms.size).to eq(2)
        arms.each { |arm| expect(arm).to include("shops.tenant_id = 't1'") }
      end

      it 'classifies as :via_path and passes validate_scope!' do
        expect(described_class.scope_category('comments', table_by_name, dump_target, logger)).to eq(:via_path)
        expect {
          described_class.validate_scope!(all_tables, table_by_name, dump_target, logger)
        }.not_to raise_error
      end

      it 'applies a table filter once, outside the arm union' do
        comments.filter = 'comments.id > 0'
        sql = compiled('comments')

        expect(sql).to end_with("ON comments.id = exwiw_scope_ids_0.exwiw_scope_id WHERE (comments.id > 0\n)")
        expect(sql.scan('comments.id > 0').size).to eq(1)
      end

      it 'projects the raw primary key in the arms even when it is masked' do
        comments.columns.first.replace_with = 'masked-{id}'
        sql = compiled('comments')

        # Masked in the outer projection...
        expect(sql).to start_with("SELECT CASE WHEN comments.id IS NOT NULL THEN ('masked-' || comments.id)")
        # ...but the arms and the join key stay plain, or the ids would not match.
        expect(sql.scan('SELECT comments.id FROM comments').size).to eq(2)
        expect(sql).to end_with('ON comments.id = exwiw_scope_ids_0.exwiw_scope_id')
      end
    end

    # Rails keeps every arm's id in one column, but a hand-written config can
    # give each arm its own foreign key while one type column still selects
    # between them. The group is keyed on the type column so those arms stay
    # together; each arm then joins on its own key.
    context 'with arms sharing the type column but not the foreign key' do
      let(:post_arm) do
        { table_name: 'posts', foreign_key: 'post_id',
          foreign_type: 'commentable_type', type_value: 'Post' }
      end
      let(:page_arm) do
        { table_name: 'pages', foreign_key: 'page_id',
          foreign_type: 'commentable_type', type_value: 'Page' }
      end
      let(:comment_columns) do
        [
          { name: 'id' }, { name: 'commentable_type' },
          { name: 'post_id' }, { name: 'page_id' }, { name: 'body' }
        ]
      end

      it 'unions every arm, each joined on its own foreign key' do
        ast = build('comments')

        expect(ast.where_clauses.size).to eq(1)
        arms = ast.where_clauses.first.value.queries
        expect(arms.map { |q| q.join_clauses.first.foreign_key }).to eq(%w[post_id page_id])
        expect(arms.map { |q| q.join_clauses.map(&:join_table_name) }).to eq([
          %w[posts shops],
          %w[pages shops],
        ])
        expect(arms.map { |q| q.join_clauses.first.base_where_clauses.map(&:to_h) }).to eq([
          [{ column_name: 'commentable_type', operator: :eq, value: ['Post'] }],
          [{ column_name: 'commentable_type', operator: :eq, value: ['Page'] }],
        ])
      end

      it 'compiles to a materialized UNION id-set JOIN (sqlite)' do
        expect(compiled('comments')).to eq(
          'SELECT comments.id, comments.commentable_type, comments.post_id, comments.page_id, comments.body ' \
            'FROM comments ' \
            'JOIN (SELECT DISTINCT exwiw_scope_src_0.id AS exwiw_scope_id FROM (' \
            'SELECT comments.id FROM comments ' \
            "JOIN posts ON comments.post_id = posts.id AND comments.commentable_type = 'Post' " \
            "JOIN shops ON posts.shop_id = shops.id AND shops.tenant_id = 't1'" \
            ' UNION ' \
            'SELECT comments.id FROM comments ' \
            "JOIN pages ON comments.page_id = pages.id AND comments.commentable_type = 'Page' " \
            "JOIN shops ON pages.shop_id = shops.id AND shops.tenant_id = 't1'" \
            ') AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ON comments.id = exwiw_scope_ids_0.exwiw_scope_id'
        )
      end
    end

    # Two independent polymorphic associations keep their own type columns, so
    # they must not be unioned into one group.
    context 'with two independent polymorphic associations' do
      let(:comment_arms) do
        [
          post_arm,
          { table_name: 'pages', foreign_key: 'attachable_id',
            foreign_type: 'attachable_type', type_value: 'Page' },
        ]
      end
      let(:comment_columns) do
        [
          { name: 'id' }, { name: 'commentable_type' }, { name: 'commentable_id' },
          { name: 'attachable_type' }, { name: 'attachable_id' }, { name: 'body' }
        ]
      end

      it 'follows the single shortest path instead of unioning the two groups' do
        sql = compiled('comments')

        expect(sql).to include("JOIN posts ON comments.commentable_id = posts.id AND comments.commentable_type = 'Post'")
        expect(sql).not_to include('UNION')
        expect(sql).not_to include('JOIN pages')
        expect(sql).not_to include('comments.attachable_type =')
      end
    end

    context 'with a single arm' do
      let(:comment_arms) { [post_arm] }

      it 'keeps the plain JOIN form (no UNION wrapper)' do
        expect(compiled('comments')).to eq(single_arm_sql)
      end
    end

    context 'when an arm is marked ignore:true' do
      let(:comment_arms) { [post_arm, page_arm.merge(ignore: true)] }

      it 'drops the ignored arm, leaving the single-arm form' do
        sql = compiled('comments')

        expect(sql).to eq(single_arm_sql)
        expect(sql).not_to include('Page')
      end
    end

    context 'when one arm cannot reach the scope' do
      # `widgets` is scope_exempt (a full-dump reference table), so an arm
      # pointing at it has no scope predicate to terminate in.
      let(:widget_arm) do
        { table_name: 'widgets', foreign_key: 'commentable_id',
          foreign_type: 'commentable_type', type_value: 'Widget' }
      end
      let(:comment_arms) { [post_arm, page_arm, widget_arm] }

      it 'drops that arm instead of widening the dump to every tenant' do
        sql = compiled('comments')

        expect(sql).to include("commentable_type = 'Post'")
        expect(sql).to include("commentable_type = 'Page'")
        expect(sql).not_to include('Widget')
        expect(sql).not_to include('widgets')
      end
    end

    context 'when an arm target is scoped without a join path of its own' do
      # `accounts` carries no scope column and has no belongs_to; it is scoped
      # only because `customers` references it (referenced_by). An arm pointing
      # at it therefore has no join path, but its rows are still scoped — so the
      # arm rides on the target's own extraction query rather than being dropped.
      let(:accounts) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'accounts', primary_key: 'id', belongs_tos: [],
          columns: [{ name: 'id' }]
        )
      end
      let(:customers) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'customers', primary_key: 'id',
          belongs_tos: [{ table_name: 'accounts', foreign_key: 'account_id' }],
          columns: [{ name: 'id' }, { name: 'account_id' }, { name: 'tenant_id' }]
        )
      end
      let(:account_arm) do
        { table_name: 'accounts', foreign_key: 'commentable_id',
          foreign_type: 'commentable_type', type_value: 'Account' }
      end
      let(:comment_arms) { [post_arm, account_arm] }
      let(:all_tables) { [shops, posts, pages, widgets, comments, accounts, customers] }

      it 'probes the target ids and still pins the type column' do
        expect(compiled('comments')).to eq(
          'SELECT comments.id, comments.commentable_type, comments.commentable_id, comments.body ' \
            'FROM comments ' \
            'JOIN (SELECT DISTINCT exwiw_scope_src_0.id AS exwiw_scope_id FROM (' \
            'SELECT comments.id FROM comments ' \
            "JOIN posts ON comments.commentable_id = posts.id AND comments.commentable_type = 'Post' " \
            "JOIN shops ON posts.shop_id = shops.id AND shops.tenant_id = 't1'" \
            ' UNION ' \
            'SELECT comments.id FROM comments ' \
            'JOIN (SELECT DISTINCT exwiw_scope_src_0.id AS exwiw_scope_id FROM (' \
            'SELECT accounts.id FROM accounts ' \
            'JOIN (SELECT DISTINCT exwiw_scope_src_0.account_id AS exwiw_scope_id FROM (' \
            "SELECT customers.account_id FROM customers WHERE customers.tenant_id = 't1'" \
            ') AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ON accounts.id = exwiw_scope_ids_0.exwiw_scope_id' \
            ') AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ' \
            'ON comments.commentable_id = exwiw_scope_ids_0.exwiw_scope_id ' \
            "WHERE comments.commentable_type = 'Account'" \
            ') AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ON comments.id = exwiw_scope_ids_0.exwiw_scope_id'
        )
      end

      context 'and it is the only arm' do
        let(:comment_arms) { [account_arm] }

        it 'scopes the table through that arm instead of leaving it unscopable' do
          expect(compiled('comments')).to eq(
            'SELECT comments.id, comments.commentable_type, comments.commentable_id, comments.body ' \
              'FROM comments ' \
              'JOIN (SELECT DISTINCT exwiw_scope_src_0.id AS exwiw_scope_id FROM (' \
              'SELECT comments.id FROM comments ' \
              'JOIN (SELECT DISTINCT exwiw_scope_src_0.id AS exwiw_scope_id FROM (' \
              'SELECT accounts.id FROM accounts ' \
              'JOIN (SELECT DISTINCT exwiw_scope_src_0.account_id AS exwiw_scope_id FROM (' \
              "SELECT customers.account_id FROM customers WHERE customers.tenant_id = 't1'" \
              ') AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ON accounts.id = exwiw_scope_ids_0.exwiw_scope_id' \
              ') AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ' \
              'ON comments.commentable_id = exwiw_scope_ids_0.exwiw_scope_id ' \
              "WHERE comments.commentable_type = 'Account'" \
              ') AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ON comments.id = exwiw_scope_ids_0.exwiw_scope_id'
          )
          expect(described_class.scope_category('comments', table_by_name, dump_target, logger)).to eq(:via_scoped_parent)
        end
      end

      context 'and a second, independent polymorphic association is scopable too' do
        let(:comment_arms) do
          [account_arm, { table_name: 'accounts', foreign_key: 'subject_id', foreign_type: 'subject_type', type_value: 'Account' }]
        end
        let(:comment_columns) do
          [
            { name: 'id' }, { name: 'commentable_type' }, { name: 'commentable_id' },
            { name: 'subject_type' }, { name: 'subject_id' }, { name: 'body' }
          ]
        end

        it 'leaves the table unscopable rather than picking one association' do
          expect(described_class.scope_category('comments', table_by_name, dump_target, logger)).to eq(:unscopable)
        end
      end

      context 'and the table carrying the arm also belongs_to a table narrowed by referenced_by' do
        # Only the account arm makes `comments` a second constrained referencer of `threads`.
        let(:comment_arms) { [account_arm, { table_name: 'threads', foreign_key: 'thread_id' }] }
        let(:comment_columns) do
          [
            { name: 'id' }, { name: 'commentable_type' }, { name: 'commentable_id' },
            { name: 'thread_id' }, { name: 'body' }
          ]
        end
        let(:thread_belongs_tos) { [] }
        let(:thread_reverse_scope) { nil }
        let(:threads) do
          Exwiw::TableConfig.from_symbol_keys(
            name: 'threads', primary_key: 'id', belongs_tos: thread_belongs_tos,
            reverse_scope: thread_reverse_scope,
            columns: [{ name: 'id' }, { name: 'account_id' }]
          )
        end
        let(:subscriptions) do
          Exwiw::TableConfig.from_symbol_keys(
            name: 'subscriptions', primary_key: 'id',
            belongs_tos: [{ table_name: 'threads', foreign_key: 'thread_id' }],
            columns: [{ name: 'id' }, { name: 'thread_id' }, { name: 'tenant_id' }]
          )
        end
        let(:all_tables) { [shops, posts, pages, widgets, comments, accounts, customers, threads, subscriptions] }

        it 'leaves that table unscopable' do
          expect(described_class.scope_category('threads', table_by_name, dump_target, logger)).to eq(:unscopable)
        end

        context 'when that table has a scopable parent of its own' do
          let(:thread_belongs_tos) { [{ table_name: 'accounts', foreign_key: 'account_id' }] }

          it 'narrows that table through its parent instead' do
            expect(described_class.scope_category('threads', table_by_name, dump_target, logger)).to eq(:via_scoped_parent)
            expect(build('threads').where_clauses.map(&:column_name)).to eq(['account_id'])
          end
        end

        context 'when that table declares reverse_scope via the original referencer' do
          let(:thread_reverse_scope) { { via: [{ table: 'subscriptions', column: 'thread_id' }] } }

          it 'keeps narrowing that table by the declared referencer' do
            expect(described_class.scope_category('threads', table_by_name, dump_target, logger)).to eq(:referenced_by)
            expect(compiled('threads')).to include("SELECT subscriptions.thread_id FROM subscriptions WHERE subscriptions.tenant_id = 't1'")
          end
        end
      end
    end

    context 'when an arm target is scoped through this very table' do
      # The ActiveStorage shape: `blobs` has no scope of its own and is narrowed
      # by referenced_by from `comments`, which also declares a polymorphic arm
      # pointing back at it. Adopting that arm would make the two tables scope
      # each other — `comments` would keep rows whose ids the `blobs` query never
      # saw, leaving a dangling foreign key — so the arm is dropped.
      let(:blobs) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'blobs', primary_key: 'id', belongs_tos: [],
          columns: [{ name: 'id' }]
        )
      end
      let(:blob_arm) do
        { table_name: 'blobs', foreign_key: 'commentable_id',
          foreign_type: 'commentable_type', type_value: 'Blob' }
      end
      # Mirrors the generated ActiveStorage config: the plain `blob_id` edge is
      # declared first, then the polymorphic owner arms (one of which happens to
      # point back at blobs).
      let(:comment_arms) { [{ table_name: 'blobs', foreign_key: 'blob_id' }, post_arm, page_arm, blob_arm] }
      let(:all_tables) { [shops, posts, pages, widgets, comments, blobs] }

      it 'drops the mutually-dependent arm' do
        sql = compiled('comments')

        expect(sql).to include("commentable_type = 'Post'")
        expect(sql).to include("commentable_type = 'Page'")
        expect(sql).not_to include("commentable_type = 'Blob'")
      end

      it 'still narrows the referenced table to the ids this table keeps' do
        sql = compiled('blobs')

        expect(sql).to include('SELECT comments.blob_id FROM comments')
        expect(sql).to include("commentable_type = 'Post'")
        expect(sql).to include("commentable_type = 'Page'")
      end
    end

    context 'when the shortest path leaves through a non-polymorphic hop' do
      # `comments` can also be reached to the scope via a plain belongs_to that
      # is shorter than any polymorphic arm. Nothing about that is ambiguous, so
      # the historical single-JOIN form is kept — the union is strictly a
      # polymorphic-arm remedy and must not widen ordinary tables.
      let(:comment_arms) { [{ table_name: 'shops', foreign_key: 'shop_id' }, post_arm, page_arm] }

      it 'keeps the single JOIN and adds no union' do
        expect(compiled('comments')).to eq(
          'SELECT comments.id, comments.commentable_type, comments.commentable_id, comments.body ' \
            'FROM comments ' \
            "JOIN shops ON comments.shop_id = shops.id AND shops.tenant_id = 't1'"
        )
      end
    end
  end

  describe 'multi-referencer reverse scope (reverse_scope.via)' do
    # A global-identity table (`users`) that carries no scope column and has no
    # belongs_to of its own is referenced by several scoped tables. With two or
    # more referencers the automatic single-referencer reverse extraction bails
    # to a full dump; `reverse_scope.via` instead UNIONs each referencer's
    # scoped query into the id set `users` is constrained to.
    let(:log_output) { StringIO.new }
    let(:logger) { Logger.new(log_output) }
    let(:dump_target) { Exwiw::DumpTarget.new(ids: ['be1'], scope_column: 'business_entity_id') }

    let(:users) do
      Exwiw::TableConfig.from_symbol_keys(
        name: 'users', primary_key: 'id', belongs_tos: [],
        reverse_scope: { via: reverse_scope_via },
        columns: [{ name: 'id' }, { name: 'name' }]
      )
    end
    let(:reverse_scope_via) do
      [
        { table: 'customers', column: 'user_id' },
        { table: 'staff', column: 'user_id' },
      ]
    end
    # Two directly-scoped referencers that point at users via a non-default and
    # a default foreign key respectively.
    let(:customers) do
      Exwiw::TableConfig.from_symbol_keys(
        name: 'customers', primary_key: 'id',
        belongs_tos: [{ table_name: 'users', foreign_key: 'user_id' }],
        columns: [{ name: 'id' }, { name: 'business_entity_id' }, { name: 'user_id' }]
      )
    end
    let(:staff) do
      Exwiw::TableConfig.from_symbol_keys(
        name: 'staff', primary_key: 'id',
        belongs_tos: [{ table_name: 'users', foreign_key: 'user_id' }],
        columns: [{ name: 'id' }, { name: 'business_entity_id' }, { name: 'user_id' }]
      )
    end
    # A satellite whose own primary key references users.id (end_users.id ==
    # users.id): it carries no scope column and needs NO reverse_scope of its
    # own — it tightens to the kept users via the via_scoped_parent cascade.
    let(:end_users) do
      Exwiw::TableConfig.from_symbol_keys(
        name: 'end_users', primary_key: 'id',
        belongs_tos: [{ table_name: 'users', foreign_key: 'id' }],
        columns: [{ name: 'id' }, { name: 'nickname' }]
      )
    end
    let(:schema_migrations) do
      Exwiw::TableConfig.from_symbol_keys(name: 'schema_migrations', type: 'rails_managed_schema_migrations')
    end
    let(:all_tables) { [users, customers, staff, end_users, schema_migrations] }
    let(:table_by_name) { all_tables.each_with_object({}) { |t, h| h[t.name] = t } }

    def build(name)
      described_class.run(name, table_by_name, dump_target, logger)
    end

    it 'constrains users to the UNION of every via referencer, excluding NULLs' do
      ast = build('users')
      expect(ast.from_table_name).to eq('users')
      expect(ast.join_clauses).to eq([])
      expect(ast.where_clauses.map(&:to_h)).to eq([
        {
          column_name: 'id',
          operator: :in_subquery,
          value: {
            union: [
              {
                from: 'customers',
                columns: [{ name: 'user_id', value: 'user_id' }],
                joins: [],
                where: [
                  { column_name: 'business_entity_id', operator: :eq, value: ['be1'] },
                  { column_name: 'user_id', operator: :not_null, value: nil },
                ],
              },
              {
                from: 'staff',
                columns: [{ name: 'user_id', value: 'user_id' }],
                joins: [],
                where: [
                  { column_name: 'business_entity_id', operator: :eq, value: ['be1'] },
                  { column_name: 'user_id', operator: :not_null, value: nil },
                ],
              },
            ],
          },
        },
      ])
    end

    it 'materializes the UNION id-set as a derived-table JOIN (sqlite)' do
      expect(sqlite_adapter.compile_ast(build('users'))).to eq(
        "SELECT users.id, users.name FROM users JOIN (SELECT DISTINCT exwiw_scope_src_0.user_id AS exwiw_scope_id FROM (SELECT customers.user_id FROM customers WHERE customers.business_entity_id = 'be1' AND customers.user_id IS NOT NULL UNION SELECT staff.user_id FROM staff WHERE staff.business_entity_id = 'be1' AND staff.user_id IS NOT NULL) AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ON users.id = exwiw_scope_ids_0.exwiw_scope_id"
      )
    end

    it 'classifies users as :referenced_by and passes validate_scope!' do
      expect(described_class.scope_category('users', table_by_name, dump_target, logger)).to eq(:referenced_by)
      expect {
        described_class.validate_scope!(all_tables, table_by_name, dump_target, logger)
      }.not_to raise_error
    end

    it 'cascades to a satellite that belongs_to users, with no config of its own' do
      expect(sqlite_adapter.compile_ast(build('end_users'))).to eq(
        "SELECT end_users.id, end_users.nickname FROM end_users JOIN (SELECT DISTINCT exwiw_scope_src_0.id AS exwiw_scope_id FROM (SELECT users.id FROM users JOIN (SELECT DISTINCT exwiw_scope_src_0.user_id AS exwiw_scope_id FROM (SELECT customers.user_id FROM customers WHERE customers.business_entity_id = 'be1' AND customers.user_id IS NOT NULL UNION SELECT staff.user_id FROM staff WHERE staff.business_entity_id = 'be1' AND staff.user_id IS NOT NULL) AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ON users.id = exwiw_scope_ids_0.exwiw_scope_id) AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ON end_users.id = exwiw_scope_ids_0.exwiw_scope_id"
      )
    end

    context 'when a via arm references an unknown table' do
      let(:reverse_scope_via) do
        [
          { table: 'customers', column: 'user_id' },
          { table: 'ghosts', column: 'user_id' },
        ]
      end

      it 'skips the unknown arm with a warning and unions the rest' do
        expect(sqlite_adapter.compile_ast(build('users'))).to eq(
          "SELECT users.id, users.name FROM users JOIN (SELECT DISTINCT exwiw_scope_src_0.user_id AS exwiw_scope_id FROM (SELECT customers.user_id FROM customers WHERE customers.business_entity_id = 'be1' AND customers.user_id IS NOT NULL) AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ON users.id = exwiw_scope_ids_0.exwiw_scope_id"
        )
        expect(log_output.string).to include("references unknown table 'ghosts'")
      end
    end

    context 'when a via arm references a table that is not scoped (would union all rows back)' do
      # `audit_logs` is scope_exempt (intentional full dump), so its scoped query
      # is unconstrained — including it would project every user_id and defeat
      # the prune. The arm must be dropped, not silently widen the dump.
      let(:audit_logs) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'audit_logs', primary_key: 'id', scope_exempt: true, belongs_tos: [],
          columns: [{ name: 'id' }, { name: 'user_id' }]
        )
      end
      let(:all_tables) { [users, customers, staff, end_users, audit_logs, schema_migrations] }
      let(:reverse_scope_via) do
        [
          { table: 'customers', column: 'user_id' },
          { table: 'audit_logs', column: 'user_id' },
        ]
      end

      it 'skips the unconstrained arm with a warning and unions the rest' do
        expect(sqlite_adapter.compile_ast(build('users'))).to eq(
          "SELECT users.id, users.name FROM users JOIN (SELECT DISTINCT exwiw_scope_src_0.user_id AS exwiw_scope_id FROM (SELECT customers.user_id FROM customers WHERE customers.business_entity_id = 'be1' AND customers.user_id IS NOT NULL) AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ON users.id = exwiw_scope_ids_0.exwiw_scope_id"
        )
        expect(log_output.string).to include("arm 'audit_logs.user_id' is not scoped")
      end
    end

    context 'when every via arm is dropped' do
      let(:reverse_scope_via) { [{ table: 'ghosts', column: 'user_id' }] }

      it 'leaves users unscopable so the top-level build raises' do
        expect { build('users') }.to raise_error(ArgumentError, /cannot be scoped/)
      end
    end

    context 'when a via referencer is scoped through a JOIN (via_path)' do
      # `reservations` carries no scope column; it reaches the scope through
      # belongs_to shops, which does. The arm must carry that JOIN and apply the
      # scope filter on the joined ancestor.
      let(:reverse_scope_via) { [{ table: 'reservations', column: 'user_id' }] }
      let(:reservations) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'reservations', primary_key: 'id',
          belongs_tos: [
            { table_name: 'shops', foreign_key: 'shop_id' },
            { table_name: 'users', foreign_key: 'user_id' },
          ],
          columns: [{ name: 'id' }, { name: 'shop_id' }, { name: 'user_id' }]
        )
      end
      let(:shops) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'shops', primary_key: 'id', belongs_tos: [],
          columns: [{ name: 'id' }, { name: 'business_entity_id' }]
        )
      end
      let(:all_tables) { [users, reservations, shops, schema_migrations] }

      it 'projects the arm with its JOIN to the scoped ancestor' do
        expect(sqlite_adapter.compile_ast(build('users'))).to eq(
          "SELECT users.id, users.name FROM users JOIN (SELECT DISTINCT exwiw_scope_src_0.user_id AS exwiw_scope_id FROM (SELECT reservations.user_id FROM reservations JOIN shops ON reservations.shop_id = shops.id AND shops.business_entity_id = 'be1' WHERE reservations.user_id IS NOT NULL) AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ON users.id = exwiw_scope_ids_0.exwiw_scope_id"
        )
      end
    end

    context 'when a via referencer carries a filter' do
      # The referencer's own filter (e.g. a soft-delete guard) rides along in the
      # arm, with the appended IS NOT NULL last.
      let(:reverse_scope_via) { [{ table: 'customers', column: 'user_id' }] }
      let(:customers) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'customers', primary_key: 'id', filter: 'customers.deleted_at IS NULL',
          belongs_tos: [{ table_name: 'users', foreign_key: 'user_id' }],
          columns: [{ name: 'id' }, { name: 'business_entity_id' }, { name: 'user_id' }]
        )
      end
      let(:all_tables) { [users, customers, schema_migrations] }

      it 'keeps the referencer filter, with IS NOT NULL appended last' do
        expect(sqlite_adapter.compile_ast(build('users'))).to eq(
          "SELECT users.id, users.name FROM users JOIN (SELECT DISTINCT exwiw_scope_src_0.user_id AS exwiw_scope_id FROM (SELECT customers.user_id FROM customers WHERE customers.business_entity_id = 'be1' AND (customers.deleted_at IS NULL\n) AND customers.user_id IS NOT NULL) AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ON users.id = exwiw_scope_ids_0.exwiw_scope_id"
        )
      end
    end

    context 'in single-target mode' do
      # reverse_scope also works when anchoring on a named target rather than a
      # scope column: each arm reuses the referencer's target-scoped query.
      let(:dump_target) { Exwiw::DumpTarget.new(table_name: 'business_entities', ids: [1]) }
      let(:customers) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'customers', primary_key: 'id',
          belongs_tos: [
            { table_name: 'users', foreign_key: 'user_id' },
            { table_name: 'business_entities', foreign_key: 'business_entity_id' },
          ],
          columns: [{ name: 'id' }, { name: 'business_entity_id' }, { name: 'user_id' }]
        )
      end
      let(:staff) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'staff', primary_key: 'id',
          belongs_tos: [
            { table_name: 'users', foreign_key: 'user_id' },
            { table_name: 'business_entities', foreign_key: 'business_entity_id' },
          ],
          columns: [{ name: 'id' }, { name: 'business_entity_id' }, { name: 'user_id' }]
        )
      end
      let(:business_entities) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'business_entities', primary_key: 'id', belongs_tos: [],
          columns: [{ name: 'id' }, { name: 'name' }]
        )
      end
      let(:all_tables) { [users, customers, staff, end_users, business_entities] }

      it 'unions each referencer constrained by the foreign key to the target' do
        expect(sqlite_adapter.compile_ast(build('users'))).to eq(
          "SELECT users.id, users.name FROM users JOIN (SELECT DISTINCT exwiw_scope_src_0.user_id AS exwiw_scope_id FROM (SELECT customers.user_id FROM customers WHERE customers.business_entity_id = 1 AND customers.user_id IS NOT NULL UNION SELECT staff.user_id FROM staff WHERE staff.business_entity_id = 1 AND staff.user_id IS NOT NULL) AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ON users.id = exwiw_scope_ids_0.exwiw_scope_id"
        )
      end

      it 'cascades to a satellite that belongs_to the reverse-scoped hub' do
        ast = build('end_users')
        expect(ast.where_clauses).not_to eq([])
        expect(sqlite_adapter.compile_ast(ast)).to eq(
          "SELECT end_users.id, end_users.nickname FROM end_users JOIN (SELECT DISTINCT exwiw_scope_src_0.id AS exwiw_scope_id FROM (SELECT users.id FROM users JOIN (SELECT DISTINCT exwiw_scope_src_0.user_id AS exwiw_scope_id FROM (SELECT customers.user_id FROM customers WHERE customers.business_entity_id = 1 AND customers.user_id IS NOT NULL UNION SELECT staff.user_id FROM staff WHERE staff.business_entity_id = 1 AND staff.user_id IS NOT NULL) AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ON users.id = exwiw_scope_ids_0.exwiw_scope_id) AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ON end_users.id = exwiw_scope_ids_0.exwiw_scope_id"
        )
      end
    end

    context 'when a via referencer is itself scoped only by its own reverse_scope (a declared chain)' do
      # attachments <-(cover/body fk)- documents <-(document_id)- agreements -> the target
      #
      # `documents` is scoped only by its own reverse_scope, so every
      # `attachments` arm used to come out unconstrained and be dropped —
      # silently degrading `attachments` to a full dump in single-target mode.
      let(:dump_target) { Exwiw::DumpTarget.new(table_name: 'business_entities', ids: [1]) }
      let(:business_entities) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'business_entities', primary_key: 'id', belongs_tos: [],
          columns: [{ name: 'id' }]
        )
      end
      let(:agreements) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'agreements', primary_key: 'id',
          belongs_tos: [{ table_name: 'business_entities', foreign_key: 'business_entity_id' }],
          columns: [{ name: 'id' }, { name: 'business_entity_id' }, { name: 'document_id' }]
        )
      end
      let(:documents) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'documents', primary_key: 'id', belongs_tos: [],
          reverse_scope: { via: [{ table: 'agreements', column: 'document_id' }] },
          columns: [{ name: 'id' }, { name: 'cover_attachment_id' }, { name: 'body_attachment_id' }]
        )
      end
      let(:attachments) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'attachments', primary_key: 'id', belongs_tos: [],
          reverse_scope: {
            via: [
              { table: 'documents', column: 'cover_attachment_id' },
              { table: 'documents', column: 'body_attachment_id' },
            ],
          },
          columns: [{ name: 'id' }, { name: 'name' }]
        )
      end
      let(:all_tables) { [business_entities, agreements, documents, attachments, schema_migrations] }

      it 'nests each arm on the referencer query resolved through ITS reverse_scope' do
        expect(sqlite_adapter.compile_ast(build('attachments'))).to eq(
          'SELECT attachments.id, attachments.name FROM attachments ' \
            'JOIN (SELECT DISTINCT exwiw_scope_src_0.cover_attachment_id AS exwiw_scope_id FROM (' \
            'SELECT documents.cover_attachment_id FROM documents ' \
            'JOIN (SELECT DISTINCT exwiw_scope_src_0.document_id AS exwiw_scope_id FROM (' \
            'SELECT agreements.document_id FROM agreements WHERE agreements.business_entity_id = 1 AND agreements.document_id IS NOT NULL' \
            ') AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ON documents.id = exwiw_scope_ids_0.exwiw_scope_id ' \
            'WHERE documents.cover_attachment_id IS NOT NULL ' \
            'UNION ' \
            'SELECT documents.body_attachment_id FROM documents ' \
            'JOIN (SELECT DISTINCT exwiw_scope_src_0.document_id AS exwiw_scope_id FROM (' \
            'SELECT agreements.document_id FROM agreements WHERE agreements.business_entity_id = 1 AND agreements.document_id IS NOT NULL' \
            ') AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ON documents.id = exwiw_scope_ids_0.exwiw_scope_id ' \
            'WHERE documents.body_attachment_id IS NOT NULL' \
            ') AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ON attachments.id = exwiw_scope_ids_0.exwiw_scope_id'
        )
        expect(log_output.string).not_to include('is not scoped')
      end

      it 'still resolves the chain in scope-column mode' do
        scope_target = Exwiw::DumpTarget.new(ids: ['be1'], scope_column: 'business_entity_id')
        ast = described_class.run('attachments', table_by_name, scope_target, logger)

        expect(ast.where_clauses.size).to eq(1)
        union = ast.where_clauses.first.to_h.fetch(:value).fetch(:union)
        expect(union.size).to eq(2)
        expect(union.map { |arm| arm.fetch(:columns).first.fetch(:name) })
          .to eq(%w[cover_attachment_id body_attachment_id])
        expect(described_class.scope_category('attachments', table_by_name, scope_target, logger)).to eq(:referenced_by)
      end
    end

    context 'when the automatic detection has a sibling referencer that is reverse_scope-only' do
      # `hub` is scoped by the automatic detection through `c1`; its other
      # referencer `c2` is scoped only by c2's own reverse_scope. If the
      # detection's child builds resolved that declaration, the candidate count
      # would flip from one to two and bail `hub` into a silent full dump.
      let(:dump_target) { Exwiw::DumpTarget.new(table_name: 'business_entities', ids: [1]) }
      let(:business_entities) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'business_entities', primary_key: 'id', belongs_tos: [],
          columns: [{ name: 'id' }]
        )
      end
      let(:hub) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'hub', primary_key: 'id', belongs_tos: [],
          columns: [{ name: 'id' }]
        )
      end
      let(:c1) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'c1', primary_key: 'id',
          belongs_tos: [
            { table_name: 'business_entities', foreign_key: 'business_entity_id' },
            { table_name: 'hub', foreign_key: 'hub_id' },
          ],
          columns: [{ name: 'id' }, { name: 'business_entity_id' }, { name: 'hub_id' }]
        )
      end
      let(:c2) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'c2', primary_key: 'id',
          belongs_tos: [{ table_name: 'hub', foreign_key: 'hub_id' }],
          reverse_scope: { via: [{ table: 'r2', column: 'c2_id' }] },
          columns: [{ name: 'id' }, { name: 'hub_id' }]
        )
      end
      let(:r2) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'r2', primary_key: 'id',
          belongs_tos: [{ table_name: 'business_entities', foreign_key: 'business_entity_id' }],
          columns: [{ name: 'id' }, { name: 'business_entity_id' }, { name: 'c2_id' }]
        )
      end
      let(:all_tables) { [business_entities, hub, c1, c2, r2, schema_migrations] }

      it 'keeps hub scoped through the single auto-detected referencer' do
        ast = build('hub')
        expect(ast.where_clauses.size).to eq(1)
        clause = ast.where_clauses.first.to_h
        expect(clause.dig(:value, :query, :from)).to eq('c1')
        expect(log_output.string).not_to include('multiple constrained tables')
      end

      it 'still classifies hub as :referenced_by in scope-column mode' do
        scope_target = Exwiw::DumpTarget.new(ids: ['be1'], scope_column: 'business_entity_id')
        expect(described_class.scope_category('hub', table_by_name, scope_target, logger)).to eq(:referenced_by)
      end
    end

    context 'when multiple constrained referencers leave a table to the auto-detection' do
      # Two directly-scoped children reference `hub`; the detection cannot pick
      # one, and in single-target mode the table is dumped in full — loudly.
      let(:dump_target) { Exwiw::DumpTarget.new(table_name: 'business_entities', ids: [1]) }
      let(:business_entities) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'business_entities', primary_key: 'id', belongs_tos: [],
          columns: [{ name: 'id' }]
        )
      end
      let(:hub) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'hub', primary_key: 'id', belongs_tos: [],
          columns: [{ name: 'id' }]
        )
      end
      def child(name)
        Exwiw::TableConfig.from_symbol_keys(
          name: name, primary_key: 'id',
          belongs_tos: [
            { table_name: 'business_entities', foreign_key: 'business_entity_id' },
            { table_name: 'hub', foreign_key: 'hub_id' },
          ],
          columns: [{ name: 'id' }, { name: 'business_entity_id' }, { name: 'hub_id' }]
        )
      end
      let(:all_tables) { [business_entities, hub, child('c1'), child('c2'), schema_migrations] }

      it 'warns that the table is dumped in full and suggests reverse_scope' do
        ast = build('hub')
        expect(ast.where_clauses).to eq([])
        expect(log_output.string)
          .to include('hub is referenced by multiple constrained tables (c1, c2)')
          .and include('Declare `reverse_scope`')
      end

      context 'in scope-column mode' do
        # The identical ambiguity aborts in the pre-flight there — the message
        # operators actually read — so it must carry the same precise remedy.
        let(:dump_target) { Exwiw::DumpTarget.new(ids: ['be1'], scope_column: 'business_entity_id') }

        it 'names the referencers and suggests reverse_scope in the pre-flight abort' do
          expect {
            described_class.validate_scope!(all_tables, table_by_name, dump_target, logger)
          }.to raise_error(
            ArgumentError,
            /hub \(referenced by multiple constrained tables: c1, c2 — declaring `reverse_scope`/
          )
        end

        it 'carries the same hint on the direct build raise (pre-flight skipped)' do
          expect { build('hub') }.to raise_error(
            ArgumentError,
            /referenced by multiple constrained tables \(c1, c2\).*`reverse_scope`/m
          )
        end
      end

      context 'but the forward cascade rescues the table' do
        # Only the outcome matters: the cascade scopes hub after the detection
        # steps aside, and a healthy config must not warn.
        let(:owners) do
          Exwiw::TableConfig.from_symbol_keys(
            name: 'owners', primary_key: 'id', belongs_tos: [],
            reverse_scope: { via: [{ table: 'owner_grants', column: 'owner_id' }] },
            columns: [{ name: 'id' }]
          )
        end
        let(:owner_grants) do
          Exwiw::TableConfig.from_symbol_keys(
            name: 'owner_grants', primary_key: 'id',
            belongs_tos: [{ table_name: 'business_entities', foreign_key: 'business_entity_id' }],
            columns: [{ name: 'id' }, { name: 'business_entity_id' }, { name: 'owner_id' }]
          )
        end
        let(:hub) do
          Exwiw::TableConfig.from_symbol_keys(
            name: 'hub', primary_key: 'id',
            belongs_tos: [{ table_name: 'owners', foreign_key: 'owner_id' }],
            columns: [{ name: 'id' }, { name: 'owner_id' }]
          )
        end
        let(:all_tables) do
          [business_entities, owners, owner_grants, hub, child('c1'), child('c2'), schema_migrations]
        end

        it 'stays quiet' do
          ast = build('hub')
          expect(ast.where_clauses.size).to eq(1)
          expect(log_output.string).not_to include('multiple constrained tables')
        end
      end
    end

    context 'when declarations chain deeper than the intended shape' do
      # A chain of four declarations gets flagged (SQL size is exponential in
      # chain depth).
      let(:dump_target) { Exwiw::DumpTarget.new(ids: ['be1'], scope_column: 'business_entity_id') }
      let(:base) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'base', primary_key: 'id', belongs_tos: [],
          columns: [{ name: 'id' }, { name: 'business_entity_id' }, { name: 'a1_id' }]
        )
      end
      def chained(name, via, extra_columns: [])
        Exwiw::TableConfig.from_symbol_keys(
          name: name, primary_key: 'id', belongs_tos: [],
          reverse_scope: { via: via },
          columns: [{ name: 'id' }, { name: "#{name.succ}_id" }, *extra_columns]
        )
      end
      # a4 reaches a3 through two arms, so every level below is rebuilt once per
      # arm — the shape that would repeat the depth warning without dedup.
      let(:all_tables) do
        [
          base,
          chained('a1', [{ table: 'base', column: 'a1_id' }]),
          chained('a2', [{ table: 'a1', column: 'a2_id' }]),
          chained('a3', [{ table: 'a2', column: 'a3_id' }], extra_columns: [{ name: 'a4_alt_id' }]),
          chained('a4', [{ table: 'a3', column: 'a4_id' }, { table: 'a3', column: 'a4_alt_id' }]),
          schema_migrations,
        ]
      end

      it 'resolves the whole chain but warns about the depth exactly once' do
        ast = build('a4')
        expect(ast.where_clauses.size).to eq(1)
        expect(log_output.string).to include('a4 -> a3 -> a2 -> a1')
        expect(log_output.string.scan('a1.reverse_scope is nested 4 declarations deep').size).to eq(1)
      end
    end

    context 'when two declared reverse_scopes form a cycle' do
      # hub_x is declared as scoped by hub_y and hub_y by hub_x, with no real
      # scope anywhere in the loop; the cycle must be cut, not recursed.
      let(:hub_x) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'hub_x', primary_key: 'id', belongs_tos: [],
          reverse_scope: { via: [{ table: 'hub_y', column: 'x_id' }] },
          columns: [{ name: 'id' }, { name: 'y_id' }]
        )
      end
      let(:hub_y) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'hub_y', primary_key: 'id', belongs_tos: [],
          reverse_scope: { via: [{ table: 'hub_x', column: 'y_id' }] },
          columns: [{ name: 'id' }, { name: 'x_id' }]
        )
      end
      let(:all_tables) { [hub_x, hub_y, schema_migrations] }

      it 'terminates and leaves both unscopable' do
        expect { build('hub_x') }.to raise_error(ArgumentError, /cannot be scoped/)
        expect(log_output.string).to include("arm 'hub_y.x_id' is not scoped")
      end
    end

    def sqlite_adapter
      Exwiw::Adapter::SqliteAdapter.new(
        Exwiw::ConnectionConfig.new(
          adapter: 'sqlite', database_name: 'tmp/test.sqlite3',
          host: nil, port: nil, user: nil, password: nil
        ),
        logger,
      )
    end

    context 'when reverse_scope.column names a non-primary-key column' do
      let(:rate_cards) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'rate_cards', primary_key: 'id', belongs_tos: [],
          reverse_scope: { column: 'code', via: [{ table: 'contracts', column: 'rate_code' }] },
          columns: [{ name: 'id' }, { name: 'code' }, { name: 'percentage' }]
        )
      end
      let(:contracts) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'contracts', primary_key: 'id', belongs_tos: [],
          columns: [{ name: 'id' }, { name: 'business_entity_id' }, { name: 'rate_code' }]
        )
      end
      let(:all_tables) { [users, customers, staff, end_users, rate_cards, contracts, schema_migrations] }

      it 'matches the arm union against that column instead of the primary key' do
        ast = build('rate_cards')
        expect(ast.where_clauses.map(&:column_name)).to eq(['code'])
        expect(sqlite_adapter.compile_ast(ast)).to eq(
          "SELECT rate_cards.id, rate_cards.code, rate_cards.percentage FROM rate_cards JOIN (SELECT DISTINCT exwiw_scope_src_0.rate_code AS exwiw_scope_id FROM (SELECT contracts.rate_code FROM contracts WHERE contracts.business_entity_id = 'be1' AND contracts.rate_code IS NOT NULL) AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ON rate_cards.code = exwiw_scope_ids_0.exwiw_scope_id"
        )
      end

      it 'classifies the table as :referenced_by and passes validate_scope!' do
        expect(described_class.scope_category('rate_cards', table_by_name, dump_target, logger)).to eq(:referenced_by)
        expect {
          described_class.validate_scope!(all_tables, table_by_name, dump_target, logger)
        }.not_to raise_error
      end
    end
  end

  describe 'multi-hop forward scope cascade (via_scoped_parent)' do
    # `companies` carries no scope column and has no belongs_to of its own; it is
    # scoped via reverse_scope (the scoped `memberships` point at it). Three
    # tables then hang off it through a chain of belongs_to hops:
    #
    #   companies (reverse_scope) <- teams <- projects <- tasks
    #
    # Each link is scoped by constraining it to its parent's in-scope ids, and
    # the parent is itself scoped the same way — so the rescue must recurse the
    # whole chain rather than dying after a single forward hop.
    let(:logger) { Logger.new(nil) }
    let(:dump_target) { Exwiw::DumpTarget.new(ids: ['t1'], scope_column: 'tenant_id') }

    let(:companies) do
      Exwiw::TableConfig.from_symbol_keys(
        name: 'companies', primary_key: 'id', belongs_tos: [],
        reverse_scope: { via: [{ table: 'memberships', column: 'company_id' }] },
        columns: [{ name: 'id' }, { name: 'name' }]
      )
    end
    let(:memberships) do
      Exwiw::TableConfig.from_symbol_keys(
        name: 'memberships', primary_key: 'id',
        belongs_tos: [{ table_name: 'companies', foreign_key: 'company_id' }],
        columns: [{ name: 'id' }, { name: 'company_id' }, { name: 'tenant_id' }]
      )
    end
    let(:teams) do
      Exwiw::TableConfig.from_symbol_keys(
        name: 'teams', primary_key: 'id',
        belongs_tos: [{ table_name: 'companies', foreign_key: 'company_id' }],
        columns: [{ name: 'id' }, { name: 'company_id' }, { name: 'label' }]
      )
    end
    let(:projects) do
      Exwiw::TableConfig.from_symbol_keys(
        name: 'projects', primary_key: 'id',
        belongs_tos: [{ table_name: 'teams', foreign_key: 'team_id' }],
        columns: [{ name: 'id' }, { name: 'team_id' }, { name: 'name' }]
      )
    end
    let(:tasks) do
      Exwiw::TableConfig.from_symbol_keys(
        name: 'tasks', primary_key: 'id',
        belongs_tos: [{ table_name: 'projects', foreign_key: 'project_id' }],
        columns: [{ name: 'id' }, { name: 'project_id' }, { name: 'title' }]
      )
    end
    let(:schema_migrations) do
      Exwiw::TableConfig.from_symbol_keys(name: 'schema_migrations', type: 'rails_managed_schema_migrations')
    end

    let(:all_tables) { [companies, memberships, teams, projects, tasks, schema_migrations] }
    let(:table_by_name) { all_tables.each_with_object({}) { |t, h| h[t.name] = t } }

    def build(name)
      described_class.run(name, table_by_name, dump_target, logger)
    end

    it 'classifies every hop below the reverse-scoped table as :via_scoped_parent' do
      expect(described_class.scope_category('companies', table_by_name, dump_target, logger)).to eq(:referenced_by)
      expect(described_class.scope_category('teams', table_by_name, dump_target, logger)).to eq(:via_scoped_parent)
      expect(described_class.scope_category('projects', table_by_name, dump_target, logger)).to eq(:via_scoped_parent)
      expect(described_class.scope_category('tasks', table_by_name, dump_target, logger)).to eq(:via_scoped_parent)
    end

    it 'no longer leaves the deep hops unscopable, so validate_scope! passes' do
      expect {
        described_class.validate_scope!(all_tables, table_by_name, dump_target, logger)
      }.not_to raise_error
    end

    it 'nests the second hop one level below the reverse_scope UNION (sqlite)' do
      expect(sqlite_adapter.compile_ast(build('projects'))).to eq(
        "SELECT projects.id, projects.team_id, projects.name FROM projects JOIN (SELECT DISTINCT exwiw_scope_src_0.id AS exwiw_scope_id FROM (SELECT teams.id FROM teams JOIN (SELECT DISTINCT exwiw_scope_src_0.id AS exwiw_scope_id FROM (SELECT companies.id FROM companies JOIN (SELECT DISTINCT exwiw_scope_src_0.company_id AS exwiw_scope_id FROM (SELECT memberships.company_id FROM memberships WHERE memberships.tenant_id = 't1' AND memberships.company_id IS NOT NULL) AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ON companies.id = exwiw_scope_ids_0.exwiw_scope_id) AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ON teams.company_id = exwiw_scope_ids_0.exwiw_scope_id) AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ON projects.team_id = exwiw_scope_ids_0.exwiw_scope_id"
      )
    end

    it 'nests every hop for the deepest table (sqlite)' do
      expect(sqlite_adapter.compile_ast(build('tasks'))).to eq(
        "SELECT tasks.id, tasks.project_id, tasks.title FROM tasks JOIN (SELECT DISTINCT exwiw_scope_src_0.id AS exwiw_scope_id FROM (SELECT projects.id FROM projects JOIN (SELECT DISTINCT exwiw_scope_src_0.id AS exwiw_scope_id FROM (SELECT teams.id FROM teams JOIN (SELECT DISTINCT exwiw_scope_src_0.id AS exwiw_scope_id FROM (SELECT companies.id FROM companies JOIN (SELECT DISTINCT exwiw_scope_src_0.company_id AS exwiw_scope_id FROM (SELECT memberships.company_id FROM memberships WHERE memberships.tenant_id = 't1' AND memberships.company_id IS NOT NULL) AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ON companies.id = exwiw_scope_ids_0.exwiw_scope_id) AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ON teams.company_id = exwiw_scope_ids_0.exwiw_scope_id) AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ON projects.team_id = exwiw_scope_ids_0.exwiw_scope_id) AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ON tasks.project_id = exwiw_scope_ids_0.exwiw_scope_id"
      )
    end

    context 'a belongs_to cycle (a -> b -> a) with no other scope' do
      # Neither table carries a scope column, reverse_scope, or a path to one;
      # they only point at each other. The cascade must terminate on the cycle
      # rather than recursing forever.
      let(:node_x) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'node_x', primary_key: 'id',
          belongs_tos: [{ table_name: 'node_y', foreign_key: 'y_id' }],
          columns: [{ name: 'id' }, { name: 'y_id' }]
        )
      end
      let(:node_y) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'node_y', primary_key: 'id',
          belongs_tos: [{ table_name: 'node_x', foreign_key: 'x_id' }],
          columns: [{ name: 'id' }, { name: 'x_id' }]
        )
      end
      let(:all_tables) { [node_x, node_y, schema_migrations] }

      it 'classifies both members :unscopable without looping' do
        expect(described_class.scope_category('node_x', table_by_name, dump_target, logger)).to eq(:unscopable)
        expect(described_class.scope_category('node_y', table_by_name, dump_target, logger)).to eq(:unscopable)
      end
    end

    context 'a table with two scopable belongs_to parents' do
      # Each hub is scoped via its own reverse_scope (so neither is directly
      # scoped and via_path cannot terminate on it), and `child` belongs_to both.
      # The forward rescue only supports a single unambiguous parent, so it bails
      # rather than guessing which parent's ids to constrain on.
      let(:hub_a) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'hub_a', primary_key: 'id', belongs_tos: [],
          reverse_scope: { via: [{ table: 'ref_a', column: 'hub_a_id' }] },
          columns: [{ name: 'id' }]
        )
      end
      let(:ref_a) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'ref_a', primary_key: 'id',
          belongs_tos: [{ table_name: 'hub_a', foreign_key: 'hub_a_id' }],
          columns: [{ name: 'id' }, { name: 'hub_a_id' }, { name: 'tenant_id' }]
        )
      end
      let(:hub_b) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'hub_b', primary_key: 'id', belongs_tos: [],
          reverse_scope: { via: [{ table: 'ref_b', column: 'hub_b_id' }] },
          columns: [{ name: 'id' }]
        )
      end
      let(:ref_b) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'ref_b', primary_key: 'id',
          belongs_tos: [{ table_name: 'hub_b', foreign_key: 'hub_b_id' }],
          columns: [{ name: 'id' }, { name: 'hub_b_id' }, { name: 'tenant_id' }]
        )
      end
      let(:child) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'child', primary_key: 'id',
          belongs_tos: [
            { table_name: 'hub_a', foreign_key: 'hub_a_id' },
            { table_name: 'hub_b', foreign_key: 'hub_b_id' },
          ],
          columns: [{ name: 'id' }, { name: 'hub_a_id' }, { name: 'hub_b_id' }]
        )
      end
      let(:all_tables) { [hub_a, ref_a, hub_b, ref_b, child, schema_migrations] }

      it 'stays :unscopable rather than picking an ambiguous parent' do
        expect(described_class.scope_category('child', table_by_name, dump_target, logger)).to eq(:unscopable)
      end
    end

    def sqlite_adapter
      Exwiw::Adapter::SqliteAdapter.new(
        Exwiw::ConnectionConfig.new(
          adapter: 'sqlite', database_name: 'tmp/test.sqlite3',
          host: nil, port: nil, user: nil, password: nil
        ),
        logger,
      )
    end
  end

  describe 'self-referencing belongs_to (ancestors of a tree table)' do
    # categories form a tree through parent_id and are narrowed by the tenant's products.
    let(:logger) { Logger.new(nil) }
    let(:dump_target) { Exwiw::DumpTarget.new(ids: ['t1'], scope_column: 'tenant_id') }

    let(:categories) do
      Exwiw::TableConfig.from_symbol_keys(
        name: 'categories', primary_key: 'id',
        belongs_tos: [
          { table_name: 'categories', foreign_key: 'parent_id' },
          { table_name: 'icons', foreign_key: 'icon_id' },
        ],
        reverse_scope: { via: [{ table: 'products', column: 'category_id' }] },
        columns: [{ name: 'id' }, { name: 'parent_id' }, { name: 'icon_id' }, { name: 'name' }]
      )
    end
    let(:products) do
      Exwiw::TableConfig.from_symbol_keys(
        name: 'products', primary_key: 'id',
        belongs_tos: [{ table_name: 'categories', foreign_key: 'category_id' }],
        columns: [{ name: 'id' }, { name: 'tenant_id' }, { name: 'category_id' }]
      )
    end
    let(:category_notes) do
      Exwiw::TableConfig.from_symbol_keys(
        name: 'category_notes', primary_key: 'id',
        belongs_tos: [{ table_name: 'categories', foreign_key: 'category_id' }],
        columns: [{ name: 'id' }, { name: 'category_id' }, { name: 'body' }]
      )
    end
    let(:icons) do
      Exwiw::TableConfig.from_symbol_keys(
        name: 'icons', primary_key: 'id', belongs_tos: [],
        reverse_scope: { via: [{ table: 'categories', column: 'icon_id' }] },
        columns: [{ name: 'id' }, { name: 'url' }]
      )
    end
    let(:all_tables) { [categories, products, category_notes, icons] }
    let(:table_by_name) { all_tables.each_with_object({}) { |t, h| h[t.name] = t } }

    let(:products_ids_join) do
      "JOIN (SELECT DISTINCT exwiw_scope_src_0.category_id AS exwiw_scope_id FROM (" \
        "SELECT products.category_id FROM products WHERE products.tenant_id = 't1' AND products.category_id IS NOT NULL" \
        ") AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ON categories.id = exwiw_scope_ids_0.exwiw_scope_id"
    end
    let(:categories_with_ancestors_join) do
      "JOIN (SELECT DISTINCT exwiw_scope_src_0.id AS exwiw_scope_id FROM (" \
        "WITH RECURSIVE exwiw_ancestors (id, parent_id) AS (" \
        "SELECT categories.id, categories.parent_id FROM categories #{products_ids_join} " \
        "UNION SELECT categories.id, categories.parent_id FROM categories " \
        "JOIN exwiw_ancestors ON categories.id = exwiw_ancestors.parent_id" \
        ") SELECT exwiw_ancestors.id FROM exwiw_ancestors" \
        ") AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ON categories.id = exwiw_scope_ids_0.exwiw_scope_id"
    end

    def build(name)
      described_class.run(name, table_by_name, dump_target, logger)
    end

    it 'widens the reverse-scoped categories to their ancestors (sqlite)' do
      expect(sqlite_adapter.compile_ast(build('categories'))).to eq(
        "SELECT categories.id, categories.parent_id, categories.icon_id, categories.name FROM categories " \
          "#{categories_with_ancestors_join}"
      )
    end

    it 'narrows a child by the categories including the ancestors (sqlite)' do
      expect(sqlite_adapter.compile_ast(build('category_notes'))).to eq(
        "SELECT category_notes.id, category_notes.category_id, category_notes.body FROM category_notes " \
          "JOIN (SELECT DISTINCT exwiw_scope_src_0.id AS exwiw_scope_id FROM (" \
          "SELECT categories.id FROM categories #{categories_with_ancestors_join}" \
          ") AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ON category_notes.category_id = exwiw_scope_ids_0.exwiw_scope_id"
      )
    end

    it 'narrows a table the categories point at by the categories including the ancestors' do
      icons_arm = build('icons').where_clauses.first.value.queries.first

      expect(icons_arm.from_table_name).to eq('categories')
      expect(icons_arm.where_clauses.map { |clause| clause.value.class }).to eq([
        Exwiw::QueryAst::RecursiveAncestorSubquery,
        NilClass,
      ])
    end

    context 'when the categories are the dump target itself' do
      let(:dump_target) { Exwiw::DumpTarget.new(table_name: 'categories', ids: [3]) }

      it 'widens the requested categories to their ancestors, and narrows their notes by them' do
        expect(build('category_notes').where_clauses.first.value.query.where_clauses.map { |clause| clause.value.class })
          .to eq([Exwiw::QueryAst::RecursiveAncestorSubquery])
        expect(build('categories').where_clauses.map(&:to_h)).to eq([
          {
            column_name: 'id',
            operator: :in_subquery,
            value: {
              ancestors_of: {
                from: 'categories',
                columns: [{ name: 'id', value: 'id' }, { name: 'parent_id', value: 'parent_id' }],
                joins: [],
                where: [{ column_name: 'id', operator: :eq, value: [3] }],
              },
              table_name: 'categories',
              primary_key: 'id',
              links: [{ foreign_key: 'parent_id', references: nil }],
            },
          },
        ])
      end
    end

    context 'when the categories reach the scope through a belongs_to of their own' do
      let(:categories) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'categories', primary_key: 'id', filter: 'categories.active = 1',
          belongs_tos: [
            { table_name: 'categories', foreign_key: 'parent_id' },
            { table_name: 'merchants', foreign_key: 'merchant_id' },
          ],
          columns: [{ name: 'id' }, { name: 'parent_id' }, { name: 'merchant_id' }, { name: 'active' }]
        )
      end
      let(:merchants) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'merchants', primary_key: 'id', belongs_tos: [],
          columns: [{ name: 'id' }, { name: 'tenant_id' }]
        )
      end
      let(:all_tables) { [categories, merchants, category_notes] }

      # A JOIN through categories would apply their own merchant and filter
      # conditions, which the ancestors are exempt from.
      def expect_notes_narrowed_by_categories_with_ancestors
        sql = sqlite_adapter.compile_ast(build('category_notes'))

        expect(sql).not_to include('JOIN categories ON category_notes.category_id')
        expect(sql).to include('WITH RECURSIVE exwiw_ancestors')
      end

      it 'narrows the notes by the categories including the ancestors' do
        expect_notes_narrowed_by_categories_with_ancestors
      end

      context 'in single-target mode' do
        let(:dump_target) { Exwiw::DumpTarget.new(table_name: 'merchants', ids: [1]) }

        it 'narrows the notes by the categories including the ancestors' do
          expect_notes_narrowed_by_categories_with_ancestors
        end
      end
    end

    context 'when the tree table is exported in full' do
      let(:categories) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'categories', primary_key: 'id', scope_exempt: true,
          belongs_tos: [{ table_name: 'categories', foreign_key: 'parent_id' }],
          columns: [{ name: 'id' }, { name: 'parent_id' }]
        )
      end

      it 'leaves the query unchanged' do
        expect(sqlite_adapter.compile_ast(build('categories'))).to eq(
          "SELECT categories.id, categories.parent_id FROM categories"
        )
      end
    end

    context 'when the table references itself several times' do
      let(:categories) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'categories', primary_key: 'id',
          belongs_tos: [
            { table_name: 'categories', foreign_key: 'parent_id' },
            { table_name: 'categories', foreign_key: 'merged_into_code', references: 'code' },
            { table_name: 'categories', foreign_key: 'owner_id', foreign_type: 'owner_type', type_value: 'Category' },
          ],
          reverse_scope: { via: [{ table: 'products', column: 'category_id' }] },
          columns: [
            { name: 'id' }, { name: 'code' }, { name: 'parent_id' }, { name: 'merged_into_code' },
            { name: 'owner_type' }, { name: 'owner_id' }
          ]
        )
      end

      it 'follows every non-polymorphic one through the column it references (sqlite)' do
        expect(sqlite_adapter.compile_ast(build('categories'))).to include(
          "WITH RECURSIVE exwiw_ancestors (id, parent_id, merged_into_code) AS (",
          "JOIN exwiw_ancestors ON categories.id = exwiw_ancestors.parent_id " \
            "OR categories.code = exwiw_ancestors.merged_into_code)"
        )
      end
    end

    def sqlite_adapter
      Exwiw::Adapter::SqliteAdapter.new(
        Exwiw::ConnectionConfig.new(
          adapter: 'sqlite', database_name: 'tmp/test.sqlite3',
          host: nil, port: nil, user: nil, password: nil
        ),
        logger,
      )
    end
  end

  describe 'single-target full-dump warning' do
    let(:log_output) { StringIO.new }
    let(:logger) { Logger.new(log_output) }
    let(:dump_target) { Exwiw::DumpTarget.new(table_name: 'business_entities', ids: [1]) }

    let(:business_entities) do
      Exwiw::TableConfig.from_symbol_keys(
        name: 'business_entities', primary_key: 'id', belongs_tos: [],
        columns: [{ name: 'id' }]
      )
    end
    # Two reverse-scoped hubs, each scoped through a referencer that belongs_to
    # the target, and `child` belongs_to both — so the cascade has two scopable
    # parents and cannot disambiguate.
    let(:hub_a) do
      Exwiw::TableConfig.from_symbol_keys(
        name: 'hub_a', primary_key: 'id', belongs_tos: [],
        reverse_scope: { via: [{ table: 'ref_a', column: 'hub_a_id' }] },
        columns: [{ name: 'id' }]
      )
    end
    let(:ref_a) do
      Exwiw::TableConfig.from_symbol_keys(
        name: 'ref_a', primary_key: 'id',
        belongs_tos: [
          { table_name: 'hub_a', foreign_key: 'hub_a_id' },
          { table_name: 'business_entities', foreign_key: 'business_entity_id' },
        ],
        columns: [{ name: 'id' }, { name: 'hub_a_id' }, { name: 'business_entity_id' }]
      )
    end
    let(:hub_b) do
      Exwiw::TableConfig.from_symbol_keys(
        name: 'hub_b', primary_key: 'id', belongs_tos: [],
        reverse_scope: { via: [{ table: 'ref_b', column: 'hub_b_id' }] },
        columns: [{ name: 'id' }]
      )
    end
    let(:ref_b) do
      Exwiw::TableConfig.from_symbol_keys(
        name: 'ref_b', primary_key: 'id',
        belongs_tos: [
          { table_name: 'hub_b', foreign_key: 'hub_b_id' },
          { table_name: 'business_entities', foreign_key: 'business_entity_id' },
        ],
        columns: [{ name: 'id' }, { name: 'hub_b_id' }, { name: 'business_entity_id' }]
      )
    end
    let(:child) do
      Exwiw::TableConfig.from_symbol_keys(
        name: 'child', primary_key: 'id',
        belongs_tos: [
          { table_name: 'hub_a', foreign_key: 'hub_a_id' },
          { table_name: 'hub_b', foreign_key: 'hub_b_id' },
        ],
        columns: [{ name: 'id' }, { name: 'hub_a_id' }, { name: 'hub_b_id' }]
      )
    end
    let(:countries) do
      Exwiw::TableConfig.from_symbol_keys(
        name: 'countries', primary_key: 'id', belongs_tos: [],
        columns: [{ name: 'id' }]
      )
    end
    let(:owner_arm) do
      { table_name: 'hub_a', foreign_key: 'owner_id', foreign_type: 'owner_type', type_value: 'HubA' }
    end
    let(:subject_arm) do
      { table_name: 'hub_b', foreign_key: 'subject_id', foreign_type: 'subject_type', type_value: 'HubB' }
    end
    let(:polymorphic_child) do
      Exwiw::TableConfig.from_symbol_keys(
        name: 'polymorphic_child', primary_key: 'id',
        belongs_tos: [owner_arm, subject_arm],
        columns: [{ name: 'id' }, { name: 'owner_type' }, { name: 'owner_id' }, { name: 'subject_type' }, { name: 'subject_id' }]
      )
    end
    let(:mixed_child) do
      Exwiw::TableConfig.from_symbol_keys(
        name: 'mixed_child', primary_key: 'id',
        belongs_tos: [{ table_name: 'hub_a', foreign_key: 'hub_a_id' }, subject_arm],
        columns: [{ name: 'id' }, { name: 'hub_a_id' }, { name: 'subject_type' }, { name: 'subject_id' }]
      )
    end
    let(:lone_polymorphic_child) do
      Exwiw::TableConfig.from_symbol_keys(
        name: 'lone_polymorphic_child', primary_key: 'id',
        belongs_tos: [owner_arm],
        columns: [{ name: 'id' }, { name: 'owner_type' }, { name: 'owner_id' }]
      )
    end
    # Narrowed only by the automatic referenced_by detection (its single
    # constrained referencer is auto_ref), with no reverse_scope declared.
    let(:auto_hub) do
      Exwiw::TableConfig.from_symbol_keys(
        name: 'auto_hub', primary_key: 'id', belongs_tos: [],
        columns: [{ name: 'id' }]
      )
    end
    let(:auto_ref) do
      Exwiw::TableConfig.from_symbol_keys(
        name: 'auto_ref', primary_key: 'id',
        belongs_tos: [
          { table_name: 'auto_hub', foreign_key: 'auto_hub_id' },
          { table_name: 'business_entities', foreign_key: 'business_entity_id' },
        ],
        columns: [{ name: 'id' }, { name: 'auto_hub_id' }, { name: 'business_entity_id' }]
      )
    end
    let(:auto_polymorphic_child) do
      Exwiw::TableConfig.from_symbol_keys(
        name: 'auto_polymorphic_child', primary_key: 'id',
        belongs_tos: [{ table_name: 'auto_hub', foreign_key: 'owner_id', foreign_type: 'owner_type', type_value: 'AutoHub' }],
        columns: [{ name: 'id' }, { name: 'owner_type' }, { name: 'owner_id' }]
      )
    end
    let(:all_tables) do
      [
        business_entities, hub_a, ref_a, hub_b, ref_b, child, polymorphic_child, mixed_child,
        lone_polymorphic_child, auto_hub, auto_ref, auto_polymorphic_child, countries,
      ]
    end
    let(:table_by_name) { all_tables.each_with_object({}) { |t, h| h[t.name] = t } }

    def build(name)
      described_class.run(name, table_by_name, dump_target, logger)
    end

    it 'warns and dumps in full when a satellite has multiple scopable parents' do
      ast = build('child')
      expect(ast.where_clauses).to eq([])
      expect(ast.join_clauses).to eq([])
      expect(log_output.string).to include('child belongs_to multiple scopable parents')
    end

    it 'warns and dumps in full when two independent polymorphic associations are both scopable' do
      ast = build('polymorphic_child')
      expect(ast.where_clauses).to eq([])
      expect(ast.join_clauses).to eq([])
      expect(log_output.string).to include('polymorphic_child belongs_to multiple scopable parents')
    end

    it 'scopes through a lone polymorphic arm whose target is reverse-scoped' do
      ast = build('lone_polymorphic_child')
      expect(ast.where_clauses.size).to eq(1)
      clause = ast.where_clauses.first
      expect([clause.column_name, clause.operator]).to eq(['id', :in_subquery])
      arm_queries = clause.value.queries
      expect(arm_queries.size).to eq(1)
      expect(arm_queries.first.where_clauses.map(&:column_name)).to eq(%w[owner_id owner_type])
    end

    it 'does not scope through a polymorphic arm whose target is narrowed only by the automatic referenced_by' do
      ast = build('auto_polymorphic_child')
      expect(ast.where_clauses).to eq([])
      expect(ast.join_clauses).to eq([])
    end

    it 'scopes through the plain parent when a polymorphic parent is scopable too' do
      ast = build('mixed_child')
      expect(ast.where_clauses.map(&:column_name)).to eq(['hub_a_id'])
      expect(log_output.string).not_to include('dumped in full')
    end

    it 'does not warn for an unrelated table dumped in full' do
      ast = build('countries')
      expect(ast.where_clauses).to eq([])
      expect(log_output.string).not_to include('dumped in full')
    end
  end

  describe 'batched extraction (batch_scope)' do
    let(:logger) { Logger.new(nil) }
    let(:dump_target) { Exwiw::DumpTarget.new(ids: ['t1'], scope_column: 'tenant_id') }

    # customers carries the scope column; activities reaches it through one hop.
    let(:customers) do
      Exwiw::TableConfig.from_symbol_keys(
        name: 'customers', primary_key: 'id', belongs_tos: [],
        columns: [{ name: 'id' }, { name: 'tenant_id' }]
      )
    end
    let(:activities) do
      Exwiw::TableConfig.from_symbol_keys(
        name: 'activities', primary_key: 'id',
        batch_scope: { table: 'customers', size: 2 },
        belongs_tos: [{ table_name: 'customers', foreign_key: 'customer_id' }],
        columns: [{ name: 'id' }, { name: 'customer_id' }, { name: 'happened_at' }]
      )
    end
    # One hop further down: activity_orders -> activities -> customers.
    let(:activity_orders) do
      Exwiw::TableConfig.from_symbol_keys(
        name: 'activity_orders', primary_key: 'id',
        batch_scope: { table: 'customers' },
        belongs_tos: [{ table_name: 'activities', foreign_key: 'activity_id' }],
        columns: [{ name: 'id' }, { name: 'activity_id' }]
      )
    end
    let(:all_tables) { [customers, activities, activity_orders] }
    let(:table_by_name) { all_tables.each_with_object({}) { |t, h| h[t.name] = t } }

    def build(name, batch_ids: nil)
      described_class.run(name, table_by_name, dump_target, logger, batch_ids: batch_ids)
    end

    def terminus(name)
      described_class.new(name, table_by_name, dump_target, logger).batch_scope_terminus!
    end

    it 'resolves the batch table a single join path terminates at' do
      expect(terminus('activities').name).to eq('customers')
      expect(terminus('activity_orders').name).to eq('customers')
    end

    it 'is nil for a table without batch_scope' do
      expect(terminus('customers')).to be_nil
    end

    it 'replaces the batch table scope filter with that batch ids' do
      ast = build('activities', batch_ids: %w[7 9])
      expect(ast.join_clauses.map(&:to_h)).to eq([
        {
          base_table_name: 'activities',
          foreign_key: 'customer_id',
          join_table_name: 'customers',
          primary_key: 'id',
          where_clauses: [{ column_name: 'id', operator: :eq, value: %w[7 9] }],
        },
      ])
    end

    it 'applies the batch ids at the scope terminus of a multi-hop path' do
      ast = build('activity_orders', batch_ids: %w[7])
      expect(ast.join_clauses.map { |j| [j.join_table_name, j.where_clauses.map(&:to_h)] }).to eq([
        ['activities', []],
        ['customers', [{ column_name: 'id', operator: :eq, value: %w[7] }]],
      ])
    end

    context 'when the batch table is partway along the path' do
      before { activity_orders.batch_scope = Exwiw::BatchScope.from('table' => 'activities') }

      it 'joins only as far as the batch table' do
        expect(terminus('activity_orders').name).to eq('activities')
        expect(sqlite_adapter.compile_ast(build('activity_orders', batch_ids: %w[7 9]))).to eq(
          'SELECT activity_orders.id, activity_orders.activity_id FROM activity_orders ' \
          "JOIN activities ON activity_orders.activity_id = activities.id AND activities.id IN ('7', '9')"
        )
      end

      it 'keeps the whole path and the scope filter when the build is not batched' do
        expect(build('activity_orders').join_clauses.map { |j| [j.join_table_name, j.where_clauses.map(&:to_h)] }).to eq([
          ['activities', []],
          ['customers', [{ column_name: 'tenant_id', operator: :eq, value: ['t1'] }]],
        ])
      end
    end

    it 'keeps the scope filter when the build is not batched' do
      expect(build('activities').join_clauses.first.where_clauses.map(&:to_h)).to eq([
        { column_name: 'tenant_id', operator: :eq, value: ['t1'] },
      ])
    end

    it 'compiles a batch to a bounded id list in place of the scope filter (sqlite)' do
      expect(sqlite_adapter.compile_ast(build('activities', batch_ids: %w[7 9]))).to eq(
        'SELECT activities.id, activities.customer_id, activities.happened_at FROM activities ' \
        "JOIN customers ON activities.customer_id = customers.id AND customers.id IN ('7', '9')"
      )
    end

    it 'keeps a table filter alongside the batch ids' do
      activities.filter = 'activities.happened_at > 0'
      expect(sqlite_adapter.compile_ast(build('activities', batch_ids: %w[7]))).to eq(
        'SELECT activities.id, activities.customer_id, activities.happened_at FROM activities ' \
        "JOIN customers ON activities.customer_id = customers.id AND customers.id = '7' " \
        "WHERE (activities.happened_at > 0\n)"
      )
    end

    context 'when the batched tables reference themselves or are batched through such a table' do
      let(:log_output) { StringIO.new }
      let(:logger) { Logger.new(log_output) }

      before do
        activities.belongs_tos += [Exwiw::BelongsTo.from_symbol_keys(table_name: 'activities', foreign_key: 'parent_id')]
      end

      it 'keeps the JOIN route and warns before extracting that the ancestors rows are left out' do
        described_class.validate_scope!(all_tables, table_by_name, dump_target, logger)

        expect(log_output.string).to include(
          'activities references itself, but a batched table does not add the ancestors',
          'activity_orders is batched through activities, which keeps the ancestors of its rows'
        )
        expect(build('activity_orders').join_clauses.map(&:join_table_name)).to eq(%w[activities customers])
      end
    end

    it 'leaves another table scope filter untouched while batching this one' do
      expect(sqlite_adapter.compile_ast(build('customers', batch_ids: %w[7]))).to eq(
        "SELECT customers.id, customers.tenant_id FROM customers WHERE customers.tenant_id = 't1'"
      )
    end

    context 'a directly scoped table' do
      let(:customers) do
        Exwiw::TableConfig.from_symbol_keys(
          name: 'customers', primary_key: 'id', belongs_tos: [],
          batch_scope: { table: 'customers' },
          columns: [{ name: 'id' }, { name: 'tenant_id' }]
        )
      end

      it 'batches itself by its own primary key' do
        expect(terminus('customers').name).to eq('customers')
        expect(sqlite_adapter.compile_ast(build('customers', batch_ids: %w[7 9]))).to eq(
          "SELECT customers.id, customers.tenant_id FROM customers WHERE customers.id IN ('7', '9')"
        )
      end
    end

    describe 'shapes it refuses to batch' do
      it 'rejects a table that names an unknown batch table' do
        activities.batch_scope = Exwiw::BatchScope.from('table' => 'ghosts')
        expect { terminus('activities') }.to raise_error(
          ArgumentError, /names table 'ghosts', which is not in the schema/
        )
      end

      it 'rejects a batch table below this table' do
        activities.batch_scope = Exwiw::BatchScope.from('table' => 'activity_orders')
        expect { terminus('activities') }.to raise_error(
          ArgumentError, /'activity_orders' is not on the join path from 'activities' to the scope/
        )
      end

      it 'rejects a table without the scope column that names itself' do
        activities.batch_scope = Exwiw::BatchScope.from('table' => 'activities')
        expect { terminus('activities') }.to raise_error(
          ArgumentError, /'activities' is not on the join path from 'activities' to the scope/
        )
      end

      # Its extraction is unfiltered, so the batches would carry every tenant's ids.
      it 'rejects a scope_exempt table partway along the path' do
        activities.scope_exempt = true
        activity_orders.batch_scope = Exwiw::BatchScope.from('table' => 'activities')
        expect { terminus('activity_orders') }.to raise_error(
          ArgumentError, /'activities' is exported in full.*every batch would reach outside the scope/
        )
      end

      # Its extraction keeps the rows of both arms, but the join path of the
      # batched table goes through only one of them.
      it 'rejects a table partway along the path that reaches the scope through multiple polymorphic arms' do
        other = Exwiw::TableConfig.from_symbol_keys(
          name: 'other_scoped', primary_key: 'id', belongs_tos: [],
          columns: [{ name: 'id' }, { name: 'tenant_id' }]
        )
        notes = Exwiw::TableConfig.from_symbol_keys(
          name: 'notes', primary_key: 'id',
          belongs_tos: [
            { table_name: 'customers', foreign_key: 'notable_id', foreign_type: 'notable_type', type_value: 'Customer' },
            { table_name: 'other_scoped', foreign_key: 'notable_id', foreign_type: 'notable_type', type_value: 'Other' },
          ],
          columns: [{ name: 'id' }, { name: 'notable_type' }, { name: 'notable_id' }]
        )
        note_lines = Exwiw::TableConfig.from_symbol_keys(
          name: 'note_lines', primary_key: 'id',
          batch_scope: { table: 'notes' },
          belongs_tos: [{ table_name: 'notes', foreign_key: 'note_id' }],
          columns: [{ name: 'id' }, { name: 'note_id' }]
        )
        all_tables.push(other, notes, note_lines)

        expect { terminus('note_lines') }.to raise_error(
          ArgumentError, /'notes' reaches the scope through several polymorphic arms/
        )
      end

      it 'rejects a batch table that is not where this table reaches the scope' do
        other = Exwiw::TableConfig.from_symbol_keys(
          name: 'other_scoped', primary_key: 'id', belongs_tos: [],
          columns: [{ name: 'id' }, { name: 'tenant_id' }]
        )
        all_tables << other
        activities.batch_scope = Exwiw::BatchScope.from('table' => 'other_scoped')
        expect { terminus('activities') }.to raise_error(
          ArgumentError, /is not on the join path from 'activities' to the scope \(activities -> customers\)/
        )
      end

      it 'rejects a directly scoped table that names another table' do
        other = Exwiw::TableConfig.from_symbol_keys(
          name: 'other_scoped', primary_key: 'id', belongs_tos: [],
          columns: [{ name: 'id' }, { name: 'tenant_id' }]
        )
        all_tables << other
        customers.batch_scope = Exwiw::BatchScope.from('table' => 'other_scoped')
        expect { terminus('customers') }.to raise_error(
          ArgumentError, /must name 'customers' itself/
        )
      end

      it 'rejects a scope_exempt table' do
        reference = Exwiw::TableConfig.from_symbol_keys(
          name: 'reference', primary_key: 'id', belongs_tos: [], scope_exempt: true,
          batch_scope: { table: 'customers' },
          columns: [{ name: 'id' }]
        )
        all_tables << reference
        expect { terminus('reference') }.to raise_error(
          ArgumentError, /the table is exported in full/
        )
      end

      # A scope_exempt terminus carries the scope column but its own extraction
      # is unfiltered, so the batches would carry every tenant's ids.
      it 'rejects a scope_exempt batch table' do
        customers.scope_exempt = true
        expect { terminus('activities') }.to raise_error(
          ArgumentError, /'customers' is exported in full.*every batch would reach outside the scope/
        )
      end

      # scope_category is :via_path here — the same category as the accepted
      # single-path shape — but the walk resolves two polymorphic arms, so the
      # gate must key on the shape, not the category.
      it 'rejects a table reaching the scope through multiple polymorphic arms' do
        other = Exwiw::TableConfig.from_symbol_keys(
          name: 'other_scoped', primary_key: 'id', belongs_tos: [],
          columns: [{ name: 'id' }, { name: 'tenant_id' }]
        )
        notes = Exwiw::TableConfig.from_symbol_keys(
          name: 'notes', primary_key: 'id',
          batch_scope: { table: 'customers' },
          belongs_tos: [
            { table_name: 'customers', foreign_key: 'notable_id', foreign_type: 'notable_type', type_value: 'Customer' },
            { table_name: 'other_scoped', foreign_key: 'notable_id', foreign_type: 'notable_type', type_value: 'Other' },
          ],
          columns: [{ name: 'id' }, { name: 'notable_type' }, { name: 'notable_id' }]
        )
        all_tables.push(other, notes)

        expect(described_class.scope_category('notes', table_by_name, dump_target, logger)).to eq(:via_path)
        expect { terminus('notes') }.to raise_error(
          ArgumentError, /needs a single belongs_to join path/
        )
      end

      it 'rejects a table scoped by referenced-by' do
        hub = Exwiw::TableConfig.from_symbol_keys(
          name: 'hub', primary_key: 'id', belongs_tos: [],
          batch_scope: { table: 'customers' },
          columns: [{ name: 'id' }]
        )
        referencer = Exwiw::TableConfig.from_symbol_keys(
          name: 'referencer', primary_key: 'id',
          belongs_tos: [
            { table_name: 'hub', foreign_key: 'hub_id' },
            { table_name: 'customers', foreign_key: 'customer_id' },
          ],
          columns: [{ name: 'id' }, { name: 'hub_id' }, { name: 'customer_id' }]
        )
        all_tables.push(hub, referencer)

        expect(described_class.scope_category('hub', table_by_name, dump_target, logger)).to eq(:referenced_by)
        expect { terminus('hub') }.to raise_error(
          ArgumentError, /needs a single belongs_to join path/
        )
      end

      it 'rejects a table scoped by the parent cascade' do
        hub = Exwiw::TableConfig.from_symbol_keys(
          name: 'hub', primary_key: 'id', belongs_tos: [],
          columns: [{ name: 'id' }]
        )
        referencer = Exwiw::TableConfig.from_symbol_keys(
          name: 'referencer', primary_key: 'id',
          belongs_tos: [
            { table_name: 'hub', foreign_key: 'hub_id' },
            { table_name: 'customers', foreign_key: 'customer_id' },
          ],
          columns: [{ name: 'id' }, { name: 'hub_id' }, { name: 'customer_id' }]
        )
        satellite = Exwiw::TableConfig.from_symbol_keys(
          name: 'satellite', primary_key: 'id',
          batch_scope: { table: 'customers' },
          belongs_tos: [{ table_name: 'hub', foreign_key: 'hub_id' }],
          columns: [{ name: 'id' }, { name: 'hub_id' }]
        )
        all_tables.push(hub, referencer, satellite)

        expect(described_class.scope_category('satellite', table_by_name, dump_target, logger)).to eq(:via_scoped_parent)
        expect { terminus('satellite') }.to raise_error(
          ArgumentError, /needs a single belongs_to join path/
        )
      end

      # Kept by the referencers' id UNION, not by a join through the batch table.
      it 'rejects a table scoped by reverse_scope' do
        identities = Exwiw::TableConfig.from_symbol_keys(
          name: 'identities', primary_key: 'id', belongs_tos: [],
          reverse_scope: { via: [{ table: 'customers', column: 'identity_id' }] },
          batch_scope: { table: 'customers' },
          columns: [{ name: 'id' }]
        )
        customers.columns << Exwiw::TableColumn.from_symbol_keys(name: 'identity_id')
        all_tables << identities
        expect { terminus('identities') }.to raise_error(
          ArgumentError, /needs a single belongs_to join path/
        )
      end

      it 'rejects single-target mode, where there is no scope column' do
        target = Exwiw::DumpTarget.new(table_name: 'customers', ids: ['1'])
        expect {
          described_class.new('activities', table_by_name, target, logger).batch_scope_terminus!
        }.to raise_error(ArgumentError, /supported in scope-column mode only/)
      end

      it 'is checked by the validate_scope! pre-flight, before any extraction' do
        activities.batch_scope = Exwiw::BatchScope.from('table' => 'ghosts')
        expect {
          described_class.validate_scope!(all_tables, table_by_name, dump_target, logger)
        }.to raise_error(ArgumentError, /batch_scope names table 'ghosts'/)
      end

      it 'lets the pre-flight report an unscopable table as unscopable, not as a bad batch_scope' do
        orphan = Exwiw::TableConfig.from_symbol_keys(
          name: 'orphan', primary_key: 'id', belongs_tos: [],
          batch_scope: { table: 'customers' },
          columns: [{ name: 'id' }]
        )
        all_tables << orphan

        expect(described_class.scope_category('orphan', table_by_name, dump_target, logger)).to eq(:unscopable)
        expect {
          described_class.validate_scope!(all_tables, table_by_name, dump_target, logger)
        }.to raise_error(ArgumentError, /cannot be scoped: orphan.*declare `scope_column/m)
      end
    end

    def sqlite_adapter
      Exwiw::Adapter::SqliteAdapter.new(
        Exwiw::ConnectionConfig.new(
          adapter: 'sqlite', database_name: 'tmp/test.sqlite3',
          host: nil, port: nil, user: nil, password: nil
        ),
        logger,
      )
    end
  end
end
