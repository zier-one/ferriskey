# Dense Entity Relation Audit

## Method

- Started a fresh PostgreSQL 18.2 database and applied every SQLx migration.
- Generated a dense scaffold with `sea-orm-cli 2.0.4 generate entity --entity-format dense`.
- Excluded the three documented SQL-only tables (`security_event_chain_heads`,
  `user_token_revocations`, `login_mail_outbox`). The checked-in `core/src/entity/`
  files are hand-maintained dense source: codegen is a scaffolding/review aid, and
  the relation decisions below are applied by hand rather than re-running codegen
  over the entities. The documented scaffold command and review notes live in
  `sh/generate-entities.sh`.
- Parsed the previous expanded entities (`upstream/main`) and the dense
  entities, then compared:
  - every `Relation` arm and `Related` implementation;
  - relation kind, target entity, `from`/`to` columns, and `via` junction;
  - every mapped column name and type.

## Inventory

| Item | Count |
| --- | ---: |
| Old entities | 76 |
| New dense entity files | 76 |
| Old `Relation` arms | 210 |
| Old `Related` implementations | 206 |
| New dense relation fields (after reconciliation) | 238 |
| Old columns missing from dense entities | 0 |
| Column type differences | 1 (`clients.require_pkce`: `Option<bool>` -> `bool`) |

The one column type difference matches the migrated schema (`require_pkce NOT NULL`
with a default) and caused the two expected client repository/mapper compile fixes.

## Accepted Codegen Behavior

- **Direct junction-table relations are not exposed; only many-to-many `via`
  relations are kept.** `clients` and `client_scopes` no longer have a direct
  `has_many` to `client_scope_mappings`; application code accesses the mapping
  table directly through its own entity and uses the `via` relation for the
  many-to-many path. The old direct relation had no callers and is intentionally
  not restored.

## Reconciliations

The raw codegen scaffold had relation and uniqueness issues; the checked-in dense
entities are hand-maintained and reconciled against the previous entity graph and
schema. A detailed explanation with schema examples and root-cause analysis is in
[`codegen-relation-issues.md`](./codegen-relation-issues.md).

1. **`realm_resource_owners` `via` relations displaced direct relations**
   - Codegen treated `realm_resource_owners` as a junction table between `realms`
     and `clients`, adding `via` relations and dropping the existing direct
     foreign-key relations (`clients.Realms` `belongs_to`, `realms.Clients`
     `has_many`).
   - The dense entities keep the direct FK relations on `clients` and `realms`, and
     model `realm_resource_owners` as its own assignment entity with
     `belongs_to clients/realms` (its PK is `(realm_id, uri)`; `client_id` is the
     resource owner).

2. **Codegen misclassified `realms.users` as `has_one` and `users.realm_id` as unique**
   - Composite expression indexes containing `realm_id` made codegen infer a
     unique column, but users are not unique per realm.
   - The hand-maintained entities keep `realms.users` as `has_many` and omit
     `#[sea_orm(unique)]` from `users.realm_id`, matching both the schema and the
     previous entity.

## Intentional Cardinality Correction

- `realms.portal_layouts` was previously hand-written as `has_one`; the schema
  and dense codegen model it as `has_many` (a realm can define multiple layouts,
  with only the default layout partially unique). The dense entity keeps
  `has_many`.

## Verified Preserved Relations

- Both legacy `via` relations (`clients` <-> `client_scopes` through
  `client_scope_mappings`) match the generated `#[sea_orm(has_many, via = ...)]`
  fields and their junction table name.
- Self-reference: `organization_groups` (`Parent` `belongs_to` itself) maps to
  the generated `self_ref` relation with `from = parent_group_id`, `to = id`.
- Duplicate-target entities (`auth_sessions -> user_sessions`,
  `realm_settings -> email_templates`) keep explicit numbered
  `relation_enum` names and match their previous `Relation` arms.
- 30 additional schema-derived inverse relations not present in the previous
  hand-maintained entities are retained from codegen; they do not displace any
  previous relation.

## Codegen Reproducibility

A second codegen run with the same three excluded tables differs from the
committed entities only in the documented reconciliations above and the comments
in `core/src/entity/mod.rs`.

## Validation

- `cargo check --workspace --all-targets --locked` — passed
- `cargo clippy --workspace --exclude ferriskey-client --all-targets --locked -- -D warnings` — passed
- `cargo fmt --all -- --check` — passed
- `cargo test -p ferriskey-core --lib --locked` — 1528 passed, 293 ignored
- PostgreSQL-backed client repository tests (`client_postgres_repository`,
  `--ignored`) — 17 passed
