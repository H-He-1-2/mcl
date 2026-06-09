# MCL

一个用 Zig 写的 Minecraft 启动器。没有依赖、没有 GUI、没有 Electron。

从原版 fork 而来，砍掉了微软登录，强制离线模式。没有正版验证，启动时直接填充离线凭证。

## 能干什么

- 下载游戏版本（客户端、库、资源文件），并行下载，SHA1 校验
- 安装 Fabric / Quilt 加载器
- 启动游戏
- Linux / Windows / macOS 都能用
- 国内走 BMCLAPI 镜像加速

## 构建

需要 Zig 0.16.0。

```
zig build
zig build test
zig build windows           # 交叉编译到 Windows
zig build -Doptimize=ReleaseSafe
```

输出在 `zig-out/bin/mcl`。

## 用法

```
mcl install <version>                   # 下载版本（支持 "latest"）
mcl install-loader <type> <mc> [ver]    # 安装 Fabric/Quilt
mcl launch <version> [选项]             # 启动游戏
```

启动选项:

| 参数 | 默认值 | 说明 |
|------|--------|------|
| `offline` | — | 离线模式 |
| `--width <W>` | `854` | 窗口宽 |
| `--height <H>` | `480` | 窗口高 |
| `--memory <size>` | `4G` | 最大内存 (`-Xmx`) |
| `--jvm-args-override <参数>` | — | 替换默认 JVM 参数 |

## 配置

`~/.minecraft/mcl.json`（Linux/macOS）或 `%APPDATA%\.minecraft\mcl.json`（Windows）

```json
{
  "java_path": "java",
  "jvm_memory": "4G"
}
```

## 项目结构

```
src/main.zig              入口
src/core/                 配置、文件、镜像
src/launcher/             JVM 参数、原生库、进程
src/loader/               Fabric/Quilt 安装
src/network/              下载引擎
src/version/              版本解析、配置合并
```
