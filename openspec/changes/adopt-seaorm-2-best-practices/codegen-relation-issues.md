# SeaORM 2 Dense Entity Codegen 问题详解（A / B / C）

本文记录 FerrisKey 从 expanded entity 迁移到 SeaORM 2 dense entity 时，
`sea-orm-cli 2.0.4` 生成结果与现有实体关系图不一致的三个问题：**A、B、C**。

这份文档面向不熟悉 SeaORM 内部实现的读者，先解释基础概念，再逐个说明：

- 数据库里实际是什么结构；
- 旧实体怎么写的；
- codegen 生成出了什么；
- codegen 为什么会这样生成；
- 如果不修会出现什么问题；
- FerrisKey 最终如何修正。

---

## 0. 先理解几个概念

### 0.1 Migration、数据库和 Entity

FerrisKey 使用 SQLx migrations 定义数据库结构，例如 `core/migrations/*.up.sql`。
数据库中的表是最终的事实来源（source of truth）。

Rust 代码通过 **Entity** 描述这些表。一个 entity 通常包含：

- `Model`：对应表中一行的数据结构；
- `Column`：表的列；
- `Entity`：用于查询这张表的入口；
- `Relation` / `Related`：描述表与表之间的关系。

### 0.2 BelongsTo / HasOne / HasMany / via

常见的表关系在 SeaORM 中有四种表达：

| 关系 | 含义 | 例子 |
|---|---|---|
| `BelongsTo<T>` | 当前表的某个外键指向 `T` | `clients.realm_id -> realms.id` |
| `HasOne<T>` | 反向关系，父表对应恰好一个子记录 | 理论上一个 realm 一个配置 |
| `HasMany<T>` | 反向关系，父表对应多个子记录 | 一个 realm 有多个 users |
| `HasMany<T>` + `via` | 多对多，通过中间表连接 | `clients` ↔ `client_scopes`，通过 `client_scope_mappings` |

### 0.3 中间表（junction table）

中间表是“专门用来连接两张表”的表，通常主键由两个外键组成。例如：

```sql
CREATE TABLE client_scope_mappings (
    client_id UUID NOT NULL REFERENCES clients(id),
    client_scope_id UUID NOT NULL REFERENCES client_scopes(id),
    PRIMARY KEY (client_id, client_scope_id)
);
```

它把 `clients` 和 `client_scopes` 连接成多对多关系。

### 0.4 SeaORM 2 dense entity

SeaORM 2 的 dense 格式用 `#[sea_orm::model]` 在一个 `Model` 结构体里同时写列和关系：

```rust
#[sea_orm::model]
#[derive(Clone, Debug, PartialEq, Eq, DeriveEntityModel)]
#[sea_orm(table_name = "example")]
pub struct Model {
    #[sea_orm(primary_key, auto_increment = false)]
    pub id: Uuid,

    #[sea_orm(
        belongs_to,
        from = "parent_id",
        to = "id",
        on_update = "NoAction",
        on_delete = "Cascade"
    )]
    pub parent: BelongsTo<super::parent::Entity>,
}
```

`#[sea_orm::model]` 宏会在编译期根据这些字段自动生成 `Entity`、`Column`、`Relation`、
`Related` 等代码。

### 0.5 codegen 是什么

`sea-orm-cli generate entity --entity-format dense` 会：

1. 连接数据库，读取表、列、索引、外键；
2. 根据这些信息推断关系；
3. 输出 Rust 源文件到 `core/src/entity/`。

它是**基于 schema 的启发式生成器**，不是人工设计的领域模型。遇到复杂 schema 时，
它的推断可能和业务语义/旧实体模型不一致。

而且重新运行时，生成器会覆盖手写修改过的 entity 文件。这一点在
`mod.rs` 和 `relation-audit.md` 中都有说明。

---

## 问题总览

