# 独立游戏工程

游戏仓库保存配置、协议和业务代码，skyext 作为子模块放在 `skyext/`。框架自身的 `example/` 用来演示框架能力。CLI 根据工程配置选择游戏目录，各命令共用同一组路径。

```text
game-project/
├── skyext/                          # 框架子模块
├── skyext.project.lua
├── game/
│   ├── etc/                         # 节点配置、应用配置与 paths.conf.lua
│   ├── nodes/                       # 节点入口，只负责编排启动
│   │   ├── account/main.lua
│   │   ├── gateway/main.lua
│   │   └── world/main.lua
│   ├── service/                     # 游戏自有的独立服务
│   ├── lualib/game/
│   │   ├── entities/                # 实体 handler 与模块
│   │   │   └── role/
│   │   │       ├── handler.lua
│   │   │       └── modules/
│   │   │           ├── bag/init.lua
│   │   │           └── mail/init.lua
│   │   ├── systems/                 # 跨实体的业务流程
│   │   └── data/                    # 只读配置表
│   ├── proto/                       # 客户端通信协议
│   ├── schema/                      # ORM 模式与 schema.lock.lua
│   ├── build/                       # 生成物，不手改
│   ├── assets/                      # 游戏运行所需资源
│   └── hotfix/
└── tests/                           # 工程级测试；模块测试与源码相邻
```

目录名可以调整。节点入口由 `node_main` 按 `node_entry` 显式加载，不参与 `newservice` 服务名搜索；节点目录名可以与服务名相同。框架及 Skynet 服务优先于游戏服务，游戏通过独立服务名与扩展模块接入。

## 工程配置与命令

根目录的 `skyext.project.lua` 返回一个纯数据表，`game` 相对于这个配置文件所在目录，且必须位于工程内：

```lua
return { game = "game" }
```

CLI 从自身位置确定框架目录。默认只检查当前工作目录的 `skyext.project.lua`，没有工程配置时运行框架内的 `example/`。也可以从任意目录显式指定工程目录或配置文件：

```bash
# 从游戏工程根目录运行
./skyext/bin/skyext generate proto
./skyext/bin/skyext generate schema
./skyext/bin/skyext generate client csharp
./skyext/bin/skyext schema check
./skyext/bin/skyext serve world1
./skyext/bin/skyext test
./skyext/bin/skyext package game

# 从其他目录选择工程
/path/to/skyext/bin/skyext --project /path/to/game-project serve world1
```

Windows 对应入口为 `skyext\bin\skyext.bat`。`--project` 放在命令之前。`serve` 的配置文件路径、`test` 的目标路径与 `--conf`、热更包路径均相对于工程根目录；也可给 `serve` / `test` 传入绝对路径。`generate` 的实现由框架维护，游戏无需复制生成器。框架 `proto/` 的登录及包头协议、`schema/` 的可靠操作结构会自动合并到生成输入；游戏文件名不得与框架协议命名空间重名。

`test` 默认扫描游戏目录和存在的工程 `tests/`，不会扫描嵌入的框架。测试仍采用相邻 `*.test.lua` 与 `*.test/` 夹具目录，`t.start_skynet` 使用当前游戏配置及搜索路径。框架自身的测试从框架目录运行。

## 节点配置

可参考 `example/etc/` 创建游戏配置，将 `paths.conf.lua` 复制到 `game/etc/`，并在 `core.conf.lua` 中定义三个根路径：

```lua
root = "./"                         -- 游戏工程根目录，CLI 自动以此为工作目录
skyext_root = root .. "skyext/"
game_root = root .. "game/"
start = "node_main"
include "paths.conf.lua"             -- include 相对于当前配置文件

thread = 8
bootstrap = "snlua bootstrap"
harbor = 0
logservice = "snlua"
logger = "logger"
```

节点配置如 `game/etc/world1.conf.lua` 设置 `node_entry = "world"`、`app_config_path` 并包含 `core.conf.lua`。应用配置中的 ORM、协议和热更路径也要指向游戏目录。框架服务通过 `game_root`、`skyext_root` 读取各自资源；不要在游戏代码中依赖 `example/`。

## 实体扩展

在应用配置的 `entity_types` 中声明：

```lua
entity_types = {
    role = {
        db_name = "game",
        db_coll = "role",
        id_field = "rid",
        agent_count = 4,
        handler = "game.entities.role.handler",
        modules_path = "game.entities.role.modules",
        module_order = { "bag", "mail" },
        client_enabled = true,
    },
}
```

`handler` 是必须显式指定的完整 require 名称。`modules_path` 按服务实际 `package.path` 查找目录，节点库和游戏公共库使用相同规则。显式配置的目录不存在时启动失败。

框架发现目录下含 `init.lua` 或 `request.lua` 的直接子目录。省略 `module_order` 时按名称排序；配置时必须列全所有发现的模块，未知、重复或遗漏名称会使启动失败。这里只表达顺序，不引入依赖图。

具有 `new` 的数据模块按此顺序构造实例；所有实例构造完成后，依次执行模块 `on_load`，最后执行 handler `on_load`。卸载时先执行 handler `on_unload`，再按相反顺序执行模块 `on_unload`。加载失败时只回收已完成加载的模块；卸载重试跳过已成功卸载的模块。`request.lua` 的加载与协议注册也遵循模块顺序。

内存实体的显式创建、存储配置和路由接口见[实体开发](entity.md)。

## 停服钩子

`skyext.node_shutdown_api.add_hook(phase, cmd)` 在本服务注册停服命令，按注册顺序执行：

1. `stop_accepting`：关闭对外入口，停止接入新请求。
2. `drain`：排空业务任务、停止业务定时器。框架不推断游戏任务的完成条件，由游戏实现此命令。
3. 框架卸载所有实体并落库。
4. `release`：释放其他资源。
5. 停止服务发现、撤销节点租约、关闭日志并退出。

钩子返回 `true` 或无返回值表示成功，返回 `false, reason` 或抛错会阻止进入下一阶段，进程保持运行，日志记录失败原因。同一阶段的其他钩子仍会执行。排查后再次调用 GM `shutdown` 即可重试，钩子须可重复执行。GM 的 `timeout` 只控制实体卸载；钩子自己的等待须自行设置超时。

## 部署包

`package game` 输出 `<game>/skyext.zip`，保持工程内框架目录和游戏目录的相对位置。框架必须放在工程内部；开发时可以使用工程外的框架，但需先将其放入工程再打包。

业务 Lua 编译为当前框架 Lua 版本的字节码；游戏 `etc/`、`tools/`、`proto/`、`schema/`、`build/` 保留原文，其他运行资源也进入部署包。测试文件、夹具目录、临时配置、本地日志、依赖源码与构建缓存不进入游戏部署包。使用与开发目录一致的相对路径配置，解压后从工程根目录启动。`package framework` 则始终打包 CLI 所属框架，产物写入框架的 `release-assets/`。

C# DTO、显式字段映射与 SPB 的生成方式见 [C# 客户端协议生成](client_csharp_generation.md)。
