# 玩家频道

`skyext.channel` 将通知投递到订阅实体的会话，通过会话发送收口维护计数与断线重放。频道成员属于实体，不属于网关连接；更换网关不会丢失订阅。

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

同一条通知在每个有订阅的接收节点只编码一次，各 agent 共享编码字节；会话使用 `session.push_encoded` 单独维护计数、确认和重放。投递仍在每个实体自己的串行队列中进行，退订或卸载之后排队的通知会重新检查成员身份。某个实体的 handler 正在等待数据库时，不会阻塞其他接收实体。

连接断开时保留订阅；通知进入该实体的会话重放缓冲，续接后重放。实体卸载时移除所有订阅。重新加载后的业务 `on_load` 负责恢复应有订阅，框架不会持久化频道成员。没有客户端会话的实体不会收到客户端推送。

发布是实时尽力投递：返回值只表示向各节点发送是否成功，不表示每个客户端已收到。并发发布者没有全局顺序，服务发现收敛、进程退出或网络故障可能丢失通知。需要持久交付的奖励、邮件和结算使用[可靠操作](operations.md)，不要依靠频道广播修改业务状态。

会话重放缓冲使用 `session_replay_packets`、`session_replay_bytes` 限制，溢出后拒绝续接，客户端重新登录获取当前状态。TCP/WS 网关还按 `gate_send_buffer_limit_bytes` 处理慢连接，默认 1 MiB，最小 1 MiB；达到告警阈值后关闭连接。Skynet 按增长档位上报告警，因此该值是断开阈值，不是逐字节的内存硬上限。

发布仍向所有已发现的 `channel` 节点发送，网关推送仍按会话发送；这两处没有节点订阅目录或网关批量协议。会话和 socket 缓冲上限也不限制前端服务邮箱和实体队列。大频道、高频通知的容量需要用实际订阅分布、handler 延迟和网络条件压测，不能根据编码微基准推算服务器容量。

可在框架根目录复现独立的 sproto 编码微基准，比较逐人编码与共享编码（参数为接收者数、广播次数）：

```bash
LUA_PATH='./skynet/lualib/?.lua;;' LUA_CPATH='./skynet/luaclib/?.so;;' \
  ./bin/lua scripts/bench/channel_encoding.lua 1000 1000
```

该脚本检查编码字节一致，只测编码 CPU 时间，不包含调度、实体排队和网络传输。`service/channel.test.lua` 验证实际广播服务的单次编码与分组投递，真实多节点联调验证频道重放。
