# EverythingMac — macOS 极速文件搜索工具

受 [Voidtools Everything](https://www.voidtools.com/zh-cn/) 启发专为 macOS 打造的**原生轻量、毫秒级响应**文件与文件夹快速搜索工具。包含 **原生 AppKit 桌面客户端 (`EverythingMac.app`)** 与配套 **命令行工具 (`es`)**。

---

## 核心架构亮点

1. **内核级批量目录扫描 (`CFastScanner` / `getattrlistbulk`)**
   - 直接调用 macOS Darwin 内核系统调用 `getattrlistbulk(2)`，单次系统调用即可批量读取数百个目录项的名称、文件类型、大小、修改时间、Inode 与 BSD 标志位，比常规逐文件 `stat` 快数倍。
   - 自动识别并跳过 APFS Firmlink（如 `/System/Volumes/Data` 镜像挂载），全盘扫描无重复记录；遇到不支持批量属性的网络卷自动回退至 POSIX `readdir + fstatat`。
2. **紧凑内存 Arena 索引 (`CompactFileArena`)**
   - 每条文件记录采用 **32 字节定长值类型 (`FileRecord`)** + 连续 UTF-8 字节池 + 共享父目录表，零对象指针与 ARC 开销，百万级文件仅占用约 55 MB 内存。
   - 搜索过程基于多核 `DispatchQueue.concurrentPerform` 直接在底层字节切片上执行 `memchr`/`memcmp` 与非递归 UTF-8 通配符匹配，**10 万～100 万级文件毫秒级出结果**。
3. **磁盘持久化缓存 (`.evidx`) + `FSEvents` 实时增量更新**
   - 索引以紧凑二进制块写入 `~/Library/Application Support/EverythingMac/index.evidx`，冷启动 `mmap` 毫秒级恢复。
   - 通过 `CoreServices` `FSEventStream`（持久化 `FSEventStreamEventId`）监听文件增删改重命名，局部增量刷新对应目录。
4. **原生 AppKit 界面 + 配套 `es` CLI**
   - 零 Electron 依赖，百万行虚拟化 `NSTableView`、扩展名级系统图标内存缓存（120 FPS 丝滑滚动）、空格键原生 **Quick Look 快速预览**、菜单栏常驻与全局呼出快捷键（默认 `⌥ Space`，无需辅助功能权限）。

---

## 编译与运行

仅需安装 macOS **Command Line Tools**（无需安装完整 Xcode）即可一键编译打包：

```zsh
zsh scripts/build_app.sh
```

如需直接生成可分发安装的 `.dmg` 磁盘镜像安装包（默认版本号 `v1.0.1`）：

```zsh
zsh scripts/build_dmg.sh v1.0.1
```

构建产物位于 `dist/` 目录：
- **安装包镜像**：`dist/EverythingMac-v1.0.1.dmg`（附带 `EverythingMac-v1.0.1.dmg.sha256` 校验文件）
- **桌面应用**：`dist/EverythingMac.app`
  ```zsh
  open dist/EverythingMac.app
  ```
- **命令行工具**：`dist/es`（可软链或复制到 `/usr/local/bin/es`）
  ```zsh
  ./dist/es "*.swift"
  ./dist/es --stat
  ```
- **运行单元与性能基准测试**：
  ```zsh
  ./.native_build/bin/EverythingTests
  ```

---

## Everything 搜索语法支持

| 语法 | 示例 | 说明 |
| :--- | :--- | :--- |
| 空格 (`AND`) | `report 2026 pdf` | 同时匹配多个关键词 |
| 竖线 (`OR`) | `jpg \| png \| webp` | 满足任一条件即可（优先级高于空格） |
| 感叹号 (`NOT`) | `swift !Tests` | 排除匹配项 |
| 尖括号分组 | `<foo bar> \| baz` | 组合复杂布尔表达式 |
| 双引号精确词组 | `"My Notes.md"` | 匹配包含空格的完整短语 |
| 通配符 `*` / `?` | `*.swift`、`IMG_????.JPG` | `*` 匹配任意字符，`?` 匹配单个 UTF-8 字符 |
| 扩展名过滤 | `ext:swift;c;h` | 分号或逗号分隔多个扩展名 |
| 大小过滤 | `size:>10mb`、`size:1mb..50mb`、`size:empty` | 支持 `b/kb/mb/gb/tb` 及 `tiny/small/medium/large/huge/gigantic` |
| 修改时间过滤 | `dm:today`、`dm:<24h`、`dm:2026-01..2026-06` | 支持 `today/yesterday/thisweek/thismonth/last7days/<7d/>2025-01-01` |
| 文件夹 / 文件限定 | `folder:`、`file:config` | 仅限文件夹或普通文件 |
| 父目录限定 | `parent:~/Downloads` | 仅匹配该目录的直属子项 |
| 修饰符 | `case:ReadMe`、`ww:main`、`path:src/app` | 局部大小写敏感、全字匹配、完整路径匹配 |
| 正则表达式 | `regex:^test_\d+\.py$` | 单项正则匹配（或按 `⌘R` 开启全局正则） |

---

## 桌面端常用快捷键

- `⌥ Space`（可在偏好设置修改）：全局呼出 / 隐藏搜索窗口
- `⌘ F`：聚焦搜索输入框
- `↑` / `↓`：在搜索框输入时直接上下选择结果行
- `↩` (Return)：打开选中文件或文件夹
- `⌘ ↩`：在 Finder 中显示并选中文件
- `Space` / `⌘ Y`：调用 macOS 原生 Quick Look 快速预览
- `⌥ ⌘ C` / `⇧ ⌘ C` / `⌘ C`：复制完整路径 / 复制文件名 / 复制文件对象
- `⌘ I` / `⌘ B` / `⌘ U` / `⌘ R`：切换区分大小写 / 全字匹配 / 匹配路径 / 正则模式
- `⌘ ⇧ R`：立即重新扫描并重建索引
- `⌘ ,`：打开偏好设置（自定义索引目录、排除目录名、快捷键）
