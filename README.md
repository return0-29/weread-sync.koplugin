# 微信读书进度同步（KOReader）

一个面向 KOReader 的微信读书插件：将设备上的本地书籍与微信读书书架关联，并在两端之间双向同步阅读进度。

本插件不会下载微信读书书籍正文，也不提供书籍下载、解密或分发功能。

设备上阅读的书籍需由用户自行合法取得并保存到本地。

插件仅负责书籍关联、书架展示与阅读进度双向同步，不记录或上报阅读时长。

## 主要功能

### 1. 账号登录与授权

- **扫码连接微信读书**：通过二维码登录 Web Reader 并保存 Cookie，支持随时取消扫码与查看登录/授权状态。
- **Skill API Key**：支持手动设置 Skill API Key，用于获取书架等官方接口数据。
- **异常自动重试**：同步/上传时遇到 Cookie 更新或短暂网络异常会自动重试。

### 2. 高精度双向进度同步

- **章节级对齐 + 摘要锚点定位**：结合 TOC 目录章节、章内阅读比例、整数百分比与 GotoPage，并在目标页前后 4 页窗口内匹配微信读书云端 summary 文本摘要（同时过滤附录、目录等辅助标题），显著降低跨端翻页偏差。
- **多文档引擎兼容**：支持 crengine / EPUB 文档的 XPointer 页面文本读取回退，并包含末页越界保护。
- **手动与自动同步**：
  - 支持在菜单中手动同步当前书籍、查看本地/云端进度。
  - 可选开启“自动检查并提示同步”，打开书籍时对比两端进度并由用户决定同步、保留当前进度或稍后决定。
- **离线补传队列（pending_uploads）**：
  - 关闭已关联书籍时，联网且已登录则弹窗询问是否上传进度。
  - 未联网或未登录时不弹窗打扰，静默写入本地补传队列；联网重连后弹出补传提示（已防重入防叠加），也支持在菜单中手动“补传离线进度”或清空队列。
  - 自动识别 upload_busy 状态并友好提示，不误计为上传失败。

### 3. 双书架自适应海报墙 UI

- **统一极简海报墙**：本地书架与微信读书书架共用同一套白底极简海报墙布局，参考影视海报墙设计：
  - **全设备自适应**：根据屏幕宽高、DPI 与横竖屏自动计算最优行列数（竖屏通常 3×2，Scribe 等大屏 4×3，横屏 4–5 列），封面宽度撑满整列（1:1.38 竖版比例），字号与间距随屏幕自动缩放，并在底部翻页栏上方保留对称留白。
  - **清晰可读**：封面四周保留 1px 浅灰细描边，下方左对齐显示 2 行加粗书名与 1 行作者/状态副标题，宽度与封面 100% 齐平。
  - **角标化状态**：置顶（左上）与 已关联（右上）以极简小角标呈现。
  - **精简顶栏**：纯白底加粗 + 3px 黑线下划线 Tab 栏，搜索栏集成右侧 × 关闭按钮，避免多余空行占用空间。
- **书架搜索**：使用 KOReader 原生 InputDialog 弹窗，按书名/作者在当前书架内本地筛选（可正常清空与取消，不卡死）。
- **封面双回退与缓存**：
  - 优先请求 /t9_ 高清封面，失败时自动回退至接口返回的原始 cover URL（支持 http:// → https:// 升级与最多 2 跳重定向）。
  - 对于本地书架书籍及已关联本地文件的微信读书书籍，若云端无封面或下载失败，自动从本地 EPUB/PDF 提取内嵌封面并缓存（解决部分个人导入书籍无封面问题）。
  - 严格校验缓存图片文件大小（>= 32 字节）与 JPEG/PNG/GIF/WEBP 文件头，损坏封面自动回退为纯白细框文字占位。
- **持久化书架缓存**：优先展示本地缓存的云端书架元数据以加快打开速度与离线浏览，联网后后台静默刷新。
- **一键绑定与打开书籍**：点击书籍详情可查看云端进度、同步/绑定、解绑，或直接打开书籍（打开后自动触发同步）。

### 4. SimpleUI 适配

可选接入 SimpleUI，提供同步状态与书架模块（simpleui_bridge.lua、simpleui_module_shelf.lua、simpleui_module_status.lua、simpleui_widgets.lua）。未安装 SimpleUI 时静默跳过，无任何影响。

### 5. OTA 自动更新与 Kindle 网络兼容