| 编号 | 现象 | 根本原因 | 如果不修 |
|---|---|---|---|
| A | `clients` / `client_scopes` 丢失到中间表 `client_scope_mappings` 的直接 `has_many` 关系 | dense codegen 跳过指向 junction 实体（中间表）的直接关系 | **业务只使用 via 多对多关系时无影响**；本仓库不依赖直接关系，接受 codegen 默认行为 |
| B | `clients <-> realms` 原来直接外键关系被 `realm_resource_owners` 的 `via` 关系覆盖 | codegen 检测到 junction 表后设置直接关系 `impl_related = false`，dense writer 跳过该关系 | 通过错误中间表 join，查询结果静默漏数据、语义错误；手写维护 dense entity 的直接外键关系，不采用 codegen 的 `via` 推断 |
| C | `users.realm_id` 被错误标记 `unique`，`realms.users` 被错误生成 `HasOne` | 表达式复合唯一索引在 `sea-schema` 解析时丢失表达式列，只剩 `realm_id`，被误判为单列唯一 | ORM 误认为一个 realm 只能有一个 user；生成的按唯一键查找/删除方法语义错误 |

---

## 问题 A：中间表的直接关系被 codegen 跳过

### A.1 数据库结构

涉及三张表：

```sql
clients            -- 客户端
client_scopes      -- 客户端 scope 定义
client_scope_mappings -- 连接表：
    client_id      -> clients.id
    client_scope_id -> client_scopes.id
```

关系图：

```text
clients ──< client_scope_mappings >── client_scopes
```

这是一个多对多关系：一个 client 可以有多个 scope，一个 scope 可以分配给多个 client。

### A.2 迁移前的旧实体

旧 entity 除了多对多关系，还显式声明了**到中间表本身的直接关系**：

```rust
// clients.rs（旧）
pub enum Relation {
    ...
    ClientScopeMappings, // has_many(super::client_scope_mappings::Entity)
    ...
}

impl Related<super::client_scope_mappings::Entity> for Entity {
    fn to() -> RelationDef {
        Relation::ClientScopeMappings.def()
    }
}
```

`client_scopes.rs` 也有类似代码。

同时还存在多对多关系：

```rust
impl Related<super::clients::Entity> for client_scopes::Entity {
    fn to() -> RelationDef {
        super::client_scope_mappings::Relation::Clients.def()
    }
    fn via() -> Option<RelationDef> {
        Some(
            super::client_scope_mappings::Relation::ClientScopes
                .def()
                .rev(),
        )
    }
}
```

也就是说旧实体同时支持：

1. `client -> client_scope_mappings` 的直接一对多关系；
2. `client -> client_scopes`（`via = "client_scope_mappings"`）的多对多关系。

### A.3 codegen 生成出了什么

dense codegen 生成的 `clients.rs` 只有多对多关系，**没有**
`client_scope_mappings` 直接字段：

```rust
// 生成的 clients.rs（有问题的部分）
#[sea_orm(has_many, via = "client_scope_mappings")]
pub client_scopes: HasMany<super::client_scopes::Entity>,
```

`client_scopes.rs` 同样缺少：

```rust
// 应该存在但缺失
#[sea_orm(has_many)]
pub client_scope_mappings: HasMany<super::client_scope_mappings::Entity>,
```

结果就是：

- 生成的 entity 仍然有 `clients -> client_scopes` 的多对多关系；
- 但 `clients -> client_scope_mappings` 和
  `client_scopes -> client_scope_mappings` 的直接关系丢失。

### A.4 为什么会这样

codegen 的 `transformer.rs` 会识别“只有两个外键、且主键是这两列”的表作为
junction table（中间表），并把它的两端记为 `conjunct_relations`。

然后在 dense writer 中，生成关系字段之前有一段检查：

```rust
// sea-orm-codegen 2.0.4, writer/dense.rs
let to_entity = self.rel.get_module_name()?;
if self.via_entities.contains(&to_entity) {
    return None;
}
```

`via_entities` 是当前实体所有多对多关系用到的中间表。
对于 `clients` 来说，`client_scope_mappings` 在 `via_entities` 里，所以：

- 直接指向 `client_scope_mappings` 的 relation 被 `return None` 跳过；
- 只保留 `client_scopes` 的 `via` 多对多关系。

这是 codegen 的一个设计选择：**dense 模式默认认为“中间表只通过 via 暴露”**。
但旧实体显式暴露了中间表关系，因此这里出现了关系丢失。

### A.5 不修会有什么问题

如果业务确实需要使用 `Related<client_scope_mappings::Entity>`：

1. **缺少 `Related<client_scope_mappings::Entity>`**
   - 使用 `client.find_related(ClientScopeMappings)`、
     `Client::find_with_related(ClientScopeMappings)` 或 `client.load_many(...)`
     的代码会编译失败。
