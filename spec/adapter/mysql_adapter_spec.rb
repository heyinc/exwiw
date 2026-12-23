# frozen_string_literal: true

require 'tempfile'

module Exwiw
  module Adapter
    RSpec.describe MysqlAdapter do
      let(:adapter_name) { 'mysql' }
      let(:connection_config) do
        ConnectionConfig.new(
          adapter: adapter_name,
          database_name: 'exwiw_test',
          host: '127.0.0.1',
          port: 3306,
          user: 'root',
          password: 'rootpassword',
        )
      end
      let(:logger) { Logger.new(nil) }
      let(:adapter) { described_class.new(connection_config, logger) }

      describe "#write_inserts default chunking" do
        let(:table) { shops_table(adapter_name) }
        let(:io) { StringIO.new }

        it "defaults bulk_insert_chunk_size to 10_000" do
          expect(adapter.default_bulk_insert_chunk_size).to eq(10_000)
        end

        it "splits statements at the default chunk boundary" do
          rows = Array.new(10_001) { |i| [i.to_s] }
          statement_count, record_count = adapter.write_inserts(io, rows, table, adapter.default_bulk_insert_chunk_size)

          expect([statement_count, record_count]).to eq([2, 10_001])
          expect(io.string.scan(/INSERT INTO/).size).to eq(2)
        end

        it "keeps a single statement at exactly the chunk size" do
          rows = Array.new(10_000) { |i| [i.to_s] }
          statement_count, record_count = adapter.write_inserts(io, rows, table, adapter.default_bulk_insert_chunk_size)

          expect([statement_count, record_count]).to eq([1, 10_000])
        end

        it "never consults #size on the streamed results when chunking" do
          size_free = Class.new do
            include Enumerable
            def each = 25.times { |i| yield [i.to_s] }
            def size = raise("size must not be called on a streaming result")
          end.new

          statement_count, record_count = adapter.write_inserts(io, size_free, table, 10)
          expect([statement_count, record_count]).to eq([3, 25])
        end
      end

      describe "#execute scope id-set materialization" do
        let(:recorded) { [] }
        let(:session_sql_mode) { 'ONLY_FULL_GROUP_BY,STRICT_TRANS_TABLES,NO_ENGINE_SUBSTITUTION' }
        let(:fake_client) do
          client = instance_double(MysqlClient)
          allow(client).to receive(:query) do |sql|
            recorded << sql
            if sql == 'SELECT @@SESSION.sql_mode'
              MysqlClient::Result.new(fields: ['@@SESSION.sql_mode'], rows: [[session_sql_mode]])
            else
              MysqlClient::Result.new(fields: ['COUNT(*)'], rows: [['42']])
            end
          end
          client
        end

        before { allow(adapter).to receive(:connection).and_return(fake_client) }

        def data_sql_of(streaming_result)
          streaming_result.instance_variable_get(:@data_sql)
        end

        it "materializes a scope id-set once and joins the temp table in the data query" do
          result = adapter.execute(build_reverse_scope_union_ast)

          creates = recorded.grep(/\ACREATE TEMPORARY TABLE/)
          expect(creates.size).to eq(1)
          expect(creates.first).to include("SELECT customers.user_id FROM customers")
          expect(recorded.grep(/\AALTER TABLE/).size).to eq(1)

          expect(data_sql_of(result)).to include(
            "JOIN exwiw_scope_id_set_0 AS exwiw_scope_ids_0 ON users.id = exwiw_scope_ids_0.exwiw_scope_id"
          )
          expect(data_sql_of(result)).not_to include("UNION")
        end

        it "materializes a polymorphic multi-arm id-set once and joins the temp table" do
          result = adapter.execute(build_polymorphic_arm_union_ast)

          creates = recorded.grep(/\ACREATE TEMPORARY TABLE/)
          expect(creates.size).to eq(1)
          expect(creates.first).to include(" UNION ")
          expect(creates.first).to include("comments.commentable_type = 'Post'")
          expect(creates.first).to include("comments.commentable_type = 'Page'")

          expect(data_sql_of(result)).to include(
            "JOIN exwiw_scope_id_set_0 AS exwiw_scope_ids_0 ON comments.id = exwiw_scope_ids_0.exwiw_scope_id"
          )
          expect(data_sql_of(result)).not_to include("UNION")
        end

        it "reuses the materialized id-set across executes with the same scope" do
          adapter.execute(build_reverse_scope_union_ast)
          result = adapter.execute(build_reverse_scope_union_ast)

          expect(recorded.grep(/\ACREATE TEMPORARY TABLE/).size).to eq(1)
          expect(data_sql_of(result)).to include("JOIN exwiw_scope_id_set_0")
        end

        it "compiles nested scopes inside union arms inline, never reopening a temp table" do
          result = adapter.execute(build_union_arms_sharing_nested_scope_ast)

          creates = recorded.grep(/\ACREATE TEMPORARY TABLE/)
          expect(creates.size).to eq(1)
          expect(creates.first.scan("exwiw_scope_id_set").size).to eq(1) # its own name only
          expect(creates.first).to include("SELECT agreements.document_id FROM agreements")
          expect(creates.first).to include(" UNION ")

          expect(data_sql_of(result)).to include(
            "JOIN exwiw_scope_id_set_0 AS exwiw_scope_ids_0 ON attachments.id = exwiw_scope_ids_0.exwiw_scope_id"
          )
        end

        it "materializes nested scopes bottom-up, building outer sets from inner ones" do
          result = adapter.execute(build_multi_hop_nested_in_ast)

          creates = recorded.grep(/\ACREATE TEMPORARY TABLE/)
          expect(creates.size).to eq(3)
          expect(creates[0]).to include("FROM memberships")
          expect(creates[1]).to include("JOIN exwiw_scope_id_set_0")
          expect(creates[2]).to include("JOIN exwiw_scope_id_set_1")
          expect(data_sql_of(result)).to include("JOIN exwiw_scope_id_set_2")
        end

        it "strips NO_ENGINE_SUBSTITUTION from the session sql_mode once, before the first CREATE" do
          adapter.execute(build_reverse_scope_union_ast)
          adapter.execute(build_reverse_scope_union_ast)

          sets = recorded.grep(/\ASET SESSION sql_mode/)
          expect(sets).to eq(["SET SESSION sql_mode = 'ONLY_FULL_GROUP_BY,STRICT_TRANS_TABLES'"])
          expect(recorded.index(sets.first)).to be < recorded.index(recorded.grep(/\ACREATE TEMPORARY TABLE/).first)
        end

        context "when the session sql_mode has no NO_ENGINE_SUBSTITUTION" do
          let(:session_sql_mode) { 'STRICT_TRANS_TABLES' }

          it "does not touch the session sql_mode" do
            adapter.execute(build_reverse_scope_union_ast)

            expect(recorded.grep(/\ASET SESSION sql_mode/)).to be_empty
          end
        end

        it "does not create temporary tables during explain" do
          adapter.explain(build_reverse_scope_union_ast)

          expect(recorded.grep(/\ACREATE TEMPORARY TABLE/)).to be_empty
          expect(recorded.grep(/\AEXPLAIN/).first).to include("SELECT DISTINCT exwiw_scope_src_0.user_id")
        end

        it "falls back to inline scope subqueries when temp table creation fails" do
          allow(fake_client).to receive(:query) do |sql|
            recorded << sql
            raise "CREATE TEMPORARY TABLES command denied" if sql.start_with?("CREATE TEMPORARY TABLE")

            MysqlClient::Result.new(fields: ['COUNT(*)'], rows: [['42']])
          end

          result = adapter.execute(build_reverse_scope_union_ast)
          expect(data_sql_of(result)).to include("JOIN (SELECT DISTINCT exwiw_scope_src_0.user_id AS exwiw_scope_id")

          adapter.execute(build_reverse_scope_union_ast)
          expect(recorded.grep(/\ACREATE TEMPORARY TABLE/).size).to eq(1)
        end
      end

      describe "#dump_schema" do
        let(:schema_path) { Tempfile.new(['mysql_schema', '.sql']).path }

        it "writes CREATE TABLE IF NOT EXISTS for every table in the database" do
          # Full-database dump: the passed tables no longer scope the output, so
          # pass a subset and assert the whole database's DDL is emitted.
          tables = [shops_table(adapter_name), users_table(adapter_name)]
          adapter.dump_schema(tables, schema_path)

          sql = File.read(schema_path)
          expect(sql).to match(/CREATE TABLE IF NOT EXISTS `shops`/i)
          expect(sql).to match(/CREATE TABLE IF NOT EXISTS `users`/i)
          # Tables NOT in the passed subset are still emitted (whole-database dump).
          expect(sql).to match(/CREATE TABLE IF NOT EXISTS `products`/i)
          expect(sql).to match(/CREATE TABLE IF NOT EXISTS `reviews`/i)
        end

        it "wraps output with SET FOREIGN_KEY_CHECKS" do
          tables = [shops_table(adapter_name)]
          adapter.dump_schema(tables, schema_path)

          lines = File.readlines(schema_path).map(&:chomp)
          expect(lines[1]).to eq("SET @OLD_FOREIGN_KEY_CHECKS=@@FOREIGN_KEY_CHECKS, FOREIGN_KEY_CHECKS=0;")
          expect(lines.last).to eq("SET FOREIGN_KEY_CHECKS=@OLD_FOREIGN_KEY_CHECKS;")
        end

        context "when mysqldump is MariaDB" do
          let(:success_status) { instance_double(Process::Status, success?: true, exitstatus: 0) }
          let(:dump_output) { "CREATE TABLE `shops` (\n  `id` int NOT NULL\n) ENGINE=InnoDB;\n" }

          before do
            allow(Open3).to receive(:capture3)
              .with('mysqldump', '--version')
              .and_return(["mysqldump  Ver 10.11.6-MariaDB, for debian-linux-gnu (x86_64)\n", '', success_status])

            allow(Open3).to receive(:capture3)
              .with(hash_including('MYSQL_PWD'), 'mysqldump', any_args) do |_env, *cmd|
                @captured_cmd = cmd
                [dump_output, '', success_status]
              end
          end

          it "does not pass --set-gtid-purged=OFF" do
            tables = [shops_table(adapter_name)]
            adapter.dump_schema(tables, schema_path)
            expect(@captured_cmd).not_to include('--set-gtid-purged=OFF')
          end

          it "includes --no-tablespaces" do
            tables = [shops_table(adapter_name)]
            adapter.dump_schema(tables, schema_path)
            expect(@captured_cmd).to include('--no-tablespaces')
          end

          it "includes --skip-lock-tables" do
            adapter.dump_schema([shops_table(adapter_name)], schema_path)
            expect(@captured_cmd).to include('--skip-lock-tables')
          end

          it "passes no TLS flags by default" do
            adapter.dump_schema([shops_table(adapter_name)], schema_path)
            expect(@captured_cmd.grep(/ssl/)).to be_empty
          end

          {
            "disabled" => ['--skip-ssl'],
            "preferred" => [],
            "required" => ['--ssl', '--skip-ssl-verify-server-cert'],
            "verify_ca" => ['--ssl', '--ssl-verify-server-cert'],
            "verify_identity" => ['--ssl', '--ssl-verify-server-cert'],
          }.each do |mode, flags|
            context "with ssl_mode #{mode}" do
              let(:connection_config) do
                ConnectionConfig.new(adapter: adapter_name, database_name: 'exwiw_test', host: '127.0.0.1', port: 3306,
                                     user: 'root', password: 'rootpassword', ssl_mode: mode, ssl_ca: '/etc/ca.pem')
              end

              it "passes --ssl-ca#{flags.map { |flag| " #{flag}" }.join}" do
                adapter.dump_schema([shops_table(adapter_name)], schema_path)
                expect(@captured_cmd.grep(/ssl/)).to eq(['--ssl-ca=/etc/ca.pem', *flags])
              end
            end
          end
        end

        context "when mysqldump is MySQL" do
          let(:success_status) { instance_double(Process::Status, success?: true, exitstatus: 0) }
          let(:dump_output) { "CREATE TABLE `shops` (\n  `id` int NOT NULL\n) ENGINE=InnoDB;\n" }

          before do
            allow(Open3).to receive(:capture3)
              .with('mysqldump', '--version')
              .and_return(["mysqldump  Ver 8.0.36 Distrib 8.0.36, for Linux on x86_64\n", '', success_status])

            allow(Open3).to receive(:capture3)
              .with(hash_including('MYSQL_PWD'), 'mysqldump', any_args) do |_env, *cmd|
                @captured_cmd = cmd
                [dump_output, '', success_status]
              end
          end

          it "passes --set-gtid-purged=OFF" do
            tables = [shops_table(adapter_name)]
            adapter.dump_schema(tables, schema_path)
            expect(@captured_cmd).to include('--set-gtid-purged=OFF')
          end

          it "includes --no-tablespaces" do
            tables = [shops_table(adapter_name)]
            adapter.dump_schema(tables, schema_path)
            expect(@captured_cmd).to include('--no-tablespaces')
          end

          it "includes --skip-lock-tables" do
            adapter.dump_schema([shops_table(adapter_name)], schema_path)
            expect(@captured_cmd).to include('--skip-lock-tables')
          end

          it "passes no TLS flags by default" do
            adapter.dump_schema([shops_table(adapter_name)], schema_path)
            expect(@captured_cmd.grep(/ssl/)).to be_empty
          end

          context "with ssl_mode and ssl_ca" do
            let(:connection_config) do
              ConnectionConfig.new(adapter: adapter_name, database_name: 'exwiw_test', host: '127.0.0.1', port: 3306,
                                   user: 'root', password: 'rootpassword', ssl_mode: 'verify_identity', ssl_ca: '/etc/ca.pem')
            end

            it "passes --ssl-mode and --ssl-ca through" do
              adapter.dump_schema([shops_table(adapter_name)], schema_path)
              expect(@captured_cmd.grep(/ssl/)).to eq(['--ssl-ca=/etc/ca.pem', '--ssl-mode=VERIFY_IDENTITY'])
            end
          end
        end

        context "when the dump carries views and triggers" do
          let(:success_status) { instance_double(Process::Status, success?: true, exitstatus: 0) }
          let(:dump_output) do
            <<~SQL
              CREATE TABLE `shops` (
                `id` int NOT NULL
              ) ENGINE=InnoDB;
              /*!50001 CREATE ALGORITHM=UNDEFINED */
              /*!50013 DEFINER=`root`@`localhost` SQL SECURITY DEFINER */
              /*!50001 VIEW `v` AS select 1 AS `id` */;
              DELIMITER ;;
              /*!50003 CREATE*/ /*!50017 DEFINER=`root`@`localhost`*/ /*!50003 TRIGGER `t_bi` BEFORE INSERT ON `shops` FOR EACH ROW BEGIN SET NEW.id = NEW.id; END */;;
              DELIMITER ;
            SQL
          end

          before do
            allow(Open3).to receive(:capture3)
              .with('mysqldump', '--version')
              .and_return(["mysqldump  Ver 8.0.36 Distrib 8.0.36, for Linux on x86_64\n", '', success_status])

            allow(Open3).to receive(:capture3)
              .with(hash_including('MYSQL_PWD'), 'mysqldump', any_args)
              .and_return([dump_output, '', success_status])
          end

          it "writes no DEFINER clause into insert-000-schema.sql" do
            tables = [shops_table(adapter_name)]
            adapter.dump_schema(tables, schema_path)

            sql = File.read(schema_path)
            expect(sql).not_to include('DEFINER=')
            expect(sql).to include('SQL SECURITY DEFINER')
            expect(sql).to include('CREATE TABLE IF NOT EXISTS `shops`')
          end
        end

        context "when mysqldump --version fails" do
          let(:failure_status) { instance_double(Process::Status, success?: false, exitstatus: 1) }
          let(:success_status) { instance_double(Process::Status, success?: true, exitstatus: 0) }
          let(:dump_output) { "CREATE TABLE `shops` (\n  `id` int NOT NULL\n) ENGINE=InnoDB;\n" }

          before do
            allow(Open3).to receive(:capture3)
              .with('mysqldump', '--version')
              .and_return(['', 'some error', failure_status])

            allow(Open3).to receive(:capture3)
              .with(hash_including('MYSQL_PWD'), 'mysqldump', any_args) do |_env, *cmd|
                @captured_cmd = cmd
                [dump_output, '', success_status]
              end
          end

          it "defaults to including --set-gtid-purged=OFF" do
            tables = [shops_table(adapter_name)]
            adapter.dump_schema(tables, schema_path)
            expect(@captured_cmd).to include('--set-gtid-purged=OFF')
          end
        end

        context "when EXWIW_MYSQLDUMP points at a missing binary" do
          around do |example|
            original = ENV['EXWIW_MYSQLDUMP']
            ENV['EXWIW_MYSQLDUMP'] = '/nonexistent/path/to/mysqldump-xyz'
            example.run
            if original.nil?
              ENV.delete('EXWIW_MYSQLDUMP')
            else
              ENV['EXWIW_MYSQLDUMP'] = original
            end
          end

          it "raises a message naming the configured binary and EXWIW_MYSQLDUMP" do
            tables = [shops_table(adapter_name)]
            expect { adapter.dump_schema(tables, schema_path) }
              .to raise_error(/mysqldump-xyz.*EXWIW_MYSQLDUMP/m)
          end
        end
      end

      describe "#compile_ast" do
        context "simple select query" do
          let(:sql) { adapter.compile_ast(build_select_shops_ast) }

          it "builds sql" do
            expect(sql).to eq("SELECT shops.id, shops.name, shops.updated_at, shops.created_at FROM shops WHERE shops.id = 1")
          end
        end

        context "select query with masking" do
          let(:sql) { adapter.compile_ast(build_select_users_ast) }

          it "builds sql" do
            expect(sql).to eq("SELECT users.id, CONCAT('masked', users.id), CASE WHEN users.email IS NOT NULL THEN CONCAT('masked', users.id, '@example.com') ELSE NULL END, users.shop_id, users.updated_at, users.created_at FROM users WHERE users.shop_id = 1")
          end
        end

        context "select query with filter" do
          let(:sql) { adapter.compile_ast(build_select_users_ast("users.id > 1")) }

          it "builds sql" do
            expect(sql).to eq("SELECT users.id, CONCAT('masked', users.id), CASE WHEN users.email IS NOT NULL THEN CONCAT('masked', users.id, '@example.com') ELSE NULL END, users.shop_id, users.updated_at, users.created_at FROM users WHERE users.shop_id = 1 AND (users.id > 1\n)")
          end
        end

        context "masking template referencing another column" do
          let(:sql) { adapter.compile_ast(build_select_masked_reference_ast) }

          it "guards on the masked column itself, not the referenced column" do
            expect(sql).to eq("SELECT accounts.id, CASE WHEN accounts.nickname IS NOT NULL THEN CONCAT('user-', accounts.email) ELSE NULL END, accounts.email FROM accounts")
          end
        end

        context "select query with one join" do
          let(:sql) { adapter.compile_ast(build_order_items_ast) }

          it "builds sql" do
            expect(sql).to eq(
              "SELECT order_items.id, order_items.quantity, order_items.order_id, order_items.product_id, order_items.updated_at, order_items.created_at FROM order_items JOIN orders ON order_items.order_id = orders.id AND orders.shop_id = 1"
            )
          end
        end

        context "select query with one join, one filter" do
          let(:sql) { adapter.compile_ast(build_order_items_ast("order_items.id > 1", nil)) }

          it "builds sql" do
            expect(sql).to eq(
              "SELECT order_items.id, order_items.quantity, order_items.order_id, order_items.product_id, order_items.updated_at, order_items.created_at FROM order_items JOIN orders ON order_items.order_id = orders.id AND orders.shop_id = 1 WHERE (order_items.id > 1\n)"
            )
          end
        end

        context "select query with filter on join" do
          let(:sql) { adapter.compile_ast(build_order_items_ast(nil,  "orders.id > 1")) }

          it "builds sql" do
            expect(sql).to eq(
              "SELECT order_items.id, order_items.quantity, order_items.order_id, order_items.product_id, order_items.updated_at, order_items.created_at FROM order_items JOIN orders ON order_items.order_id = orders.id AND orders.shop_id = 1 AND (orders.id > 1\n)"
            )
          end
        end

        context "select query with filter on join and filter on where" do
          let(:sql) { adapter.compile_ast(build_order_items_ast("order_items.id > 3",  "orders.id > 1")) }

          it "builds sql" do
            expect(sql).to eq(
              "SELECT order_items.id, order_items.quantity, order_items.order_id, order_items.product_id, order_items.updated_at, order_items.created_at FROM order_items JOIN orders ON order_items.order_id = orders.id AND orders.shop_id = 1 AND (orders.id > 1\n) WHERE (order_items.id > 3\n)"
            )
          end
        end

        context "select query with two joins" do
          let(:sql) { adapter.compile_ast(build_transactions_two_join_ast) }

          it "uses each join's base table on the left side of ON" do
            expect(sql).to eq(
              "SELECT transactions.id, transactions.type, transactions.amount, transactions.order_id, transactions.updated_at, transactions.created_at FROM transactions JOIN orders ON transactions.order_id = orders.id JOIN shops ON orders.shop_id = shops.id AND shops.id = 1"
            )
          end
        end

        context "select query with a multi-referencer reverse-scope UNION subquery" do
          let(:sql) { adapter.compile_ast(build_reverse_scope_union_ast) }

          it "materializes the UNION id-set as a derived-table JOIN of NULL-excluding projected selects" do
            expect(sql).to eq(
              "SELECT users.* FROM users JOIN (" \
              "SELECT DISTINCT exwiw_scope_src_0.user_id AS exwiw_scope_id FROM (" \
              "SELECT customers.user_id FROM customers WHERE customers.business_entity_id = 1 AND customers.user_id IS NOT NULL " \
              "UNION " \
              "SELECT staff.user_id FROM staff WHERE staff.business_entity_id = 1 AND staff.user_id IS NOT NULL" \
              ") AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ON users.id = exwiw_scope_ids_0.exwiw_scope_id"
            )
          end
        end

        context "select query with a polymorphic multi-arm UNION subquery" do
          let(:sql) { adapter.compile_ast(build_polymorphic_arm_union_ast) }

          it "materializes each arm's join chain into one derived-table JOIN" do
            expect(sql).to eq(
              "SELECT comments.id FROM comments JOIN (" \
              "SELECT DISTINCT exwiw_scope_src_0.id AS exwiw_scope_id FROM (" \
              "SELECT comments.id FROM comments " \
              "JOIN posts ON comments.commentable_id = posts.id AND comments.commentable_type = 'Post' " \
              "JOIN shops ON posts.shop_id = shops.id AND shops.tenant_id = 't1' " \
              "UNION " \
              "SELECT comments.id FROM comments " \
              "JOIN pages ON comments.commentable_id = pages.id AND comments.commentable_type = 'Page' " \
              "JOIN shops ON pages.shop_id = shops.id AND shops.tenant_id = 't1'" \
              ") AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ON comments.id = exwiw_scope_ids_0.exwiw_scope_id"
            )
          end
        end

        context "select query with a three-level nested IN subquery (multi-hop forward cascade)" do
          let(:sql) { adapter.compile_ast(build_multi_hop_nested_in_ast) }

          it "nests a materialized derived-table JOIN at every level" do
            expect(sql).to eq(
              "SELECT projects.* FROM projects JOIN (" \
              "SELECT DISTINCT exwiw_scope_src_0.id AS exwiw_scope_id FROM (" \
              "SELECT teams.id FROM teams JOIN (" \
              "SELECT DISTINCT exwiw_scope_src_0.id AS exwiw_scope_id FROM (" \
              "SELECT companies.id FROM companies JOIN (" \
              "SELECT DISTINCT exwiw_scope_src_0.company_id AS exwiw_scope_id FROM (" \
              "SELECT memberships.company_id FROM memberships WHERE memberships.business_entity_id = 1 AND memberships.company_id IS NOT NULL" \
              ") AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ON companies.id = exwiw_scope_ids_0.exwiw_scope_id" \
              ") AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ON teams.company_id = exwiw_scope_ids_0.exwiw_scope_id" \
              ") AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ON projects.team_id = exwiw_scope_ids_0.exwiw_scope_id"
            )
          end
        end
      end

      # The reverse_scope / forward-cascade id-set is emitted as a JOIN to a
      # materialized (SELECT DISTINCT) derived table rather than `<col> IN
      # (subquery)`. These run against the real seed DB to prove the rewrite
      # (a) returns the same rows and (b) no longer compiles to a correlated
      # DEPENDENT SUBQUERY (the per-row re-evaluation that timed out in prod).
      describe "scope id-set materialization (derived-table JOIN)" do
        let(:ast) { build_users_reverse_scope_over_seed_ast }
        let(:in_sql) { users_reverse_scope_over_seed_in_sql }

        it "returns the same users as the equivalent IN-subquery (result-set equivalence)" do
          new_ids = adapter.execute(ast).to_a.map { |row| row.first.to_s }.sort
          old_ids = adapter.send(:connection).query(in_sql).rows.map { |row| row.first.to_s }.sort

          expect(new_ids).not_to be_empty
          expect(new_ids).to eq(old_ids)
        end

        it "EXPLAINs as a materialized id-set with no correlated DEPENDENT SUBQUERY" do
          before_plan = adapter.send(:connection).query("EXPLAIN #{in_sql}").rows.flatten.join("\n").downcase
          after_plan = adapter.explain(ast).downcase

          # `IN (… UNION …)` makes MySQL re-evaluate the subquery per outer row.
          # exwiw runs a plain `EXPLAIN` (no FORMAT=); its default rendering is
          # server-version-dependent — tree-format on MySQL 8.3+/9 (this suite's
          # server), classic-tabular on older — but the per-row plan is flagged
          # "dependent" in both ("dependent" / "DEPENDENT SUBQUERY"), so the
          # before/after on that substring is the format-robust signal.
          expect(before_plan).to include("dependent")
          # After: the union is evaluated once and users is reached by probing
          # that id-set — no correlated subquery remains. The tree-format plan
          # this server returns also names the one-shot id-set ("Materialize").
          expect(after_plan).not_to include("dependent")
          expect(after_plan).to match(/materiali/)
        end
      end

      describe "#execute" do
        context "simple select query" do
          # #execute now returns a streaming Enumerable (mysql2 single-row
          # stream), so drain it with #to_a to compare against the expected rows.
          let(:results) { adapter.execute(build_select_shops_ast).to_a }

          it "returns correct results" do
            expect(results).to eq([
              ["1", "Shop 1", "2025-01-01 00:00:00.000000", "2025-01-01 00:00:00.000000"],
            ])
          end
        end

        context "select query with masking" do
          let(:results) { adapter.execute(build_select_users_ast).to_a }

          it "returns correct results" do
            expect(results).to eq([
              ["1", "masked1", "masked1@example.com", "1", "2025-01-01 00:00:00.000000", "2025-01-01 00:00:00.000000"],
              ["2", "masked2", "masked2@example.com", "1", "2025-01-01 00:00:00.000000", "2025-01-01 00:00:00.000000"],
            ])
          end
        end

        context "select query with filter" do
          let(:results) { adapter.execute(build_select_users_ast("users.id > 1")).to_a }

          it "returns correct results" do
            expect(results).to eq([
              ["2", "masked2", "masked2@example.com", "1", "2025-01-01 00:00:00.000000", "2025-01-01 00:00:00.000000"],
            ])
          end
        end

        context "select query with an OR filter ending in a line comment" do
          let(:results) { adapter.execute(build_select_users_ast("users.id = 2 OR users.shop_id = 2 -- comment")).to_a }

          it "keeps the scope condition on every row" do
            expect(results).to eq([
              ["2", "masked2", "masked2@example.com", "1", "2025-01-01 00:00:00.000000", "2025-01-01 00:00:00.000000"],
            ])
          end
        end

        context "select query with one join" do
          let(:results) { adapter.execute(build_order_items_ast).to_a }

          it "returns correct results" do
            expect(results).to eq([
              ["1", "1", "1", "1", "2025-01-01 00:00:00.000000", "2025-01-01 00:00:00.000000"],
              ["2", "1", "2", "2", "2025-01-01 00:00:00.000000", "2025-01-01 00:00:00.000000"],
              ["3", "1", "3", "3", "2025-01-01 00:00:00.000000", "2025-01-01 00:00:00.000000"],
              ["4", "1", "4", "1", "2025-01-01 00:00:00.000000", "2025-01-01 00:00:00.000000"],
              ["5", "1", "5", "2", "2025-01-01 00:00:00.000000", "2025-01-01 00:00:00.000000"],
              ["6", "1", "6", "3", "2025-01-01 00:00:00.000000", "2025-01-01 00:00:00.000000"],
            ])
          end
        end

        context "select query with one join, one filter" do
          let(:results) { adapter.execute(build_order_items_ast("order_items.id > 1", nil)) }

          it "returns correct results" do
            expect(results.to_a).to eq([
              ["2", "1", "2", "2", "2025-01-01 00:00:00.000000", "2025-01-01 00:00:00.000000"],
              ["3", "1", "3", "3", "2025-01-01 00:00:00.000000", "2025-01-01 00:00:00.000000"],
              ["4", "1", "4", "1", "2025-01-01 00:00:00.000000", "2025-01-01 00:00:00.000000"],
              ["5", "1", "5", "2", "2025-01-01 00:00:00.000000", "2025-01-01 00:00:00.000000"],
              ["6", "1", "6", "3", "2025-01-01 00:00:00.000000", "2025-01-01 00:00:00.000000"],
            ])
          end
        end

        context "select query with filter on join" do
          let(:results) { adapter.execute(build_order_items_ast(nil, "orders.id < 6")).to_a }

          it "returns correct results" do
            expect(results).to eq([
              ["1", "1", "1", "1", "2025-01-01 00:00:00.000000", "2025-01-01 00:00:00.000000"],
              ["2", "1", "2", "2", "2025-01-01 00:00:00.000000", "2025-01-01 00:00:00.000000"],
              ["3", "1", "3", "3", "2025-01-01 00:00:00.000000", "2025-01-01 00:00:00.000000"],
              ["4", "1", "4", "1", "2025-01-01 00:00:00.000000", "2025-01-01 00:00:00.000000"],
              ["5", "1", "5", "2", "2025-01-01 00:00:00.000000", "2025-01-01 00:00:00.000000"],
            ])
          end
        end

        context "select query with filter on join and filter on where" do
          let(:results) { adapter.execute(build_order_items_ast("order_items.id > 1", "orders.id < 6")).to_a }

          it "returns correct results" do
            expect(results).to eq([
              ["2", "1", "2", "2", "2025-01-01 00:00:00.000000", "2025-01-01 00:00:00.000000"],
              ["3", "1", "3", "3", "2025-01-01 00:00:00.000000", "2025-01-01 00:00:00.000000"],
              ["4", "1", "4", "1", "2025-01-01 00:00:00.000000", "2025-01-01 00:00:00.000000"],
              ["5", "1", "5", "2", "2025-01-01 00:00:00.000000", "2025-01-01 00:00:00.000000"],
            ])
          end
        end
      end

      describe "#explain" do
        it "returns EXPLAIN output for a simple select" do
          output = adapter.explain(build_select_shops_ast)
          expect(output).to be_a(String)
          expect(output).not_to be_empty
          # Output is formatted as vertical rows; assert that header markers and
          # at least one key/value pair are present. MySQL 5.7/8.0 return classic
          # table columns (id/select_type/table/...); MySQL 8.0.16+ returns a
          # single EXPLAIN column with tree-format text. Both are acceptable.
          expect(output).to include('1. row')
          expect(output).to match(/(table|EXPLAIN):/i)
        end
      end

      describe "#to_bulk_insert" do
        let(:bulk_insert_sql) { adapter.to_bulk_insert(results, shops_table(adapter_name)) }

        context "simple select query" do
          let(:results) do
            [
              ["1", "Shop 1", "2025-01-01 00:00:00.000000", "2025-01-01 00:00:00.000000"],
              ["2", "Shop 2", "2025-01-01 00:00:00.000000", "2025-01-01 00:00:00.000000"],
              ["3", "Shop 3", "2025-01-01 00:00:00.000000", "2025-01-01 00:00:00.000000"],
            ]
          end

          let(:bulk_insert_sql) { adapter.to_bulk_insert(results, shops_table(adapter_name)) }

          it "returns correct bulk insert sql" do
            expect(bulk_insert_sql.strip).to eq(<<~SQL.strip)
              INSERT INTO `shops` (`id`, `name`, `updated_at`, `created_at`) VALUES
              ('1', 'Shop 1', '2025-01-01 00:00:00.000000', '2025-01-01 00:00:00.000000'),
              ('2', 'Shop 2', '2025-01-01 00:00:00.000000', '2025-01-01 00:00:00.000000'),
              ('3', 'Shop 3', '2025-01-01 00:00:00.000000', '2025-01-01 00:00:00.000000');
            SQL
          end
        end

        context "has single quote" do
          let(:results) do
            [
              ["1", "Shop' 1", "2025-01-01 00:00:00.000000", "2025-01-01 00:00:00.000000"],
              ["2", "Shop 2", "2025-01-01 00:00:00.000000", "2025-01-01 00:00:00.000000"],
              ["3", "Shop 3", "2025-01-01 00:00:00.000000", "2025-01-01 00:00:00.000000"],
            ]
          end

          let(:bulk_insert_sql) { adapter.to_bulk_insert(results, shops_table(adapter_name)) }

          it "returns correct bulk insert sql" do
            expect(bulk_insert_sql.strip).to eq(<<~SQL.strip)
              INSERT INTO `shops` (`id`, `name`, `updated_at`, `created_at`) VALUES
              ('1', 'Shop'' 1', '2025-01-01 00:00:00.000000', '2025-01-01 00:00:00.000000'),
              ('2', 'Shop 2', '2025-01-01 00:00:00.000000', '2025-01-01 00:00:00.000000'),
              ('3', 'Shop 3', '2025-01-01 00:00:00.000000', '2025-01-01 00:00:00.000000');
            SQL
          end
        end

        context "has backslash in JSON value" do
          let(:json_value) { '{"key":"val"}' }
          let(:results) do
            [
              ["1", json_value, "2025-01-01 00:00:00.000000", "2025-01-01 00:00:00.000000"],
            ]
          end

          let(:bulk_insert_sql) { adapter.to_bulk_insert(results, shops_table(adapter_name)) }

          it "doubles backslashes so MySQL preserves them on restore" do
            escaped = json_value.gsub('\\') { '\\\\' }
            expect(bulk_insert_sql).to include("'#{escaped}'")
          end
        end

        context "has control characters in value" do
          let(:results) do
            ts = "2025-01-01 00:00:00.000000"
            [
              ["1", "a;\nb", ts, ts],
              ["2", "a\rb", ts, ts],
              ["3", "a\u0000b", ts, ts],
              ["4", "a\u001Ab", ts, ts],
            ]
          end

          let(:bulk_insert_sql) { adapter.to_bulk_insert(results, shops_table(adapter_name)) }

          it "escapes control characters so tuples stay parseable" do
            expect(bulk_insert_sql).to include("'a;\\nb'")
            expect(bulk_insert_sql).to include("'a\\rb'")
            expect(bulk_insert_sql).to include("'a\\0b'")
            expect(bulk_insert_sql).to include("'a\\Zb'")

            expect(bulk_insert_sql).not_to include("a;\nb")
            expect(bulk_insert_sql).not_to include("a\rb")
            expect(bulk_insert_sql).not_to include("a\u0000b")
            expect(bulk_insert_sql).not_to include("a\u001Ab")
          end
        end
      end

      describe "reserved-word identifier quoting" do
        context "select query on a reserved-word table with reserved-word columns" do
          let(:sql) { adapter.compile_ast(build_reserved_word_select_ast) }

          it "backtick-quotes the reserved identifiers in SELECT, masking and WHERE, leaving safe names bare" do
            expect(sql).to eq(
              %(SELECT `order`.id, `order`.`from`, CASE WHEN `order`.`to` IS NOT NULL THEN CONCAT('masked-', `order`.`from`) ELSE NULL END FROM `order` WHERE `order`.`from` = 1)
            )
          end
        end

        context "select query joining a reserved-word table via a reserved-word foreign key" do
          let(:sql) { adapter.compile_ast(build_reserved_word_join_ast) }

          it "backtick-quotes the reserved identifiers in every JOIN position" do
            expect(sql).to eq(
              %(SELECT `order`.id, `order`.`from`, CASE WHEN `order`.`to` IS NOT NULL THEN CONCAT('masked-', `order`.`from`) ELSE NULL END FROM `order` JOIN `group` ON `order`.`references` = `group`.id AND `group`.`from` = 1)
            )
          end
        end

        context "select query with a materialized scope JOIN over reserved-word tables" do
          let(:sql) { adapter.compile_ast(build_reserved_word_scope_ast) }

          it "backtick-quotes the projection, the outer key and the qualified star" do
            expect(sql).to eq(
              %(SELECT `order`.* FROM `order` JOIN (SELECT DISTINCT exwiw_scope_src_0.`from` AS exwiw_scope_id FROM (SELECT `group`.`from` FROM `group`) AS exwiw_scope_src_0) AS exwiw_scope_ids_0 ON `order`.`from` = exwiw_scope_ids_0.exwiw_scope_id)
            )
          end
        end

        context "bulk insert into the reserved-word table" do
          let(:bulk_insert_sql) { adapter.to_bulk_insert([[1, 1, 'x']], reserved_word_table) }

          it "backtick-quotes the reserved table name in the INSERT header (columns were always quoted)" do
            expect(bulk_insert_sql.strip).to eq(<<~SQL.strip)
              INSERT INTO `order` (`id`, `from`, `to`) VALUES
              (1, 1, 'x');
            SQL
          end
        end

        context "select query with only safe identifiers" do
          let(:sql) { adapter.compile_ast(build_select_shops_ast) }

          it "emits no backticks at all (byte-identical output)" do
            expect(sql).not_to include('`')
          end
        end

        # End-to-end proof (against the live mysql) that the quoted SQL
        # actually parses and round-trips. A TEMPORARY table keeps the seed
        # database untouched: it is visible only to this adapter's connection
        # (execute / COUNT / DELETE / INSERT all reuse it) and is dropped with
        # the connection when the example ends. Unquoted, `order` as a table
        # name is a mysql syntax error.
        describe "against a live database" do
          let(:client) { adapter.send(:connection) }
          # MysqlClient#query wraps SELECT results only; drive DDL/DML through
          # the underlying driver connection (same connection, so the
          # TEMPORARY table stays visible to the adapter's queries).
          let(:raw_connection) { client.send(:raw) }
          let(:extracted_rows) { adapter.execute(build_reserved_word_select_ast).to_a }

          before do
            raw_connection.query(%(CREATE TEMPORARY TABLE `order` (id INT PRIMARY KEY, `from` INT, `to` VARCHAR(32))))
            raw_connection.query(%(INSERT INTO `order` (id, `from`, `to`) VALUES (1, 1, 'x'), (2, 2, 'y')))
          end

          context "extracting from the reserved-word table" do
            it "returns the scoped row with the reserved columns masked" do
              expect(extracted_rows).to eq([["1", "1", "masked-1"]])
            end
          end

          context "restoring the generated INSERT after the scoped row was deleted" do
            before do
              rows = extracted_rows
              raw_connection.query(%(DELETE FROM `order` WHERE `order`.`from` = 1))
              raw_connection.query(adapter.to_bulk_insert(rows, reserved_word_table).delete_suffix(";"))
            end

            it "round-trips the extracted rows" do
              expect(client.query(%(SELECT id, `from`, `to` FROM `order` ORDER BY id)).rows).to eq([
                ["1", "1", "masked-1"],
                ["2", "2", "y"],
              ])
            end
          end
        end
      end

      # End-to-end proof against the live mysql that a polymorphic join table
      # scoped through several arms extracts every arm's rows and nothing from
      # another tenant. This is also the multi-arm coverage for the mysql-only
      # scope id-set materialization: #execute compiles the arm UNION into a
      # session TEMPORARY TABLE and joins that instead of inlining the subquery.
      #
      # Ordinary (non-TEMPORARY) tables are used deliberately: the arm UNION
      # names the join table once per arm, and MySQL cannot open a TEMPORARY
      # table twice in one statement ("Can't reopen table").
      describe "polymorphic multi-arm scope against a live database" do
        let(:client) { adapter.send(:connection) }
        let(:raw_connection) { client.send(:raw) }
        let(:dump_target) { Exwiw::DumpTarget.new(ids: ['t1'], scope_column: 'tenant_id') }
        let(:arm_shops) do
          TableConfig.from_symbol_keys(
            name: 'arm_shops', primary_key: 'id', belongs_tos: [],
            columns: [{ name: 'id' }, { name: 'tenant_id' }]
          )
        end
        let(:arm_posts) do
          TableConfig.from_symbol_keys(
            name: 'arm_posts', primary_key: 'id',
            belongs_tos: [{ table_name: 'arm_shops', foreign_key: 'shop_id' }],
            columns: [{ name: 'id' }, { name: 'shop_id' }]
          )
        end
        let(:arm_pages) do
          TableConfig.from_symbol_keys(
            name: 'arm_pages', primary_key: 'id',
            belongs_tos: [{ table_name: 'arm_shops', foreign_key: 'shop_id' }],
            columns: [{ name: 'id' }, { name: 'shop_id' }]
          )
        end
        let(:arm_comments) do
          TableConfig.from_symbol_keys(
            name: 'arm_comments', primary_key: 'id',
            belongs_tos: [
              { table_name: 'arm_posts', foreign_key: 'commentable_id',
                foreign_type: 'commentable_type', type_value: 'Post' },
              { table_name: 'arm_pages', foreign_key: 'commentable_id',
                foreign_type: 'commentable_type', type_value: 'Page' },
            ],
            columns: [
              { name: 'id' }, { name: 'commentable_type' },
              { name: 'commentable_id' }, { name: 'body' }
            ]
          )
        end
        let(:table_by_name) do
          [arm_shops, arm_posts, arm_pages, arm_comments].each_with_object({}) { |t, h| h[t.name] = t }
        end
        let(:comments_ast) { QueryAstBuilder.run('arm_comments', table_by_name, dump_target, logger) }

        before do
          raw_connection.query("DROP TABLE IF EXISTS arm_comments, arm_pages, arm_posts, arm_shops")
          raw_connection.query("CREATE TABLE arm_shops (id INT PRIMARY KEY, tenant_id VARCHAR(8))")
          raw_connection.query("CREATE TABLE arm_posts (id INT PRIMARY KEY, shop_id INT)")
          raw_connection.query("CREATE TABLE arm_pages (id INT PRIMARY KEY, shop_id INT)")
          raw_connection.query(
            "CREATE TABLE arm_comments (id INT PRIMARY KEY, commentable_type VARCHAR(32), " \
            "commentable_id INT, body VARCHAR(64))"
          )
          raw_connection.query("INSERT INTO arm_shops VALUES (1, 't1'), (2, 't2')")
          raw_connection.query("INSERT INTO arm_posts VALUES (1, 1), (2, 2)")
          raw_connection.query("INSERT INTO arm_pages VALUES (10, 1), (11, 2)")
          raw_connection.query(<<~SQL)
            INSERT INTO arm_comments VALUES
              (1, 'Post', 1, 'on t1 post'),
              (2, 'Page', 10, 'on t1 page'),
              (3, 'Post', 2, 'on t2 post'),
              (4, 'Page', 11, 'on t2 page'),
              (5, 'Post', 10, 'dangling')
          SQL
        end

        after do
          raw_connection.query("DROP TABLE IF EXISTS arm_comments, arm_pages, arm_posts, arm_shops")
        end

        it "extracts every arm's rows and nothing from another tenant" do
          rows = adapter.execute(comments_ast).to_a

          expect(rows.map(&:first)).to eq(["1", "2"])
          expect(rows.map { |row| row[1] }).to eq(%w[Post Page])
          expect(rows.map(&:last)).to eq(['on t1 post', 'on t1 page'])
        end
      end

      describe "chained reverse_scope against a live database" do
        # Both arms of nr_attachments' union carry the same nested id-set; only
        # real MySQL can prove the emitted statement is accepted
        # (ER_CANT_REOPEN_TABLE is a server-side restriction).
        let(:log_output) { StringIO.new }
        let(:logger) { Logger.new(log_output) }
        let(:client) { adapter.send(:connection) }
        let(:raw_connection) { client.send(:raw) }
        let(:dump_target) { Exwiw::DumpTarget.new(ids: ['t1'], scope_column: 'tenant_id') }
        let(:nr_agreements) do
          TableConfig.from_symbol_keys(
            name: 'nr_agreements', primary_key: 'id', belongs_tos: [],
            columns: [{ name: 'id' }, { name: 'tenant_id' }, { name: 'document_id' }]
          )
        end
        let(:nr_documents) do
          TableConfig.from_symbol_keys(
            name: 'nr_documents', primary_key: 'id', belongs_tos: [],
            reverse_scope: { via: [{ table: 'nr_agreements', column: 'document_id' }] },
            columns: [{ name: 'id' }, { name: 'cover_attachment_id' }, { name: 'body_attachment_id' }]
          )
        end
        let(:nr_attachments) do
          TableConfig.from_symbol_keys(
            name: 'nr_attachments', primary_key: 'id', belongs_tos: [],
            reverse_scope: {
              via: [
                { table: 'nr_documents', column: 'cover_attachment_id' },
                { table: 'nr_documents', column: 'body_attachment_id' },
              ],
            },
            columns: [{ name: 'id' }, { name: 'name' }]
          )
        end
        let(:table_by_name) do
          [nr_agreements, nr_documents, nr_attachments].each_with_object({}) { |t, h| h[t.name] = t }
        end
        let(:attachments_ast) { QueryAstBuilder.run('nr_attachments', table_by_name, dump_target, logger) }

        before do
          raw_connection.query("DROP TABLE IF EXISTS nr_attachments, nr_documents, nr_agreements")
          raw_connection.query("CREATE TABLE nr_agreements (id INT PRIMARY KEY, tenant_id VARCHAR(8), document_id INT)")
          raw_connection.query(
            "CREATE TABLE nr_documents (id INT PRIMARY KEY, cover_attachment_id INT, body_attachment_id INT)"
          )
          raw_connection.query("CREATE TABLE nr_attachments (id INT PRIMARY KEY, name VARCHAR(32))")
          raw_connection.query("INSERT INTO nr_agreements VALUES (1, 't1', 10), (2, 't2', 20)")
          raw_connection.query("INSERT INTO nr_documents VALUES (10, 100, 101), (20, 200, 201)")
          raw_connection.query(<<~SQL)
            INSERT INTO nr_attachments VALUES
              (100, 't1 cover'), (101, 't1 body'),
              (200, 't2 cover'), (201, 't2 body')
          SQL
        end

        after do
          raw_connection.query("DROP TABLE IF EXISTS nr_attachments, nr_documents, nr_agreements")
        end

        it "extracts only the tenant's rows through the chain, with materialization intact" do
          rows = adapter.execute(attachments_ast).to_a

          expect(rows).to eq([["100", "t1 cover"], ["101", "t1 body"]])
          expect(log_output.string).not_to include("Disabling scope id-set materialization")
        end
      end

      # One integer and one UUID ID space in the same run.
      describe "two ID spaces against a live database" do
        let(:raw_connection) { adapter.send(:connection).send(:raw) }
        let(:org1) { '0b6f4c1e-0000-4000-8000-000000000001' }
        let(:org2) { '0b6f4c1e-0000-4000-8000-000000000002' }
        let(:dump_target) do
          Exwiw::DumpTarget.new(table_name: 'ids_tenants', ids: { 'default' => ['1'], 'org' => [org1] })
        end
        let(:table_by_name) do
          [
            TableConfig.from_symbol_keys(
              name: 'ids_tenants', primary_key: 'id', scope_column: 'id',
              columns: [{ name: 'id' }]
            ),
            TableConfig.from_symbol_keys(
              name: 'ids_projects', primary_key: 'id',
              belongs_tos: [{ table_name: 'ids_tenants', foreign_key: 'tenant_id' }],
              columns: [{ name: 'id' }, { name: 'tenant_id' }]
            ),
            TableConfig.from_symbol_keys(
              name: 'ids_organizations', primary_key: 'id', scope_column: 'id', id_space: 'org',
              columns: [{ name: 'id' }]
            ),
            TableConfig.from_symbol_keys(
              name: 'ids_members', primary_key: 'id',
              belongs_tos: [{ table_name: 'ids_organizations', foreign_key: 'organization_id' }],
              columns: [{ name: 'id' }, { name: 'organization_id' }]
            ),
          ].each_with_object({}) { |t, h| h[t.name] = t }
        end

        def extract(table_name)
          adapter.execute(QueryAstBuilder.run(table_name, table_by_name, dump_target, logger)).to_a
        end

        before do
          raw_connection.query("DROP TABLE IF EXISTS ids_members, ids_organizations, ids_projects, ids_tenants")
          raw_connection.query("CREATE TABLE ids_tenants (id INT PRIMARY KEY)")
          raw_connection.query("CREATE TABLE ids_projects (id INT PRIMARY KEY, tenant_id INT)")
          raw_connection.query("CREATE TABLE ids_organizations (id CHAR(36) PRIMARY KEY)")
          raw_connection.query("CREATE TABLE ids_members (id INT PRIMARY KEY, organization_id CHAR(36))")
          raw_connection.query("INSERT INTO ids_tenants VALUES (1), (2)")
          raw_connection.query("INSERT INTO ids_projects VALUES (10, 1), (11, 2)")
          raw_connection.query("INSERT INTO ids_organizations VALUES ('#{org1}'), ('#{org2}')")
          raw_connection.query("INSERT INTO ids_members VALUES (20, '#{org1}'), (21, '#{org2}')")
        end

        after do
          raw_connection.query("DROP TABLE IF EXISTS ids_members, ids_organizations, ids_projects, ids_tenants")
        end

        it "filters each table group by the values of its own ID space" do
          expect(extract('ids_projects')).to eq([["10", "1"]])
          expect(extract('ids_members')).to eq([["20", org1]])
          expect(adapter.compile_ast(QueryAstBuilder.run('ids_members', table_by_name, dump_target, logger))).to eq(
            "SELECT ids_members.id, ids_members.organization_id FROM ids_members " \
            "JOIN ids_organizations ON ids_members.organization_id = ids_organizations.id " \
            "AND ids_organizations.id = '#{org1}'"
          )
        end
      end

      describe "ancestors of a self-referencing table against a live database" do
        let(:log_output) { StringIO.new }
        let(:logger) { Logger.new(log_output) }
        let(:raw_connection) { adapter.send(:connection).send(:raw) }

        before do
          SelfReferencingTree.setup_statements(id_type: 'INT', text_type: 'VARCHAR(32)').each { |sql| raw_connection.query(sql) }
        end

        after do
          SelfReferencingTree::DROP_STATEMENTS.each { |sql| raw_connection.query(sql) }
        end

        it "keeps every ancestor once, with materialization intact" do
          rows = adapter.execute(SelfReferencingTree.extraction_ast('tree_categories', logger)).to_a

          expect(rows.map { |row| row.first.to_i }.sort).to eq(SelfReferencingTree::KEPT_IDS)
          expect(log_output.string).not_to include("Disabling scope id-set materialization")
        end
      end
    end
  end
end
