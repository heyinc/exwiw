require "spec_helper"
require "fileutils"
require "tmpdir"

module Exwiw
  # End-to-end check: force the MySQL adapter onto the trilogy driver, run a full
  # export, and assert the generated insert-* files match the committed mysql
  # snapshot (which was produced with the mysql2 driver). This proves the dump is
  # the same regardless of which MySQL driver exwiw connected through.
  RSpec.describe "exporting MySQL via the trilogy driver" do
    snapshot_dir = "spec/insert_output_snapshots/mysql"

    let(:connection_config) do
      ConnectionConfig.new(
        adapter: "mysql",
        database_name: "exwiw_test",
        host: "127.0.0.1", port: 3306,
        user: "root", password: "rootpassword",
      )
    end

    around do |ex|
      Dir.mktmpdir do |dir|
        @output_dir = dir
        ex.run
      end
    end

    it "produces the same insert-* output as the mysql2 driver" do
      allow(Adapter::MysqlClient).to receive(:detect_driver).and_return(:trilogy)

      # Guard: the stub must actually force trilogy (building a client is lazy and
      # does not open a connection), otherwise this test would silently re-run the
      # mysql2 path and prove nothing.
      expect(Adapter::MysqlClient.new(connection_config).driver).to eq(:trilogy)
      expect(Adapter::MysqlAdapter::KeySlicedResult).to receive(:new).at_least(:once).and_call_original

      runner = Runner.new(
        **runner_inputs(connection_config: connection_config, schema_dir: "e2e/mysql-schema"),
        output_dir: @output_dir,
        dump_target: DumpTarget.new(table_name: "shops", ids: ["1"]),
        output_format: "insert",
        logger: ::Logger.new(nil),
      )
      runner.run

      actual_paths = Dir[File.join(@output_dir, "insert-*")].sort
      snapshot_paths = Dir[File.join(snapshot_dir, "insert-*")].sort

      expect(actual_paths.map { |p| File.basename(p) })
        .to eq(snapshot_paths.map { |p| File.basename(p) })

      snapshot_paths.each do |snapshot_path|
        basename = File.basename(snapshot_path)
        actual = File.read(File.join(@output_dir, basename))
        expected = File.read(snapshot_path)
        expect(actual).to eq(expected), "trilogy export differs from the mysql snapshot in #{basename}"
      end
    end
  end
end
