# 实体开发

实体提供按 ID 寻址、单实体串行执行、集群单活、模块生命周期、定时器和客户端会话。存储方式与这些能力分开选择。

| 配置 | `storage = "mongo"`（默认） | `storage = "memory"` |
| --- | --- | --- |
| 状态 | MongoDB 文档，通过 ORM 修改 | 普通 Lua table |
| 首次访问 | 按 ID 读库；`auto_create = true` 时可创建文档 | 默认要求先 `router.create`；可显式开启 `auto_create` |
| 卸载 | 落库、回收缓存、释放锁 | 回收状态、释放锁 |
| 失租或进程退出 | 拒绝旧持有者写入，后续从数据库加载 | 状态丢失，由业务重新创建 |
| 依赖 | MongoDB、ORM schema、etcd | etcd；不需要 MongoDB 或 ORM schema |
| 可靠消息 | 支持，状态确认落库后才 ack | 不支持；发送入口会直接拒绝 |

两类实体共用 etcd 租约与分布式锁。内存实体也保证同一 ID 的单活；它不是跨节点复制内存，失租后不能恢复状态。

## 配置

实体类型必须显式指定 `handler` 的完整 require 名称。handler 返回包含 `handlers` 表的模块；无需客户端协议的类型不配置 `client_enabled`。

```lua
entity_types = {
    room = {
        storage = "memory",
        handler = "game.entities.room.handler",
        modules_path = "game.entities.room.modules",
        module_order = { "members", "state" },
        agent_count = 2,
        unload_delay = 600,
        nodes = { "world1", "world2" },
    },
}
```

MongoDB 类型配置 `db_name`、`db_coll`、`id_field`，并在游戏 schema 和 MongoDB 配置中声明集合。内存类型无需这些配置；如果设置了 `id_field`，框架将 ID 写入这个字段，否则写入 `data.id`。实体 ID 使用集群内唯一的整数，新建临时实体应分配新 ID。

承载 MongoDB 实体的节点还须在 `mongo_config` 中配置框架使用的 `entity` 数据库，见 `example/etc/nodes/common.app.lua`。框架为每个持久化类型启动 `entity_delivery_worker`，建好消息索引后才发布该类型；恢复服务定期扫描 pending 消息，即使目标实体没有加载、生产者的即时唤醒丢失也会重试。普通可靠消息不要求 `operations_field`；需要持久收据和发件箱时再配置[可靠操作](operations.md)。内存类型不启动这些存储服务。

`resident = true` 取消闲置卸载；`scope`、`preload` 可用于常驻实体。需要自动创建的内存单例须显式配置 `auto_create = true`。临时房间、战斗等建议保持默认的显式创建，避免迟到请求创建空状态。

## 业务接口

```lua
local router = require "skyext.entity.router"

local ok, reason = router.create("room", room_id, { capacity = 4 })
local called, result = router.call("room", room_id, "join", role_id)
router.send("room", room_id, "notify", event)
local active, result = router.call_loaded("room", room_id, "snapshot")
local unloaded = router.unload("room", room_id)
```

- `create` 仅创建内存实体，执行模块和 handler 的 `on_load`，重复创建返回 `false, reason`。初始数据可省略，不返回服务内部实体对象。
- `call` 返回 `true, handler 返回值...` 或 `false, reason`。handler 抛错和目标节点不可达会抛错。内存实体不存在且未开启 `auto_create` 时，返回失败，不执行 handler。
- `send` 不等待结果，失败写日志。
- `call_loaded` 查询实际持有节点，只访问已加载且有效的实体。它不创建、不读业务数据库，也不刷新闲置卸载计时，适合迟到事件或状态查询。
- `unload` 查询实际持有节点并卸载；没有持有者时视为已完成。内存实体的状态随之销毁，MongoDB 实体的文档仍保留。它不是删除数据库记录。

不要在正在执行的实体 handler 内同步调用 `router.unload` 卸载自己；外部调用应在该 handler 返回后发出。跨实体的同步调用也要避免形成等待环，跨实体业务流程放在协调服务中。

`call_loaded`、`unload` 的所有权查询失败会抛错，不会把 etcd 故障当作实体不存在。它们按当前锁持有者操作，节点扩缩容时也不会错误地操作新的哈希目标节点。查找与实际调用之间仍可能发生卸载或节点故障，调用方需处理失败。

## 模块与生命周期

`modules_path` 按服务的 `package.path` 定位，推荐使用游戏公共命名空间。框架发现直接子目录中的 `init.lua` 与 `request.lua`；配置的目录不存在会启动失败。

`module_order` 配置时须列全所有发现的模块；省略时按名称排序。含 `new` 的模块参与数据生命周期，`request.lua` 仅在 `client_enabled = true` 时注册。

加载顺序：构造所有模块实例 → 按序执行模块 `on_load` → handler `on_load`。模块构造函数应只创建实例，把需要回收的资源申请放在 `on_load` 中。模块 `new(entity, data)` 必须返回 table。

正常卸载：停止实体定时器 → handler `on_unload` → 逆序执行模块 `on_unload` → 存储卸载 → 释放锁。失败时实体拒绝新请求，保留状态并重试；成功执行过的卸载钩子不会重复执行。加载失败只回收已完成加载的模块。失租时先隔离实体、停止定时器并断开会话，不能依赖普通卸载钩子完成失租后的业务提交。

实体根对象由引擎管理。业务状态放 `entity.data` 或模块实例中，不向根对象添加玩法字段。`entity:every`、`entity:after` 的回调进入实体串行队列，卸载或失租后停止；不要用独立的后台协程修改实体数据。

## 所有权与会话

普通调用先按 HRW 选择目标节点；若锁仍属于旧节点，调用转发给持有者上已经加载的实体。转发出错不自动重试，因为无法判断业务是否已经执行。重新登录也使用同一条粘性路由，只在持有节点替换连接，不搬迁实体状态；内存实体和 MongoDB 实体遵循同一规则。

客户端连接属于网关，会话状态属于实体。续接只访问已经加载的实体，不触发创建或读库；实体卸载或失租后，续接失败，客户端需重新登录。

实体服务分两段启动：先注册本地入口，再由 `entity_agentmgr.start` 初始化所有 agent，并在恢复设施就绪后发布服务发现。模块加载或会话初始化期间提前到达的请求会等待该 agent 完整启动；初始化失败则把同一失败返回给等待及后续请求。就绪后仍按实体串行，不对整个 agent 加串行锁。

## 实现边界

| 模块 | 职责 |
| --- | --- |
| `types`、`placement`、`router` | 类型配置、实体键、节点选择与调用接口 |
| `entitymgr` | 串行队列、加载与卸载、租约失效处理、实体定时器 |
| `storage` | MongoDB 与内存存储适配；仅 MongoDB 适配加载 `dbmgr` |
| `modules` | 模块发现、顺序、实例构造、加载和卸载 |
| `delivery`、`reliable_msg` | 可靠消息调度、持久化、重试与死信 |
| `operations`、`operation_store` | 草稿提交、收据归档、持久发件箱及去重 |
| `session` | 连接绑定、推送、计数、重放与续接 |
| `entity_agent`、`entity_agentmgr` | Skynet 消息入口、agent 编排与服务发现 |

工程目录、停服钩子与打包方式见[独立游戏工程](project.md)。

客户端通知使用[玩家频道](channel.md)；需要持久去重及可恢复效果的跨实体业务使用[可靠实体操作](operations.md)。