2. **缺少 `Relation::ClientScopeMappings` variant**
   - 使用该 variant 的 join/查询代码会编译失败。

但 FerrisKey 当前**不依赖这条直接关系**：

- 业务上的多对多查询使用 `clients -> client_scopes via client_scope_mappings`
  或 `client_scopes -> clients via client_scope_mappings`；
- 需要操作 mapping 行时，代码直接通过 `client_scope_mappings::Entity`
  查询（例如 `client_scope_mappings::Entity::find()` / `ActiveModel`），
  不需要从 `clients` 或 `client_scopes` 的 `Related` 关系绕过去。

因此不恢复直接关系对现有业务没有影响，也不需要修改兼容性 API。

### A.6 FerrisKey 的处理

**接受 codegen 的默认行为，不补回直接关系。**

也就是说，`clients` 和 `client_scopes` 只保留 codegen 生成的 via 多对多关系：

```rust
// clients.rs
#[sea_orm(has_many, via = "client_scope_mappings")]
pub client_scopes: HasMany<super::client_scopes::Entity>,
```

```rust
// client_scopes.rs
#[sea_orm(has_many, via = "client_scope_mappings")]
pub clients: HasMany<super::clients::Entity>,
```

这样更符合 SeaORM 官方对多对多关系的建模方式：中间表通过 `via` 表达，
如果确实需要操作中间表的数据，直接使用 `client_scope_mappings` 这个 entity 即可。

---

## 问题 B：`realm_resource_owners` 的 `via` 关系挤掉了直接外键关系

### B.1 数据库结构

`clients` 表有直接外键：

```sql
clients.realm_id UUID NOT NULL REFERENCES realms(id) ON DELETE CASCADE
```

同时存在一张 `realm_resource_owners` 表：

```sql
CREATE TABLE realm_resource_owners (
    realm_id   UUID NOT NULL REFERENCES realms(id) ON DELETE CASCADE,
    uri        TEXT NOT NULL,
    client_id  UUID NOT NULL REFERENCES clients(id) ON DELETE CASCADE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (realm_id, uri)
);
CREATE INDEX realm_resource_owners_client_id_idx ON realm_resource_owners(client_id);
```

注意它的主键是 `(realm_id, uri)`，不是 `(realm_id, client_id)`。

### B.1.1 业务语义：为什么同时需要直接外键和 `realm_resource_owners`？

这两者表达的是完全不同的事情，不是重复关系。

#### `clients.realm_id`：client 的租户归属

```text
Realm 1 ───── N Client
Client 1 ──── 1 Realm
```

- FerrisKey 是 multi-tenant 系统，realm 是租户/安全隔离边界。
- 每个 client 都必须属于且只属于一个 realm。
- 用于：
  - 查询、权限校验、令牌签发时限定在同一个 realm 内；
  - 同一 realm 内 client_id 唯一（`unique_client_id_per_realm_id`）；
  - 删除 realm 时级联删除其下所有 client；
  - 管理 API 通过 realm_name 定位资源。

`clients.realm_id` 表示的是 **“这个 client 属于哪个租户”**，不是资源所有权。

#### `realm_resource_owners`：受保护资源 URI 的所有者客户端

这张表表达的是：

```text
某个 realm 内，某个受保护资源 URI 由哪个 confidential client 负责拥有/代表
```

- `realm_settings.allowed_resources` 定义 realm 允许的受保护资源 URI 列表（例如 MCP server 的 audience URI）。
- `realm_resource_owners` 把其中每个 URI 分配给一个 owner client：
  - 主键 `(realm_id, uri)` 保证同一 realm 内一个 URI 最多只有一个 owner；
  - 同一个 client 可以拥有多个 URI（`client_id` 上有普通索引）；
  - 业务校验要求 owner 必须是该 realm 内的 confidential、admin 注册的 client（见
    `domain/realm/resource_owner_services.rs`）。
- 核心用途是 **token exchange**：
  - `domain/authentication/token_exchange/services.rs` 的 `owns_audience()` 会在 token
    exchange 时检查当前 client 是否拥有 subject token 的 audience URI；
  - 如果一个 client 拥有目标 resource URI，它就被视为该 token 的相关方，可以执行 token
    exchange（“An owner may exchange tokens whose audience is the resource”）。
