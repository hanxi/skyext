# 玩家频道

`skyext.channel` 将通知投递到订阅实体的会话，通过同一个 `session.push` 收口计数与断线重放。频道成员属于实体，不属于网关连接；更换网关不会丢失订阅。

```lua
local channel = require "skyext.channel"

function M.handlers.join(entity, team_id)
    channel.subscribe(entity, "team:" .. team_id)
end

function M.handlers.leave(entity, team_id)
    channel.unsubscribe(entity, "team:" .. team_id)
end

-- 通知协议由游戏 proto 定义，例如 example/proto/chat.sproto。
local accepted, failed_nodes = channel.publish("team:42", "chat.message", {
    channel = "team:42", text = "ready",
})
```

订阅操作在实体 handler 或实体定时器中执行。每个有订阅的节点启动一个 `channel` 服务，按实体 agent 分组投递；订阅携带当前实体的 fencing token，旧实例的迟到事件不能作用于重新加载的实例。重复订阅没有额外效果，退订不存在的频道也可安全执行。

连接断开时保留订阅；通知进入该实体的会话重放缓冲，续接后重放。实体卸载时移除所有订阅。重新加载后的业务 `on_load` 负责恢复应有订阅，框架不会持久化频道成员。没有客户端会话的实体不会收到客户端推送。

发布是实时尽力投递：返回值只表示向各节点发送是否成功，不表示每个客户端已收到。并发发布者没有全局顺序，服务发现收敛、进程退出或网络故障可能丢失通知。需要持久交付的奖励、邮件和结算使用[可靠操作](operations.md)，不要依靠频道广播修改业务状态。

会话重放缓冲使用 `session_replay_packets`、`session_replay_bytes` 限制，溢出后拒绝续接，客户端重新登录获取当前状态。TCP/WS 网关还按 `gate_send_buffer_limit_bytes` 处理慢连接，默认 1 MiB，最小 1 MiB；达到告警阈值后关闭连接。Skynet 按增长档位上报告警，因此该值是断开阈值，不是逐字节的内存硬上限。
