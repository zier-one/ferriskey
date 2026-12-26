# Proposal: incremental migration of entities to SeaORM 2 dense format

Proposal to migrate FerrisKey's entity layer to SeaORM 2's dense format
(`#[sea_orm::model]`) in a series of smaller pull requests. Feedback on the
plan would be welcome before opening them.

## Why

`core/src/entity/` currently has 76 entities, mostly in SeaORM 1's expanded
format. SeaORM 2's dense format would remove a lot of boilerplate and is the
format needed by features like typed columns, Entity Loader, and Nested
ActiveModel.

Doing the conversion in one PR would touch around 80 files. That is a lot to
review, and it mixes a mechanical format change with a few business relation
decisions.

Converting only a handful of entities and leaving the rest in the old format
does not work either. Dense entities reference helper types on related entities
(`ModelEx`, `ActiveModelEx`, `EntityLoader`) which expanded entities don't
generate, so a mixed conversion doesn't compile.

## Proposal

SeaORM 2 has a transitional `#[sea_orm::compact_model]` attribute. It keeps the
existing `DeriveEntityModel` / `Relation` / `Related` style while also
generating the helper types that dense entities need. Dense and
`compact_model` entities can then coexist while the migration is in progress.

That makes it possible to split the work into small PRs, roughly in this order:

| PR | Scope |
| --- | --- |
| PR1 | Convert core hub entities (`realms`, `users`, `clients`, `client_scopes`, `realm_resource_owners`) to `compact_model` |
| PR2 | Convert authz entities (`authz_policies`, `authz_policy_templates`, `authz_realm_states`, `authz_relation_tuples`, `authz_schemas`) to dense |
| PR3 | Convert session base entities (`user_sessions`, `device_sessions`, `session_participants`, `session_token_revocations`) to dense |
| PR4 | Convert federation and broker/auth session entities to dense |
| PR5 | Convert organization, role, and whitelist entities to dense |
| PR6 | Convert client extension entities to dense |
| PR7 | Convert token, credential, and MFA entities to dense |
| PR8 | Convert platform configuration, webhook, and audit entities to dense |
| PR9 | Convert the core hubs to dense |
| PR10 | Final cleanup and verification |

Each dense batch has to be dependency-closed: if a dense entity has a relation
to another entity, that target must already be `compact_model` or dense, or be
converted in the same PR. There are a few groups that depend on each other and
will need to stay together:

- `auth_sessions`, `broker_auth_sessions`, and the identity provider entities
  reference each other, so they belong in one PR;
- `user_sessions` and its session-related companions should be converted
  before `auth_sessions`;
- `roles` depends on the maintenance whitelist and organization entities;
- `portal_layouts`, `portal_themes`, `realm_settings`, and `email_templates`
  form another small group.

Remaining entities can stay `compact_model` or expanded until their own PR.

A couple of things to know about `compact_model`:

- It expects a compact-style `DeriveEntityModel` model plus a `DeriveRelation`
  enum, so expanded entities need a small conversion for the transitional step.
- Compound fields on a `compact_model` model can't use
  `#[sea_orm(has_one / has_many / belongs_to)]`. The existing `Relation` enum
  and `Related` implementations are kept for that.
- Compound fields can be skipped at first; the helper types are still generated.

## Testing

Every PR should pass:

```bash
cargo fmt --all -- --check
cargo check --workspace --all-targets --locked
cargo clippy --workspace --exclude ferriskey-client --all-targets --locked -- -D warnings
cargo test -p ferriskey-core --lib --locked
```

The final PR should also run the full workspace checks and the
PostgreSQL-backed integration tests.

## PR1 test results

A local validation of the proposed PR1 scope was run against a temporary
PostgreSQL 18.2 database after applying all SQLx migrations:

- `cargo fmt --all -- --check` — passed
- `cargo check --workspace --all-targets --locked` — passed
- `cargo test --workspace --exclude ferriskey-client --lib --bins --tests --locked`
  — passed, including the PostgreSQL-backed API tests
  (`ferriskey-core` library: 1590 passed, 0 failed, 299 ignored)
- `cargo test -p ferriskey-core --lib --locked client_postgres_repository -- --ignored`
  — 18 passed, 0 failed

## References

- [SeaORM 2.0: New Entity Format](https://www.sea-ql.org/blog/2025-10-20-sea-orm-2.0/)
- [SeaORM 2.0: Nested ActiveModel](https://www.sea-ql.org/blog/2025-11-25-sea-orm-2.0/)
- [A walk-through of SeaORM 2.0](https://www.sea-ql.org/blog/2025-12-05-sea-orm-2.0/)
- [SeaORM entity API documentation](https://docs.rs/sea-orm/latest/sea_orm/entity/index.html)
- [Complex relations](https://www.sea-ql.org/SeaORM/docs/relation/complex-relations/)
- [Many-to-many relations and codegen limitations](https://www.sea-ql.org/SeaORM/docs/relation/many-to-many/)
- [Nested ActiveModel documentation](https://www.sea-ql.org/SeaORM/docs/advanced-query/nested-active-model/)
- [Entity First workflow](https://www.sea-ql.org/SeaORM/docs/generate-entity/entity-first/)

## Questions

- Would the maintainers be okay with using `#[sea_orm::compact_model]` as a
  temporary format for the transition?
- Are the proposed PR boundaries reasonable, or would different groupings be
  preferred for review?

The plan can be adjusted based on feedback. If this direction looks good, the
PRs can be opened one by one.