- 管理 API 提供 `GET/PUT /{realm_name}/resource-owners` 来查看/整体替换这些分配。

它虽然有两个外键 `realm_id` 和 `client_id`，但业务上并不是“client 和 realm 的多对多
成员关系”：

- 它不是让 client 加入多个 realm；client 的归属仍然只由 `clients.realm_id` 决定；
- 它真正的业务键是 `(realm_id, uri)`，`client_id` 是“这个 URI 的 owner 是哪个 client”；
- 一个 realm 下可能有很多普通 client 不拥有任何资源，因此不能通过这张表反推 realm 下的
  全部 client；
- 一个 client 没有拥有资源时，也不能认为它不属于任何 realm。

### B.1.2 用具体例子看两者区别

```text
Realm A:
  clients:
    - web-app     (public client, realm_id = A)
    - billing-api (confidential admin client, realm_id = A)
    - mcp-client  (confidential admin client, realm_id = A)
  allowed_resources:
    - https://billing.example.com
    - https://mcp.example.com
  realm_resource_owners:
    (A, https://billing.example.com) -> billing-api
    (A, https://mcp.example.com)     -> billing-api
```

业务上：

- `Client -> Realm`（直接外键）：
  - `web-app`、`billing-api`、`mcp-client` 都属于 Realm A；
  - `Realm A -> clients` 应该返回全部 3 个 client。
- `Realm/Client -> realm_resource_owners`：
  - `billing-api` 拥有两个 resource URI，可以代表这两个 audience 做 token exchange；
  - `web-app` 没有拥有任何 resource URI，但仍然是 Realm A 的 client；
  - `mcp-client` 在 Realm A 中，但不拥有任何 resource URI，也不会出现在 owner 分配里。

如果把 `realm_resource_owners` 误解成 `realms <-> clients` 的 many-to-many `via`
关系：

- `realm A -> clients via realm_resource_owners` 只会返回 `billing-api`，
  漏掉 `web-app` 和 `mcp-client`；
- `web-app -> realms via realm_resource_owners` 会返回空，尽管它明确属于 Realm A。

这就是为什么直接外键关系和 `realm_resource_owners` 这两条关系都必须区分开，不能互相替代。

### B.1.3 为什么 codegen 会把它当成 junction table

codegen 的 transformer 用了一个简化启发式：

```rust
let is_conjunct_relation =
    entity.relations.len() == 2 && entity.primary_keys.len() == 2;
```

`realm_resource_owners` 恰好满足：

- 有两个外键：`realm_id -> realms`、`client_id -> clients`；
- 主键有两列：`realm_id`、`uri`。

于是 codegen 把它当成标准的“两张表之间的中间表”，并生成 `realms <-> clients` 的 `via`
关系。但它忽略了主键中的 `uri` 这一业务维度：从业务语义上看，这是一张
**resource ownership assignment 表**，不是 client-realm 成员关系表。

### B.2 迁移前的旧实体

旧 entity 中没有 `realm_resource_owners` 关系，只有直接外键关系：

```rust
// clients.rs（旧）
impl RelationTrait for Relation {
    fn def(&self) -> RelationDef {
        match self {
            ...
            Self::Realms => Entity::belongs_to(super::realms::Entity)
                .from(Column::RealmId)
                .to(super::realms::Column::Id)
                .into(),
            ...
        }
    }
}

impl Related<super::realms::Entity> for Entity {
    fn to() -> RelationDef {
        Relation::Realms.def()
    }
}
```

`realms.rs` 对应的是：

```rust
Self::Clients => Entity::has_many(super::clients::Entity).into()
```

即：

- `clients.realms`：client 所属的 realm，按 `clients.realm_id` 查；
- `realms.clients`：realm 下的全部 clients。

### B.3 codegen 生成出了什么

dense codegen 识别 `realm_resource_owners` 是中间表后，生成的却是通过它连接的 `via` 关系：

```rust
// 生成的 clients.rs（有问题的部分）
#[sea_orm(has_many, via = "realm_resource_owners")]
pub realms: HasMany<super::realms::Entity>,
```

```rust
// 生成的 realms.rs（有问题的部分）
#[sea_orm(has_many, via = "realm_resource_owners")]
pub clients: HasMany<super::clients::Entity>,
```

