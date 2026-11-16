# 可靠实体操作

可靠操作把单实体状态、业务键收据和待发送效果写入同一个 MongoDB 文档。只有写入得到确认后，后台才将效果发送到可靠消息队列；接收方使用业务键去重。它提供可重试的最终交付，不提供跨实体 ACID 事务。

## 配置

生成器自动包含框架 `schema/entity_operations.sproto`。游戏实体 schema 声明一个字段：

```sproto
.role {
    _version 0 : integer
    rid 1 : integer
    coins 2 : integer
    operations 3 : entity_operations
}
```

类型配置指定 `storage = "mongo"`、`operations_field = "operations"`。发送方和接收方都需要这个字段。MongoDB 必须配置通用 `entity` 数据库；框架使用 `entity_msg`、`entity_msg_seq`、`entity_operation_receipt` 集合。每个持久化实体类型启动 `entity_delivery_worker`，创建可靠消息索引；配置了 `operations_field` 时还创建收据索引并恢复发件箱。游戏实体集合需要 ID 唯一索引，建议另加 `operations.pending_count` 索引用于恢复扫描。

## 计算、提交与效果

```lua
function M.handlers.transfer(entity, key, target_id, amount)
    assert(amount > 0)
    return entity:operation(key, { target_id, amount }, function(draft, tx, input)
        assert(draft.coins >= amount, "insufficient coins")
        draft.coins = draft.coins - amount
        tx.send("role", target_id, "credit", { amount })
        return draft.coins
    end)
end

M.operations = {
    credit = function(draft, tx, amount)
        draft.coins = draft.coins + amount
        return draft.coins
    end,
}
```

`entity:operation(key, input, callback)` 返回 `result, repeated`。业务键标识一次业务动作，客户端超时、重新登录或协调服务重试时须继续使用原键。相同键和输入返回第一次结果；相同键换输入会报错。会话 request id 只覆盖会话缓存窗口，不能代替持久业务键。

回调收到独立的普通 Lua 草稿、`tx` 和输入副本。回调不得 yield，不访问网络、数据库或其他实体，不修改外部对象；所有对外效果使用 `tx.send`。抛错、yield 或 schema 校验失败会丢弃草稿。框架保留 journal 字段、实体 ID 和文档版本，业务不能修改。确认写入之前发生存储故障时，调用报错；用同一键重试，不能自行回滚或换键再执行。

`M.operations` 中的接收处理器也遵守相同的草稿规则，可以继续通过 `tx.send` 产生后续效果。普通 `M.handlers` 仍接收实体对象；普通 `router.reliable_send` 提供至少一次投递，业务自行负责幂等。需要框架收据去重时，可通过 `router.reliable_send_once(key, type, id, cmd, args)` 发送给操作处理器。

## 恢复与边界

提交确认后，有待发效果的操作安排一次 0.01 秒后的合并派发。同一实体已有待执行派发时不会重复安排或推迟它；回调仍进入实体串行队列，失租或卸载后不执行。调用方返回操作结果，不等待下游队列写入；重复请求在原提交确认后也可唤醒尚未发出的效果。排队与 I/O 仍可能增加延迟，这不是交付时限。

每个已加载实体仍每 5 秒重试派发；每个承载该类型的节点也每 5 秒按 ID 分页扫描未清空的发件箱，激活持有者恢复。恢复服务另外按目标 ID 分页扫描可靠消息队列中的 pending 记录、合并同一目标的唤醒，覆盖队列已经提交但即时唤醒丢失、接收节点崩溃以及实体尚未加载的情况；此扫描也适用于没有 `operations_field` 的普通可靠消息。每轮最多读取 200 条队列记录和 100 条发件箱记录，积压时跨轮推进游标，因此 5 秒是扫描间隔，不是交付时限。队列与发件箱扫描分别处理失败，单个目标暂时不可达不阻止其他目标恢复。停服时先停止恢复，再卸载实体。

发送方在提交后退出、队列写入响应丢失、接收方提交后未 ack 等情况都会重试，稳定效果键与接收收据防止重复执行。暂时的存储失败不计入业务毒消息次数；处理器错误仍受死信策略管理。

MongoDB 写入带 `_write_id` 凭据：数据库已完成更新但响应丢失时，下次保存先确认该凭据，再确认对应 ORM 快照，并保留之后发生的修改。写入仍受版本和 fencing token 约束，失租者不能继续提交。

收据先随实体文档确认，再写入 `entity_operation_receipt`，归档确认后才从实体移除。在线收据默认最多缓存 256 条（`operation_receipt_limit`），归档收据长期保留，避免清理后重复执行。归档集合会随业务量增长，应纳入容量规划；删除收据会缩短去重保证，框架不自动设置 TTL。

输入和效果参数支持整数、浮点数、字符串、布尔值、nil，以及以整数或字符串为键的 table，不支持对象和循环引用。单个值编码前最大 64 KiB，嵌套最多 32 层；操作结果最大 4 KiB；每次最多 64 个效果，每个实体最多保留 256 个未派发效果。收据与发件箱合计按 2 MiB 预算限制，接近预算时先归档已有收据，仍超出则在修改活文档前拒绝；游戏文档其余字段也应控制总大小。操作键最大 1100 字节，生成的效果键最大 1024 字节，超出时在提交前拒绝。效果之间没有跨生产者全局顺序保证；有顺序依赖的业务应使用明确的状态机或版本条件。

示例在 `example/lualib/entity_handler/role.lua`。真实多节点回归 `foundation.integration.test.lua` 检查普通效果在周期派发前落库、发送方提交后退出及另一节点接管，以及目标实体卸载后丢失唤醒的自主恢复；检查直接读取 MongoDB，不通过实体 RPC 激活接收者。崩溃夹具明确暂停两种派发定时器，保留提交后、派发前的故障窗口。`reliable_msg.integration.test.lua` 验证并发发送同一效果键只生成一条消息。