- **在线检查与安装更新**：从 GitHub Releases 检查正式版（过滤 draft / prerelease），直接读取本插件目录 _meta.lua 的真实版本号（避免与其他插件 _meta.lua 冲突导致显示 0.0.0）。
- **重启提示优化**：优先调用 KOReader 原生 UIManager:askForRestart，不可用时回退 ConfirmBox 并在下一帧按安全顺序执行重启；重启完成后自动弹出 2 秒提示（重启完成，当前版本 X.Y.Z）。
- **版本回滚**：更新前自动保留 .bak 备份，支持在菜单中一键回滚到上一版本。
- **Kindle 网络兼容优化**：
  - 统一封装 weread_sync/http_util.lua，使用安全的 HTTP 状态码数值判断，且仅对纯 http:// 请求尝试 socket.tcp4，避免影响 https:// 的 TLS 握手。
  - 更新检查与下载内置多个 GitHub 加速镜像回退（ghfast.top / gh-proxy.com / ghproxy.net / gh.llkk.cc / github.moeyy.xyz），并配备系统 curl -4 兜底与 ZIP PK 魔数校验。
  - 检查网络前预判 NetworkMgr:isOnline()，设置超时并针对瞬态网络/DNS 错误自动重试一次，失败时给出明确提示。

## 安装方法

1. 前往 Releases 下载最新的 weread-sync.koplugin-vX.Y.Z.zip。
2. 解压后得到 weread-sync.koplugin 文件夹。
3. 将整个文件夹复制到 KOReader 插件目录（例如 koreader/plugins/weread-sync.koplugin/）。
4. 重启 KOReader，在顶部菜单「工具 → 微信读书进度同步」中即可找到。

## 快速上手

1. 进入「工具 → 微信读书进度同步 → 扫码连接微信读书」，使用微信扫码登录。
2. 如已有 Skill API Key，也可在菜单中手动填写。
3. 打开「书架」，在「本地书架」或「微信读书书架」中找到书籍并完成关联。
4. 关联后打开书籍可自动或手动同步进度；关闭书籍时联网状态会询问是否上传进度，离线时自动进入待补传队列。

## 常见问题

**个人导入的微信读书书籍没有封面？**
插件会先尝试高清封面链接，失败后自动回退原始链接；若该书已关联本地 EPUB/PDF 文件，还会自动提取本地内嵌封面并缓存。若文件本身没有内嵌封面，则会显示白底细框文字占位卡片。

**检查更新提示 DNS 解析失败？**
请确认 Kindle Wi-Fi 已连接并稍后重试；插件已内置多条加速镜像和 curl -4 兜底。

**更新后版本没变化？**
Lua 模块存在缓存，必须重启 KOReader 才能加载新版本。重启成功后顶部会出现 2 秒的「重启完成，当前版本 …」提示。

## 项目结构

```
weread-sync.koplugin/
├── main.lua                          # 插件入口、菜单注册、书籍详情与同步交互
├── _meta.lua                         # 插件元信息与版本号
├── README.md
├── LICENSE
├── THIRD_PARTY_NOTICES.md
├── weread_sync/                      # 核心模块
│   ├── api.lua                       # 微信读书官方接口封装（书架/搜索/书籍信息）
│   ├── web_client.lua                # 会话与网络请求客户端
│   ├── http_util.lua                 # 共享 HTTP 工具与 Kindle 网络兼容
│   ├── cookie.lua                    # Web Reader Cookie 管理
│   ├── qr_login.lua                  # 扫码登录
│   ├── identity.lua                  # 登录与授权状态
│   ├── crypto.lua                    # 协议加解密
│   ├── protocol.lua                  # 请求协议封装
│   ├── subprocess.lua                # 子进程通信（临时文件回传）
│   ├── settings.lua                  # 设置持久化
│   ├── local_shelf.lua               # 本地书架读取
│   ├── shelf_books.lua               # 书架数据过滤与整理
│   ├── shelf_view.lua                # 双标签页书架视图
│   ├── shelf_menu.lua                # 自适应海报墙网格
│   ├── shelf_cache.lua               # 云端书架持久化缓存
│   ├── cover_cache.lua               # 封面下载/缓存/文件头校验/本地封面提取
│   ├── position.lua                  # 阅读位置表示
│   ├── position_mapper.lua           # 本地与云端位置映射
│   ├── progress.lua                  # 进度读取与写入
│   ├── checkpoint.lua                # 章节级进度锚点
│   ├── reader_context.lua            # 阅读上下文（TOC/XPointer/页面文本）
│   ├── reader_state.lua              # 当前阅读状态
│   ├── report.lua                    # 进度上报
│   ├── auto_sync.lua                 # 自动检查与提示
│   ├── sync_manager.lua              # 双向同步调度
│   ├── uploader.lua                  # 进度上传与离线补传队列
│   ├── updater.lua                   # OTA 检查/下载/安装/回滚
│   ├── simpleui_bridge.lua           # SimpleUI 桥接
│   ├── simpleui_module_shelf.lua     # SimpleUI 书架模块
│   ├── simpleui_module_status.lua    # SimpleUI 同步状态模块
│   └── simpleui_widgets.lua          # SimpleUI 公共控件
└── spec/                             # Lua 单元测试（luatest）
    └── *_spec.lua
```

## 许可

本项目按 AGPL-3.0-only 发布。部分协议与加密代码基于原微信读书 KOReader 插件适配，详见 [第三方声明](THIRD_PARTY_NOTICES.md)。