原来的直接关系不见了：

- `clients.realms` 从 `BelongsTo<realms>` 变成了 `HasMany<realms>`，而且查询路径变成经过 `realm_resource_owners`；
- `realms.clients` 从直接 `has_many` 变成了只返回 `realm_resource_owners` 里出现过的 client。

### B.4 为什么会这样

codegen 的 `transformer.rs` 会把 `realm_resource_owners` 识别为
conjunct relation（中间表），给 `clients` 和 `realms` 两边都加上这条多对多关系。

接着有一段去重逻辑：

```rust
// sea-orm-codegen 2.0.4, transformer.rs 思路
if conjunct_relation.to == relation.ref_table {
    relation.impl_related = false;
}
```

含义是：**如果当前实体已经有一条经由中间表的关系指向同一个目标实体，
就把直接关系标记为 `impl_related = false`**。

然后 dense writer 又跳过这些 `impl_related = false` 的关系：

```rust
// writer/dense.rs
if !self.rel.impl_related {
    return None;
}
```

所以最后只剩下 `via` 多对多关系。

为什么 codegen 不直接同时保留两条？因为 SeaORM 的 dense model 宏在同一个目标实体
有多条关系时，无法自动决定唯一的 `impl Related<Target> for Entity` 实现：

- 两条关系都会想生成 `Related<realms::Entity>`；
- 会产生冲突；
- 官方要求在有多条同目标关系时使用 `relation_enum` 明确命名，并且 `Related<T>` 不会自动生成。

codegen 为了避免生成冲突代码，采用了“丢弃直接关系、保留 conjunct via 关系”的策略。
但这和旧实体语义不一致。

### B.5 不修会有什么问题

这是比 A 更危险的问题，因为它**不一定会编译报错，而是静默查错数据**。

假设数据库里有：

```text
realm A
client 1: realm_id = A，但不在 realm_resource_owners 中
client 2: realm_id = A，且在 realm_resource_owners 中
```

如果使用生成后的 `realms.clients`：

- 预期：`realm A` 下有两个 client；
- 实际：经由 `realm_resource_owners` 只查到 client 2，client 1 被漏掉。

反过来 `client 1` 调用 `client.realms`：

- 预期：返回 realm A；
- 实际：因为 client 1 不在 `realm_resource_owners` 中，可能返回空。

此外：

- `clients.realms` 从 `BelongsTo` 变成 `HasMany`，类型/API 变化；
- 后续使用 Entity Loader 时加载的是错误关系路径；
- 旧 `Related<realms::Entity>` / `Related<clients::Entity>` 语义被改变。

### B.6 FerrisKey 的处理

把 dense entity 当作手写维护的源码：保留 `clients` 和 `realms` 的直接外键关系，
不采用 codegen 根据 `realm_resource_owners` 推断出的 `via` 关系：

```rust
// clients.rs
#[sea_orm(
    belongs_to,
    from = "realm_id",
    to = "id",
    on_update = "NoAction",
    on_delete = "Cascade"
)]
pub realms: BelongsTo<super::realms::Entity>,
```

```rust
// realms.rs
#[sea_orm(has_many)]
pub clients: HasMany<super::clients::Entity>,
```

同时把 `realm_resource_owners` 作为独立的 assignment entity 维护，保留
`belongs_to clients` 和 `belongs_to realms`，不把它写成 `realms <-> clients` 的
`via` 中间表。

原因：

1. 旧实体本来就没有 `realm_resource_owners` 的 `via` 关系；
2. 直接外键关系是业务上真实使用的租户归属关系；
3. dense 宏对同一目标有两条关系时 `Related<T>` 会有歧义，需要 `relation_enum`
   和显式选择，当前 PR 不引入新的多对多关系 API。

`sh/generate-entities.sh` 只作为脚手架/审查工具：生成到临时目录后 review diff，
不要把 codegen 的错误 `via` 关系覆盖回手写维护的 entity。

---

## 问题 C：表达式复合唯一索引导致 `users.realm_id` 被误判 unique

### C.1 数据库结构

`users` 表有以下索引：

