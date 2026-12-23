#!/bin/bash

set -e

export FROM_DATABASE_NAME="exwiw_scenario_prod_db"
export TO_DATABASE_NAME="exwiw_scenario_dev_dml_only_db"
DML_USER="exwiw_dml_only"
DML_PASSWORD="dmlpassword"

if [ -n "$CI" ]; then
  MYSQL_CMD="mysql -h 127.0.0.1 -P 3306 -u root -prootpassword"
else
  MYSQL_CMD="docker compose exec -T -e MYSQL_PWD=rootpassword mysql mysql -u root"
fi

$MYSQL_CMD -e "DROP DATABASE IF EXISTS ${FROM_DATABASE_NAME}; CREATE DATABASE ${FROM_DATABASE_NAME};"
$MYSQL_CMD -e "DROP DATABASE IF EXISTS ${TO_DATABASE_NAME}; CREATE DATABASE ${TO_DATABASE_NAME};"
$MYSQL_CMD "${FROM_DATABASE_NAME}" < seed/mysql-dump.sql

$MYSQL_CMD -e "DROP USER IF EXISTS '${DML_USER}'@'%'; CREATE USER '${DML_USER}'@'%' IDENTIFIED BY '${DML_PASSWORD}';"
$MYSQL_CMD -e "GRANT SELECT, INSERT, UPDATE, DELETE ON ${FROM_DATABASE_NAME}.* TO '${DML_USER}'@'%';"

export DATABASE_PASSWORD="${DML_PASSWORD}"
bundle exec exe/exwiw \
  --adapter=mysql \
  --host=127.0.0.1 \
  --port=3306 \
  --user="${DML_USER}" \
  --database="${FROM_DATABASE_NAME}" \
  --schema-dir=e2e/mysql-schema \
  --target-table=shops \
  --ids=1 \
  --output-dir=tmp/mysql-dml-only \
  --log-level=debug

for file in tmp/mysql-dml-only/insert-*.sql; do
  echo "Run ${file}"
  $MYSQL_CMD "${TO_DATABASE_NAME}" < "${file}"
done

SHOP_COUNT=$($MYSQL_CMD -N -B "${TO_DATABASE_NAME}" -e "SELECT COUNT(*) FROM shops;" | tr -d '[:space:]')
if [ "${SHOP_COUNT}" != "1" ]; then
  echo "✗ Expected 1 shop after import, got ${SHOP_COUNT}"
  exit 1
fi
echo "✓ A DML-only user exports the schema and the rows"
