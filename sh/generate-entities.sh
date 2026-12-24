#!/usr/bin/env bash
# Regenerate SeaORM 2 dense entities from a migration-built PostgreSQL database.
#
# This script is a scaffolding and review aid. core/src/entity/ is checked-in,
# hand-maintained dense Rust source; do not blindly overwrite it. Diff the output
# against core/src/entity and preserve the documented hand-maintained relations.
#
# Usage:
#   DATABASE_URL=postgres://... ./sh/generate-entities.sh [output-dir]
set -euo pipefail

database_url="${DATABASE_URL:?DATABASE_URL must point to a migrated PostgreSQL database}"
output_dir="${1:-/tmp/ferriskey-entities}"

# Tables intentionally excluded from entity generation:
#
# - seaql_migrations: migration metadata, never an entity.
# - security_event_chain_heads: SQL-only audit-chain head; a single CTE serializes
#   concurrent writers, so it must not be exposed as an ordinary ORM entity.
# - user_token_revocations: SQL-only not-before revocation marker written with raw
#   SQL and database clock semantics.
# - login_mail_outbox: lease-based delivery outbox whose claim/retry/complete paths
#   use PostgreSQL-specific locking and CTE SQL; no ORM entity existed before.
ignore_tables=(
  seaql_migrations
  security_event_chain_heads
  user_token_revocations
  login_mail_outbox
)

# Review notes for known codegen heuristics that must not be copied over the
# hand-maintained entities (see
# openspec/changes/adopt-seaorm-2-best-practices/relation-audit.md):
#
# - clients / realms: keep the direct clients.realm_id <-> realms.id FK relations.
#   Codegen misclassifies realm_resource_owners (PK (realm_id, uri)) as a
#   realms <-> clients junction table and would replace them with a wrong
#   `via = "realm_resource_owners"` relation. Keep realm_resource_owners as its
#   own assignment entity with belongs_to clients/realms.
# - clients / client_scopes: keep the `via = "client_scope_mappings"` many-to-many
#   relations; application code does not use a direct relation to the mapping table.
# - users / realms: sea-schema 0.18.1 misreads the composite expression unique
#   index on (realm_id, lower(username)), infers users.realm_id as unique, and
#   emits `users.realm_id` unique plus `realms.users: HasOne`. Keep realm_id
#   non-unique and realms.users as HasMany.
rm -rf "$output_dir"
mkdir -p "$output_dir"

sea-orm-cli generate entity \
  --entity-format dense \
  --database-url "$database_url" \
  --output-dir "$output_dir" \
  --ignore-tables "$(IFS=,; echo "${ignore_tables[*]}")" \
  --with-serde none

echo "Generated dense entities into $output_dir"
echo "Ignored tables: ${ignore_tables[*]}"