```sql
-- 主键
CREATE UNIQUE INDEX users_pkey ON users (id);

-- client_id 确实唯一
CREATE UNIQUE INDEX unique_client_id ON users (client_id);

-- 同一个 realm 内 email 唯一（表达式索引，partial index）
CREATE UNIQUE INDEX unique_lower_email_per_realm
    ON users (realm_id, lower(email))
    WHERE email IS NOT NULL;

-- 同一个 realm 内 username 唯一（表达式索引）
CREATE UNIQUE INDEX unique_lower_username_per_realm
    ON users (realm_id, lower(username));
```

注意这两个索引的真实含义是：

```text
同一 realm 内 (realm_id + lower(username)) 唯一
```

它们**不是** `realm_id` 单列唯一。一个 realm 可以有多个 user。

### C.1.1 业务语义：realm、user、username、email 的关系

#### 基本关系

```text
Realm 1 ───────── N User
User: 1 个 realm_id（必填）、1 个 username（必填）、0 或 1 个 email（可选）
```

- **Realm（realm_id）**：
  - realm 是 FerrisKey 的租户/安全隔离边界；
  - `users.realm_id UUID NOT NULL REFERENCES realms(id)`，每个 user 必须属于且只属于一个
    realm；
  - 所有用户查询、登录解析、权限判断都以 realm 为范围；
  - 同一个 identifier 可以出现在不同 realm，例如 Realm A 的用户 `alice` 和 Realm B 的
    用户 `alice` 是两个完全独立的账号。

- **User**：
  - 一行 `users` 代表某个 realm 内的一个账号，主键是 `id UUID`；
  - `username` 是必填的登录标识（`NOT NULL`）；
  - `email` 是可选的补充标识/联系方式（后来迁移允许为 `NULL`，
    见 `20260503230858_make_user_fields_optional`）；
  - realm 可以通过 `login_aliases` 配置允许用 username、email 或两者登录
    （见 `domain/authentication/login_resolver.rs`）。

#### `unique_lower_username_per_realm`

```sql
CREATE UNIQUE INDEX unique_lower_username_per_realm
    ON users (realm_id, lower(username));
```

业务作用：

- **同一 realm 内 username 不能重复，且不区分大小写**：
  - 已经存在 `Alice` 时，再创建 `alice` 或 `ALICE` 会被数据库拒绝；
  - 不同 realm 可以有相同的 username（`realm_id` 是索引第一列）。
- `lower(username)` 是为了大小写不敏感：
  - `Alice`、`alice`、`ALICE` 对用户来说是同一个登录标识，不能变成三个账号；
  - 登录代码实际查询也是按小写比较：
    ```rust
    Expr::expr(Func::lower(Expr::col(users::Column::Username)))
        .eq(username.trim().to_lowercase())
    ```
    再加 `realm_id` 过滤（`infrastructure/user/repository.rs::find_by_username`）。
- `username` 是 `NOT NULL`，所以这里没有 `WHERE` 条件。

#### `unique_lower_email_per_realm`

```sql
CREATE UNIQUE INDEX unique_lower_email_per_realm
    ON users (realm_id, lower(email))
    WHERE email IS NOT NULL;
```

业务作用：

- **同一 realm 内，非空 email 不能重复，且不区分大小写**：
  - 同一 realm 内已有 `Alice@Example.com` 时，不能创建 `alice@example.com`；
  - 不同 realm 可以有相同的 email。
- `lower(email)` 同样用于大小写不敏感：邮箱地址在实践中应视为大小写等价；
- `WHERE email IS NOT NULL` 是**部分唯一索引（partial unique index）**：
  - 因为 `email` 是可选字段，一个 realm 里可以有多个没有 email 的用户；
  - 索引只覆盖 `email IS NOT NULL` 的行，空邮箱不参与唯一性冲突；
  - 这也解释了用户更新逻辑里会把空字符串 trim 后归一化为 `None`。
- 登录时可以通过 email 查找用户（当 realm 配置了 `LoginAlias::Email` 时），
  查询同样是：
  ```rust
  Expr::expr(Func::lower(Expr::col(users::Column::Email)))
      .eq(email.trim().to_lowercase())
  ```
  并附加 `realm_id` 过滤（`infrastructure/user/repository.rs::get_by_email`）。

#### 为什么两个索引都以 `realm_id` 开头

1. **唯一性范围是 realm**：
   - 不是全局唯一 username/email，而是“同一租户内唯一”；
   - `realm_id` 放第一列直接表达这个作用域。
