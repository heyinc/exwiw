# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "json"
require "active_record"
require "sqlite3"

require_relative "../script/database_config"

# Synthetic STI fixtures for edge cases where the real script/models.rb
# can't express the scenario (e.g. belongs_to only on parent, distinct
# belongs_tos on different children). Anonymous Class.new doesn't work
# here because AR reflections call `name.demodulize`.
module Exwiw
  module SchemaGeneratorStiFixtures
    class ParentWithBelongsTo < ::ActiveRecord::Base
      self.table_name = "orders"
      self.inheritance_column = nil
      belongs_to :shop, class_name: "::Shop"
    end

    class ChildOfParentWithBelongsTo < ParentWithBelongsTo
    end

    class ParentNoBelongsTo < ::ActiveRecord::Base
      self.table_name = "orders"
      self.inheritance_column = nil
    end

    class ChildBelongsToShop < ParentNoBelongsTo
      belongs_to :shop, class_name: "::Shop"
    end

    class ChildBelongsToUser < ParentNoBelongsTo
      belongs_to :user, class_name: "::User"
    end

    # Composite primary key model. `representative.primary_key` returns an Array
    # for these, which exwiw does not support; the generator must mark them
    # ignore:true instead of raising on the TableConfig type check.
    class CompositePkRecord < ::ActiveRecord::Base
      self.table_name = "composite_pk_records"
      self.primary_key = [:organization_id, :location_id]
    end
  end

  # Plain models backed by throwaway tables, used by the end-to-end tidy test
  # that applies a real DDL change to the live database and checks that tidy
  # reconciles the on-disk config to match. They are ::ActiveRecord::Base
  # descendants (not ApplicationRecord) so they stay out of the `models` list
  # the other examples build from `ApplicationRecord.descendants`.
  module SchemaGeneratorE2eFixtures
    class KeptTable < ::ActiveRecord::Base
      self.table_name = "e2e_kept"
    end

    class DoomedTable < ::ActiveRecord::Base
      self.table_name = "e2e_doomed"
    end

    class GeneratedLine < ::ActiveRecord::Base
      self.table_name = "generated_lines"
    end
  end

  # Real Rails multi-DB setup: two abstract bases wired through
  # `connects_to` against named entries in `ActiveRecord::Base.configurations`,
  # exactly as a `database.yml`-backed app would. This makes
  # `connection_db_config.name` return "primary" / "analytics", which is what
  # SchemaGenerator uses to bucket tables into per-database directories.
  module SchemaGeneratorMultiDbFixtures
    PRIMARY_DB_PATH = "tmp/test_multidb_primary.sqlite3"
    ANALYTICS_DB_PATH = "tmp/test_multidb_analytics.sqlite3"

    CONFIGURATIONS = {
      "test" => {
        "primary"   => { "adapter" => "sqlite3", "database" => PRIMARY_DB_PATH },
        "analytics" => { "adapter" => "sqlite3", "database" => ANALYTICS_DB_PATH },
      },
    }.freeze

    module_function

    # `connects_to` resolves against `ActiveRecord::Base.configurations` at
    # class-definition time, so the fixture classes are defined lazily — only
    # after the surrounding example group has set configurations and RAILS_ENV.
    def setup!
      FileUtils.mkdir_p("tmp")
      [PRIMARY_DB_PATH, ANALYTICS_DB_PATH].each { |p| File.delete(p) if File.exist?(p) }

      # `shops` carries a foreign key to a table in the *analytics* database
      # (`analytics_event_id`), so PrimaryModel can declare a cross-database
      # belongs_to that the generator must auto-ignore.
      SQLite3::Database.new(PRIMARY_DB_PATH).execute_batch(<<~SQL)
        CREATE TABLE shops (id INTEGER PRIMARY KEY, name TEXT, analytics_event_id INTEGER);
        CREATE TABLE schema_migrations (version TEXT NOT NULL PRIMARY KEY);
      SQL
      # Each database in a Rails multi-DB setup keeps its own migration
      # history, so analytics also gets a schema_migrations table.
      SQLite3::Database.new(ANALYTICS_DB_PATH).execute_batch(<<~SQL)
        CREATE TABLE analytics_events (id INTEGER PRIMARY KEY);
        CREATE TABLE schema_migrations (version TEXT NOT NULL PRIMARY KEY);
      SQL

      define_models!
    end

    def define_models!
      return if const_defined?(:PrimaryModel, false)

      # `connects_to` rejects anonymous classes, so name the class via
      # const_set before wiring the connection.
      primary_abstract = Class.new(::ActiveRecord::Base) { self.abstract_class = true }
      const_set(:PrimaryAbstract, primary_abstract)
      primary_abstract.connects_to(database: { writing: :primary })

      analytics_abstract = Class.new(::ActiveRecord::Base) { self.abstract_class = true }
      const_set(:AnalyticsAbstract, analytics_abstract)
      analytics_abstract.connects_to(database: { writing: :analytics })

      const_set(:AnalyticsModel, Class.new(analytics_abstract) { self.table_name = "analytics_events" })
      const_set(:PrimaryModel, Class.new(primary_abstract) do
        self.table_name = "shops"
        # belongs_to a model on the *analytics* connection: the target table is
        # bucketed into a different per-database directory, so the generator must
        # mark this relation ignore:true rather than emit a dangling edge.
        belongs_to :analytics_event,
                   class_name: "Exwiw::SchemaGeneratorMultiDbFixtures::AnalyticsModel",
                   foreign_key: "analytics_event_id",
                   optional: true
      end)
    end
  end

  RSpec.describe SchemaGenerator do
    before(:all) do
      ActiveRecord::Base.establish_connection(database_config(:sqlite))
      require_relative "../script/models"
    end

    after(:all) do
      ActiveRecord::Base.remove_connection
    end

    let(:models) { ApplicationRecord.descendants + [Transaction] }
    let(:output_dir) { @output_dir }

    around do |ex|
      Dir.mktmpdir do |dir|
        @output_dir = dir
        ex.run
      end
    end

    describe "#build_tables" do
      let(:tables) { described_class.new(models: models, output_dir: output_dir).build_tables }
      let(:tables_by_name) { tables.each_with_object({}) { |t, h| h[t.name] = t } }

      it "covers all non-abstract tables exactly once" do
        expect(tables_by_name.keys).to contain_exactly(
          "shops", "users", "products", "orders", "order_items",
          "transactions", "reviews", "system_announcements",
          "schema_migrations", "ar_internal_metadata",
        )
      end

      it "extracts the primary key" do
        expect(tables_by_name["shops"].primary_key).to eq("id")
      end

      it "extracts non-polymorphic belongs_tos" do
        belongs_tos = tables_by_name["users"].belongs_tos.map { |b| [b.table_name, b.foreign_key] }
        expect(belongs_tos).to contain_exactly(["shops", "shop_id"])
      end

      it "extracts column names" do
        expect(tables_by_name["shops"].column_names).to include("id", "name")
      end

      it "expands a polymorphic belongs_to into one entry per target table" do
        review = tables_by_name["reviews"]
        non_poly = review.belongs_tos.reject(&:polymorphic?).map { |b| [b.table_name, b.foreign_key] }
        poly = review.belongs_tos.select(&:polymorphic?)
          .map { |b| [b.table_name, b.foreign_key, b.foreign_type, b.type_value] }

        # `reviewable` is registered on both Product and Shop (`has_many :reviews,
        # as: :reviewable`), so a single polymorphic association expands into one
        # belongs_to per target, each carrying its own type_value.
        expect(non_poly).to contain_exactly(["users", "user_id"])
        expect(poly).to contain_exactly(
          ["products", "reviewable_id", "reviewable_type", "Product"],
          ["shops", "reviewable_id", "reviewable_type", "Shop"],
        )
      end
    end

    describe "STI belongs_to aggregation" do
      it "aggregates across STI subclasses when parent comes first" do
        ordered_models = [Transaction, PaymentTransaction, RefundTransaction]
        tables = described_class.new(models: ordered_models, output_dir: output_dir).build_tables
        transactions = tables.find { |t| t.name == "transactions" }

        belongs_tos = transactions.belongs_tos.map { |b| [b.table_name, b.foreign_key] }
        expect(belongs_tos).to contain_exactly(["orders", "order_id"])
      end

      it "aggregates across STI subclasses when subclasses come first" do
        ordered_models = [PaymentTransaction, RefundTransaction, Transaction]
        tables = described_class.new(models: ordered_models, output_dir: output_dir).build_tables
        transactions = tables.find { |t| t.name == "transactions" }

        belongs_tos = transactions.belongs_tos.map { |b| [b.table_name, b.foreign_key] }
        expect(belongs_tos).to contain_exactly(["orders", "order_id"])
      end

      it "captures a belongs_to defined only on the STI parent (inherited via reflection)" do
        models = [
          SchemaGeneratorStiFixtures::ParentWithBelongsTo,
          SchemaGeneratorStiFixtures::ChildOfParentWithBelongsTo,
        ]
        tables = described_class.new(models: models, output_dir: output_dir).build_tables

        belongs_tos = tables.first.belongs_tos.map { |b| [b.table_name, b.foreign_key] }
        expect(belongs_tos).to contain_exactly(["shops", "shop_id"])
      end

      it "retains distinct belongs_tos defined on separate STI children" do
        models = [
          SchemaGeneratorStiFixtures::ParentNoBelongsTo,
          SchemaGeneratorStiFixtures::ChildBelongsToShop,
          SchemaGeneratorStiFixtures::ChildBelongsToUser,
        ]
        tables = described_class.new(models: models, output_dir: output_dir).build_tables

        belongs_tos = tables.first.belongs_tos.map { |b| [b.table_name, b.foreign_key] }
        expect(belongs_tos).to contain_exactly(["shops", "shop_id"], ["users", "user_id"])
      end
    end

    describe "composite primary key" do
      before(:all) do
        ActiveRecord::Base.connection.execute(<<~SQL)
          CREATE TABLE IF NOT EXISTS composite_pk_records (
            organization_id INTEGER NOT NULL,
            location_id INTEGER NOT NULL,
            name TEXT,
            PRIMARY KEY (organization_id, location_id)
          )
        SQL
      end

      after(:all) do
        ActiveRecord::Base.connection.execute("DROP TABLE IF EXISTS composite_pk_records")
      end

      let(:table) do
        described_class
          .new(models: [SchemaGeneratorStiFixtures::CompositePkRecord], output_dir: output_dir)
          .build_tables
          .find { |t| t.name == "composite_pk_records" }
      end

      it "emits the table with ignore:true and no primary_key" do
        expect(table.ignore).to eq(true)
        expect(table.primary_key).to be_nil
      end

      it "tags the table with the unsupported_composite_primary_key type" do
        expect(table.type).to eq(TableConfig::UNSUPPORTED_COMPOSITE_PRIMARY_KEY)
      end

      it "records that exwiw does not support composite primary keys in the comment" do
        expect(table.comment).to include("does not support composite primary keys")
        expect(table.comment).to include("organization_id", "location_id")
      end

      it "still captures columns" do
        expect(table.column_names).to include("organization_id", "location_id", "name")
      end
    end

    describe "multi-database support" do
      before(:all) do
        @previous_env = ENV["RAILS_ENV"]
        @previous_configs = ActiveRecord::Base.configurations
        ENV["RAILS_ENV"] = "test"
        ActiveRecord::Base.configurations = SchemaGeneratorMultiDbFixtures::CONFIGURATIONS
        SchemaGeneratorMultiDbFixtures.setup!
      end

      after(:all) do
        ActiveRecord::Base.configurations = @previous_configs
        ENV["RAILS_ENV"] = @previous_env
      end

      let(:multidb_models) do
        [
          SchemaGeneratorMultiDbFixtures::PrimaryModel,
          SchemaGeneratorMultiDbFixtures::AnalyticsModel,
        ]
      end

      describe "#build_table_groups" do
        let(:groups) { described_class.new(models: multidb_models, output_dir: output_dir).build_table_groups }

        it "buckets tables by their database config name" do
          expect(groups.keys).to contain_exactly("primary", "analytics")
        end

        it "places each model's table in its own database group" do
          expect(groups["primary"].map(&:name)).to include("shops")
          expect(groups["analytics"].map(&:name)).to include("analytics_events")
        end

        it "emits each database's own rails-managed schema_migrations table" do
          expect(groups["primary"].map(&:name)).to include("schema_migrations")
          expect(groups["analytics"].map(&:name)).to include("schema_migrations")
        end

        it "collapses into a single nil-keyed group for a single-database setup" do
          single = described_class.new(models: [SchemaGeneratorMultiDbFixtures::PrimaryModel], output_dir: output_dir)
          expect(single.build_table_groups.keys).to eq([nil])
        end
      end

      describe "cross-database belongs_to" do
        let(:groups) { described_class.new(models: multidb_models, output_dir: output_dir).build_table_groups }
        let(:shops_belongs_to) do
          groups["primary"].find { |t| t.name == "shops" }
            .belongs_tos.find { |b| b.table_name == "analytics_events" }
        end

        it "is emitted with ignore:true and a cross_database ignore_type" do
          expect(shops_belongs_to).not_to be_nil
          expect(shops_belongs_to.foreign_key).to eq("analytics_event_id")
          expect(shops_belongs_to.ignore).to eq(true)
          expect(shops_belongs_to.ignore_type).to eq(SchemaGenerator::CROSS_DATABASE_IGNORE_TYPE)
        end

        it "records why in the comment and points at a per-table scope_column" do
          expect(shops_belongs_to.comment).to include("analytics", "primary", 'scope_column: "analytics_event_id"')
        end

        it "keeps the foreign-key column exported even though the relation is ignored" do
          expect(groups["primary"].find { |t| t.name == "shops" }.column_names)
            .to include("analytics_event_id")
        end

        it "is dropped from extraction once loaded, so it never crashes dependency resolution" do
          shops = groups["primary"].find { |t| t.name == "shops" }
          reloaded = TableConfig.from(JSON.parse(shops.to_hash.to_json)).reject_ignored_members!
          expect(reloaded.belongs_tos.map(&:table_name)).not_to include("analytics_events")
        end

        it "is surfaced by .cross_database_belongs_tos for the rake task summary" do
          summary = described_class.cross_database_belongs_tos(groups)
          expect(summary).to include(
            { table: "shops", foreign_key: "analytics_event_id", target: "analytics_events" }
          )
        end

        it "reports nothing for a single-database setup" do
          single = described_class.new(models: [Shop], output_dir: output_dir).build_table_groups
          expect(described_class.cross_database_belongs_tos(single)).to eq([])
        end
      end

      describe "#generate!" do
        it "writes each database's tables into its own subdirectory" do
          described_class.new(models: multidb_models, output_dir: output_dir).generate!

          expect(Dir[File.join(output_dir, "primary", "*.json")].map { |p| File.basename(p) })
            .to contain_exactly("shops.json", "schema_migrations.json")
          expect(Dir[File.join(output_dir, "analytics", "*.json")].map { |p| File.basename(p) })
            .to contain_exactly("analytics_events.json", "schema_migrations.json")
        end
      end

      describe "#tidy!" do
        it "tidies each database's own subdirectory" do
          described_class.new(models: multidb_models, output_dir: output_dir).generate!
          stale_path = File.join(output_dir, "primary", "legacy_things.json")
          File.write(stale_path, JSON.pretty_generate(
            "name" => "legacy_things",
            "primary_key" => "id",
            "belongs_tos" => [],
            "columns" => [{ "name" => "id" }],
          ) + "\n")

          result = described_class.new(models: multidb_models, output_dir: output_dir).tidy!

          expect(File).not_to exist(stale_path)
          expect(File).to exist(File.join(output_dir, "primary", "shops.json"))
          expect(File).to exist(File.join(output_dir, "analytics", "analytics_events.json"))
          expect(result.removed_tables).to contain_exactly("legacy_things")
        end
      end
    end

    describe "#generate!" do
      it "writes one JSON file per table" do
        described_class.new(models: models, output_dir: output_dir).generate!

        expect(Dir[File.join(output_dir, "*.json")].map { |p| File.basename(p) }).to contain_exactly(
          "shops.json", "users.json", "products.json", "orders.json", "order_items.json",
          "transactions.json", "reviews.json", "system_announcements.json",
          "schema_migrations.json", "ar_internal_metadata.json",
        )
      end

      it "preserves allow_unmasked and allow_guessable_credential on rerun" do
        existing_path = File.join(output_dir, "users.json")
        described_class.new(models: [User], output_dir: output_dir, safe_new_columns: false).generate!
        existing = JSON.parse(File.read(existing_path))
        existing["columns"].find { |c| c["name"] == "email" }["allow_unmasked"] = true
        existing["columns"].find { |c| c["name"] == "name" }.merge!("replace_with" => "x", "allow_guessable_credential" => true)
        File.write(existing_path, JSON.pretty_generate(existing))

        described_class.new(models: [User], output_dir: output_dir).generate!

        columns = JSON.parse(File.read(existing_path))["columns"]
        expect(columns.find { |c| c["name"] == "email" }).to eq("name" => "email", "allow_unmasked" => true)
        expect(columns.find { |c| c["name"] == "name" }).to include("allow_guessable_credential" => true)
      end

      it "preserves user-customized filter on rerun" do
        existing_path = File.join(output_dir, "shops.json")
        existing = {
          "name" => "shops",
          "primary_key" => "id",
          "filter" => "shops.id > 0",
          "belongs_tos" => [],
          "columns" => [{ "name" => "id" }, { "name" => "name" }],
        }
        File.write(existing_path, JSON.pretty_generate(existing))

        described_class.new(models: [Shop], output_dir: output_dir).generate!

        result = JSON.parse(File.read(existing_path))
        expect(result["filter"]).to eq("shops.id > 0")
      end

      it "matches snapshot fixtures" do
        described_class.new(models: models, output_dir: output_dir, safe_new_columns: false).generate!

        fixtures = Dir[File.join("spec/schema_output_snapshots", "*.json")].sort
        expect(fixtures).not_to be_empty, "no snapshot fixtures found under spec/schema_output_snapshots"

        fixtures.each do |fixture_path|
          actual_path = File.join(output_dir, File.basename(fixture_path))
          expect(File).to exist(actual_path), "missing generated file: #{actual_path}"

          actual = JSON.parse(File.read(actual_path))
          expected = JSON.parse(File.read(fixture_path))
          expect(actual).to eq(expected), "snapshot mismatch in #{File.basename(fixture_path)}"
        end
      end
    end

    describe "safe mode" do
      def generate_safe(models_to_use = models)
        described_class.new(models: models_to_use, output_dir: output_dir, safe_new_columns: true).generate!
      end

      def config_for(table_name)
        JSON.parse(File.read(File.join(output_dir, "#{table_name}.json")))
      end

      it "masks each column with a default its type can hold and flags it for a decision" do
        generate_safe([User])

        expect(config_for("users")["columns"]).to eq([
          { "name" => "id", "needs_mask_decision" => true },
          { "name" => "name", "replace_with" => "masked-{id}", "needs_mask_decision" => true },
          { "name" => "email", "replace_with" => "masked-{id}@example.com", "needs_mask_decision" => true },
          { "name" => "shop_id", "needs_mask_decision" => true },
          { "name" => "created_at", "replace_with" => "2000-01-01 00:00:00", "needs_mask_decision" => true },
          { "name" => "updated_at", "replace_with" => "2000-01-01 00:00:00", "needs_mask_decision" => true },
        ])
      end

      context "for a generated column" do
        before(:all) do
          ActiveRecord::Base.connection.execute(<<~SQL)
            CREATE TABLE IF NOT EXISTS generated_lines (
              id INTEGER PRIMARY KEY,
              quantity INTEGER NOT NULL,
              total INTEGER GENERATED ALWAYS AS (quantity * 2) VIRTUAL
            )
          SQL
        end

        after(:all) do
          ActiveRecord::Base.connection.execute("DROP TABLE IF EXISTS generated_lines")
        end

        it "emits it as ignored, since no INSERT can set it" do
          generate_safe([SchemaGeneratorE2eFixtures::GeneratedLine])

          expect(config_for("generated_lines")["columns"]).to eq([
            { "name" => "id", "needs_mask_decision" => true },
            { "name" => "quantity", "replace_with" => 0, "needs_mask_decision" => true },
            TableColumn.generated_entry("total").transform_keys(&:to_s),
          ])
        end
      end

      it "masks a numeric column with a number, not with text" do
        generate_safe([Product])

        price = config_for("products")["columns"].find { |c| c["name"] == "price" }
        expect(price["replace_with"]).to eq(0)
      end

      it "masks with the column's own default rather than the per-type constant" do
        # order_items.quantity is `default: 1`, and masking it with 0 would give
        # the dump a value the application never chose for a new row.
        generate_safe([OrderItem])

        quantity = config_for("order_items")["columns"].find { |c| c["name"] == "quantity" }
        expect(quantity["replace_with"]).to eq(1)
      end

      it "leaves the generated config unchanged when off" do
        described_class.new(models: [User], output_dir: output_dir, safe_new_columns: false).generate!

        expect(config_for("users")["columns"]).to eq([
          { "name" => "id" }, { "name" => "name" }, { "name" => "email" },
          { "name" => "shop_id" }, { "name" => "created_at" }, { "name" => "updated_at" },
        ])
      end

      it "emits no constant mask when the table's indexes cannot be read" do
        # Failing open here would put constant masks back on unique columns and
        # break the restore, so an unreadable index list is treated as "every
        # column is unique".
        allow(User.connection).to receive(:indexes).and_raise(ActiveRecord::StatementInvalid)

        expect { generate_safe([User]) }.to output(/treating every column as unique-indexed/).to_stderr

        columns = config_for("users")["columns"].to_h { |c| [c["name"], c["replace_with"]] }
        expect(columns["created_at"]).to be_nil
        # A text mask interpolates the primary key, so it stays unique per row.
        expect(columns["name"]).to eq("masked-{id}")
      end

      it "keeps a decision a human already made and only flags what is new" do
        generate_safe([User])
        path = File.join(output_dir, "users.json")
        resolved = JSON.parse(File.read(path))
        resolved["columns"] = resolved["columns"].map do |column|
          case column["name"]
          when "name" then { "name" => "name", "replace_with" => "masked-{id}", "comment" => "PII" }
          when "email" then { "name" => "email" }
          else column.reject { |key, _| key == "needs_mask_decision" }
          end
        end
        File.write(path, JSON.pretty_generate(resolved) + "\n")

        # A migration adds a column; only that one comes back flagged. Stub the
        # column object too, not just the name, or the new column would come back
        # unmasked simply because the generator could not resolve its type.
        # `array?` is PostgreSQL-only, which is why the generator asks with
        # respond_to? — the double is the generic column, without it.
        memo = instance_double(
          ActiveRecord::ConnectionAdapters::Column,
          name: "memo", type: :string, limit: nil, virtual?: false,
        )
        allow(User).to receive(:column_names).and_return(User.column_names + ["memo"])
        allow(User).to receive(:columns).and_return(User.columns + [memo])
        generate_safe([User])

        columns = config_for("users")["columns"]
        expect(columns.find { |c| c["name"] == "name" })
          .to eq({ "name" => "name", "replace_with" => "masked-{id}", "comment" => "PII" })
        expect(columns.find { |c| c["name"] == "email" }).to eq({ "name" => "email" })
        expect(columns.find { |c| c["name"] == "memo" })
          .to eq({ "name" => "memo", "replace_with" => "masked-{id}", "needs_mask_decision" => true })
      end
    end

    describe "#tidy!" do
      def write_config(name, hash)
        File.write(File.join(output_dir, "#{name}.json"), JSON.pretty_generate(hash) + "\n")
      end

      it "deletes the config file of a table that no longer exists" do
        described_class.new(models: models, output_dir: output_dir).generate!
        write_config("legacy_things", {
          "name" => "legacy_things",
          "primary_key" => "id",
          "belongs_tos" => [],
          "columns" => [{ "name" => "id" }, { "name" => "value" }],
        })

        result = described_class.new(models: models, output_dir: output_dir).tidy!

        expect(File).not_to exist(File.join(output_dir, "legacy_things.json"))
        expect(File).to exist(File.join(output_dir, "shops.json"))
        expect(result.removed_tables).to contain_exactly("legacy_things")
        expect(result.removed_columns).to be_empty
      end

      it "drops columns that the table no longer has from a surviving config" do
        write_config("shops", {
          "name" => "shops",
          "primary_key" => "id",
          "belongs_tos" => [],
          "columns" => [
            { "name" => "id" },
            { "name" => "name", "replace_with" => "masked" },
            { "name" => "ghost_column" },
          ],
        })

        result = described_class.new(models: [Shop], output_dir: output_dir).tidy!

        written = JSON.parse(File.read(File.join(output_dir, "shops.json")))
        expect(written["columns"].map { |c| c["name"] }).not_to include("ghost_column")
        expect(written["columns"].map { |c| c["name"] }).to include("id", "name")
        expect(result.removed_columns).to eq("shops" => ["ghost_column"])
        expect(result.removed_tables).to be_empty
      end

      it "preserves hand-edited attributes on surviving columns" do
        write_config("shops", {
          "name" => "shops",
          "primary_key" => "id",
          "belongs_tos" => [],
          "columns" => [
            { "name" => "id" },
            { "name" => "name", "replace_with" => "masked", "comment" => "PII" },
            { "name" => "ghost_column" },
          ],
        })

        described_class.new(models: [Shop], output_dir: output_dir).tidy!

        written = JSON.parse(File.read(File.join(output_dir, "shops.json")))
        name_column = written["columns"].find { |c| c["name"] == "name" }
        expect(name_column["replace_with"]).to eq("masked")
        expect(name_column["comment"]).to eq("PII")
      end

      it "reports nothing and leaves files intact when the config already matches the schema" do
        described_class.new(models: models, output_dir: output_dir).generate!
        before = Dir[File.join(output_dir, "*.json")].sort.map { |p| [File.basename(p), File.read(p)] }

        result = described_class.new(models: models, output_dir: output_dir).tidy!

        expect(result).to be_empty
        after = Dir[File.join(output_dir, "*.json")].sort.map { |p| [File.basename(p), File.read(p)] }
        expect(after).to eq(before)
      end

      # tidy reconciles against the live database, not against the models. A
      # table that still exists in the database but has lost (or never had) a
      # model must keep its config; only its genuinely-absent columns are
      # pruned. Reconciling against `build_table_groups` (model-driven) would
      # wrongly delete this config file.
      context "for a table that exists in the database but has no model" do
        before(:all) do
          ActiveRecord::Base.connection.execute(<<~SQL)
            CREATE TABLE IF NOT EXISTS orphan_records (
              id INTEGER PRIMARY KEY,
              kept TEXT
            )
          SQL
        end

        after(:all) do
          ActiveRecord::Base.connection.execute("DROP TABLE IF EXISTS orphan_records")
        end

        it "keeps the config and prunes only the columns missing from the database" do
          write_config("orphan_records", {
            "name" => "orphan_records",
            "primary_key" => "id",
            "belongs_tos" => [],
            "columns" => [
              { "name" => "id" },
              { "name" => "kept", "replace_with" => "masked" },
              { "name" => "ghost_column" },
            ],
          })

          # No model maps to orphan_records, so a model-driven reconcile would
          # delete the file. Pass only Shop to make that unambiguous.
          result = described_class.new(models: [Shop], output_dir: output_dir).tidy!

          path = File.join(output_dir, "orphan_records.json")
          expect(File).to exist(path)
          expect(result.removed_tables).to be_empty

          written = JSON.parse(File.read(path))
          column_names = written["columns"].map { |c| c["name"] }
          expect(column_names).to include("id", "kept")
          expect(column_names).not_to include("ghost_column")
          expect(written["columns"].find { |c| c["name"] == "kept" }["replace_with"]).to eq("masked")
          expect(result.removed_columns).to eq("orphan_records" => ["ghost_column"])
        end
      end
    end

    # End-to-end: start from config that `generate!` produced against the live
    # schema, apply a real DDL change to the database (drop a table, drop a
    # column), then check that `tidy!` reconciles the on-disk config to match.
    # Unlike the focused `#tidy!` examples above (which hand-write config with
    # made-up names), this drives the generate -> schema-change -> tidy flow
    # against actual tables.
    describe "reconciling config after a real schema change" do
      before(:all) do
        conn = ActiveRecord::Base.connection
        conn.execute("DROP TABLE IF EXISTS e2e_kept")
        conn.execute("DROP TABLE IF EXISTS e2e_doomed")
        conn.execute("CREATE TABLE e2e_kept (id INTEGER PRIMARY KEY, name TEXT, doomed_col TEXT)")
        conn.execute("CREATE TABLE e2e_doomed (id INTEGER PRIMARY KEY)")
      end

      after(:all) do
        conn = ActiveRecord::Base.connection
        conn.execute("DROP TABLE IF EXISTS e2e_kept")
        conn.execute("DROP TABLE IF EXISTS e2e_doomed")
      end

      it "deletes config for a dropped table and prunes a dropped column" do
        e2e_models = [
          SchemaGeneratorE2eFixtures::KeptTable,
          SchemaGeneratorE2eFixtures::DoomedTable,
        ]
        kept_path = File.join(output_dir, "e2e_kept.json")
        doomed_path = File.join(output_dir, "e2e_doomed.json")
        column_names = ->(path) { JSON.parse(File.read(path))["columns"].map { |c| c["name"] } }

        # 1. Generate config from the real schema.
        described_class.new(models: e2e_models, output_dir: output_dir).generate!
        expect(File).to exist(doomed_path)
        expect(column_names.call(kept_path)).to include("id", "name", "doomed_col")

        # 2. Apply a real schema change to the live database.
        conn = ActiveRecord::Base.connection
        conn.execute("DROP TABLE e2e_doomed")
        conn.execute("ALTER TABLE e2e_kept DROP COLUMN doomed_col")
        conn.schema_cache.clear!
        e2e_models.each(&:reset_column_information)

        # 3. Tidy reconciles the on-disk config to the new schema.
        result = described_class.new(models: e2e_models, output_dir: output_dir).tidy!

        expect(File).not_to exist(doomed_path)
        expect(File).to exist(kept_path)
        expect(column_names.call(kept_path)).to contain_exactly("id", "name")
        expect(result.removed_tables).to contain_exactly("e2e_doomed")
        expect(result.removed_columns).to eq("e2e_kept" => ["doomed_col"])
      end
    end

    describe "profile overlays" do
      let(:profiles) { ["dev"] }

      def generator(models_list = models)
        described_class.new(models: models_list, output_dir: output_dir, profiles: profiles)
      end

      def overlay_path(name)
        File.join(output_dir, "#{name}.dev.json")
      end

      def write_overlay(name, hash)
        File.write(overlay_path(name), JSON.pretty_generate(hash) + "\n")
      end

      it "leaves overlays untouched on generate and tidy, and never writes one" do
        generator.generate!
        overlay = { "name" => "users", "filter" => "users.id < 10", "columns" => [{ "name" => "email", "replace_with" => nil }] }
        write_overlay("users", overlay)
        before = File.read(overlay_path("users"))

        generator.generate!
        result = generator.tidy!

        expect(File.read(overlay_path("users"))).to eq(before)
        expect(result).to be_empty
        expect(Dir[File.join(output_dir, "*.dev.json")]).to eq([overlay_path("users")])
      end

      it "treats an overlay as a base file when its profile is not declared" do
        generator.generate!
        write_overlay("users", { "name" => "ghost_table", "primary_key" => "id", "columns" => [{ "name" => "id" }] })

        described_class.new(models: models, output_dir: output_dir).tidy!

        expect(File).not_to exist(overlay_path("users"))
      end

      it "prunes overlay entries for removed columns and deletes overlays of removed tables, keeping the rest as written" do
        generator.generate!
        File.write(File.join(output_dir, "legacy_things.json"), JSON.pretty_generate(
          "name" => "legacy_things", "primary_key" => "id", "columns" => [{ "name" => "id" }],
        ))
        write_overlay("legacy_things", { "name" => "legacy_things", "ignore" => true })
        users = JSON.parse(File.read(File.join(output_dir, "users.json")))
        users["columns"] << { "name" => "legacy_col" }
        File.write(File.join(output_dir, "users.json"), JSON.pretty_generate(users))
        write_overlay("users", {
          "name" => "users",
          "filter" => nil,
          "columns" => [{ "name" => "legacy_col", "raw_sql" => "'x'" }, { "name" => "email", "replace_with" => "x" }],
        })

        result = generator.tidy!

        expect(File).not_to exist(overlay_path("legacy_things"))
        expect(JSON.parse(File.read(overlay_path("users")))).to eq(
          "name" => "users", "filter" => nil, "columns" => [{ "name" => "email", "replace_with" => "x" }],
        )
        expect(result.removed_overlay_entries).to contain_exactly("dev:legacy_things", "dev:users.columns.legacy_col")
      end

      it "fails tidy on an overlay with an unknown key instead of rewriting it" do
        generator.generate!
        write_overlay("users", { "name" => "users", "filtr" => "users.id < 10" })
        before = File.read(overlay_path("users"))

        expect { generator.tidy! }.to raise_error(UnknownConfigKeyError, /Unknown key 'filtr' in overlay/)
        expect(File.read(overlay_path("users"))).to eq(before)
      end

      it "refuses to write a table whose file name would be an overlay" do
        expect { generator.write_files(output_dir, [TableConfig.from("name" => "users.dev", "primary_key" => "id", "columns" => [{ "name" => "id" }])]) }
          .to raise_error(ArgumentError, /overlay of profile 'dev'/)
      end
    end
  end
end