2. **配合登录查询**：
   - 登录/查找查询条件是 `realm_id = ? AND lower(identifier) = ?`；
   - `(realm_id, lower(username))` / `(realm_id, lower(email))` 可以同时支持唯一性约束和
     按 realm 的等值查找。
3. **表达多租户隔离**：
   - 不同 realm 的用户即使 username/email 同名也不会冲突。

#### 为什么是表达式索引而不是普通 UNIQUE 约束

旧迁移最初是大小写敏感的：

```sql
ALTER TABLE users ADD CONSTRAINT unique_email_per_realm UNIQUE (email, realm_id);
ALTER TABLE users ADD CONSTRAINT unique_username_realm_id UNIQUE (username, realm_id);
```

后来 `20260820120000_case_insensitive_login_identifiers` 迁移做了：

1. 清理 email/username 首尾空格、把空 email 归为 NULL；
2. 检查已有数据是否存在仅大小写不同的重复账号，有冲突就中止迁移；
3. 删除旧的大小写敏感约束；
4. 创建上述两个基于 `lower(...)` 的 unique expression index。

PostgreSQL 的 `UNIQUE` 表约束不支持 `lower(column)` 这种表达式，因此必须使用
`CREATE UNIQUE INDEX ... ON users (realm_id, lower(...))`。

#### 业务效果示例

假设只有两个 realm：A 和 B：

```text
Realm A:
  (username = Alice, email = Alice@Example.com)   -- 允许
  (username = alice, email = other@example.com)   -- 不允许：username 小写后重复
  (username = bob,   email = alice@example.com)   -- 不允许：email 小写后重复
  (username = carol, email = NULL)                -- 允许
  (username = dave,  email = NULL)                -- 允许：email 为空不参与唯一索引

Realm B:
  (username = alice, email = alice@example.com)   -- 允许：realm 不同
```

在应用层，用户创建/更新如果触发这两个索引，`infrastructure/user/repository.rs` 会把
PostgreSQL 错误映射为：

- `unique_lower_username_per_realm` -> `CoreError::UsernameAlreadyExists`
- `unique_lower_email_per_realm` -> `CoreError::EmailAlreadyExists`

### C.2 codegen 生成出了什么

生成的 `users.rs` 却把 `realm_id` 标为唯一：

```rust
// 生成的 users.rs（错误）
pub struct Model {
    #[sea_orm(primary_key, auto_increment = false)]
    pub id: Uuid,
    #[sea_orm(unique)]       // <-- 错误：realm_id 并不唯一
    pub realm_id: Uuid,
    #[sea_orm(unique)]
    pub client_id: Option<Uuid>,
    ...
}
```

同时生成的 `realms.rs` 把反向关系推断成一对一：

```rust
// 生成的 realms.rs（错误）
#[sea_orm(has_one)]
pub users: HasOne<super::users::Entity>,
```

### C.3 为什么会这样

问题出在 `sea-schema 0.18.1` 读取 PostgreSQL 唯一索引时的查询逻辑。

PostgreSQL 内部用 `pg_index.indkey` 保存索引列编号。
对于普通列，`indkey` 存的是列在表中的 `attnum`；
但对于表达式列，例如 `lower(username)`，`indkey` 里是 `0`。

`sea-schema` 的查询大致是：

```sql
JOIN pg_attribute col
  ON col.attrelid = tbl.oid
 AND col.attnum = pg_index.indkey[sub.subscript]
```

对 `unique_lower_username_per_realm (realm_id, lower(username))`：

- `realm_id` 能匹配到 `pg_attribute` 行；
- `lower(username)` 对应 `indkey = 0`，匹配不到任何 `pg_attribute` 行，被丢掉。

于是 `sea-schema` 返回的索引列列表只剩下：

```text
["realm_id"]
```

而不是真实的：

```text
["realm_id", "lower(username)"]
```

`sea-orm-codegen` 接下来按“单列唯一索引”处理它：

```rust
// sea-orm-codegen 2.0.4, transformer.rs 思路
col.unique |= table_create
    .get_indexes()
    .iter()
    .filter(|index| index.is_unique_key())
    .map(|index| index.get_index_spec().get_column_names())
    .filter(|col_names| col_names.len() == 1 && col_names[0] == col.name)
    .count() > 0;
```

因为收到的列名列表长度是 1 且等于 `realm_id`，它把 `users.realm_id` 标记成 `unique`。

接着推断反向关系时，codegen 看到外键列被标记为 unique，就认为
“每个 realm 最多对应一个 user”，于是生成 `realms.users: HasOne`。

### C.4 不修会有什么问题

1. **`users.realm_id` 的 `#[sea_orm(unique)]` 并不改变数据库**
   - 数据库并没有给 `realm_id` 加唯一约束，仍然允许同一 realm 多个用户。
   - 但 SeaORM 宏会据此生成“按唯一键处理”的辅助 API，例如
     `Entity::find_by_realm_id`、`filter_by_realm_id`、`delete_by_realm_id`。
   - 调用方会以为 `realm_id` 能唯一定位唯一一行，实际可能对应多行：
     - 查找/删除逻辑可能只处理一行或报错；
     - 容易引入难以发现的数据遗漏或删除错误。

2. **`realms.users: HasOne` 会导致关系加载截断**
   - `Related<users::Entity>` 被宏当成一对一关系。
   - 如果后续用 Entity Loader、`find_related` 加载一个 realm 下的 users，
     只会得到（最多）一个 user，而不是全部用户。
   - 数据库仍然是 1 对多，ORM 元数据与 schema 不一致。

3. **当前代码可能不触发**
   - 目前 FerrisKey 没有直接用 `realms.users` 这条关系加载用户列表，
     也没有调用生成的 `find_by_realm_id` 等宏方法，所以现有测试可能不会暴露；
   - 但这是潜伏在实体契约里的错误。

### C.5 FerrisKey 的处理

两处最小修正：

```rust
// users.rs
pub struct Model {
    #[sea_orm(primary_key, auto_increment = false)]
    pub id: Uuid,
    pub realm_id: Uuid, // 移除 #[sea_orm(unique)]
    ...
}
```

```rust
// realms.rs
// `users.realm_id` is not unique; expression indexes containing `realm_id`
// cause codegen to infer `has_one`, so keep the schema-accurate `has_many`.
#[sea_orm(has_many)]
pub users: HasMany<super::users::Entity>,
```

修正后：

- 数据库、旧实体、ORM 语义三者一致：一个 realm 有多个 users；
- `realm_id` 不再被错误当作唯一键；
- 后续如果使用 `realms.users`，能正确加载全部用户。

---

## 总结

这三个问题都不是数据库本身坏了，而是：

- **A、B**：codegen 对 junction 表 / conjunct relation 的默认策略与旧实体的关系图不一致；
  - 其中 A 在业务层不需要直接访问中间表关系，因此接受 via-only 多对多关系，不做修正；
  - B 的直接外键关系是业务真实使用的，需要保留；手写维护 dense entity 直接关系，不采用 codegen 的 `via` 推断；
- **C**：`sea-schema` 解析表达式复合唯一索引时丢失表达式列，导致 codegen 误判列唯一性和关系基数。

在 FerrisKey 当前"SQLx migrations 是 schema source of truth + entity 是 checked-in 的手写 dense 源码"
的工作流下，处理原则是：

1. `sea-orm-cli` 只作为生成脚手架和 review 工具，生成到临时目录，不直接覆盖 `core/src/entity/`；
2. 把旧 `Relation` / `Related` / 列和生成结果逐项对比；
3. 对 codegen 推断错误的列/关系按业务语义手写维护（A/B/C 分别是上面的例子）；
4. 把每个判断写清楚（本文件、`relation-audit.md`、`core/src/entity/mod.rs` 与 entity 注释）；
5. schema migration 变更时，用生成 diff 做 review / audit，而不是机械重写所有 entity。

## 版本确认

- 本地 `sea-orm-cli 2.0.4`
- crates.io 最新发布版本：`sea-orm-cli 2.0.4`、`sea-orm-codegen 2.0.4`、
  `sea-schema 0.18.1`
- SeaORM `master`（`84f933dc`，2.0.4 之后的未发布提交）中：
  - dense writer 的 `via_entities` 跳过逻辑仍在；
  - transformer 的 `impl_related = false` 逻辑仍在；
  - unique index 判定逻辑仍在；
  - 这些问题的上游修复尚未发布。
