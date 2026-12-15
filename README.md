# 微信读书进度同步插件

这是一个用于 KOReader 的**阅读进度同步插件**：把你已经在 KOReader 打开的本地书籍，与微信读书书架中的对应书籍关联起来，只同步阅读位置。

🚫📥 **本插件绝不下载微信读书书籍正文，也不下载、解密、保存或传播违规/未经授权的书籍！**

📚 **Kindle 端要阅读的书，必须由你自行合法获取并下载到本地，再用 KOReader 打开。**

🔗🔄 **本插件只负责关联本地书籍与微信读书书籍，并双向同步阅读进度！**

⏱️ **Kindle 端阅读不记录、不上报阅读时长；上传参数 `rt` 固定为 `0`！**

## 功能一览

- **双向同步进度**：可把本地进度上传到微信读书，也可把微信读书的进度同步回本地。
- **封面书架**：以分页封面墙浏览微信读书书架，优先显示置顶和最近阅读的书；封面缩略图来自官方书架接口。
- **Bookshelf 可选集成**：安装支持 Shelf Source API v1 的 Bookshelf KOPlugin 后，可把微信读书书架作为 Bookshelf 的自定义书架使用；未安装时，本插件自己的书架照常可用。
- **书籍详情**：点开书籍可查看官方简介、作者等信息和云端进度，也可直接把它绑定到当前打开的本地书籍。无需手动输入 `bookId`。
- **同步前由你确认**：发现本地与云端进度不同时显示差异，让你选择保留哪一边；自动检查默认关闭。
- **恢复上次阅读位置**：重新打开书籍时，可选择恢复关闭时的本地进度。

## 内容范围

为匹配书籍和完成进度同步，插件会读取微信读书官方接口返回的书名、作者、书籍信息和阅读进度；书架封面缩略图可能单独缓存。上传进度时会读取 Web Reader 会话信息。笔记、划线、想法、公众号和书评均不在同步范围内。

## 当前开发状态

版本：0.1.0。基础同步与登录流程已完成 Kindle 实机验证；本次新增的封面书架和详情页需要安装新版后复测。

已完成代码：
- KOReader 主菜单入口与本机设置存储。
- 官方 Skill Agent Gateway：书架、书籍信息、章节目录、云端阅读进度。
- Gateway 请求版本更新至腾讯官方 Skill 1.0.6；支持后台子进程请求。
- 本地文档进度读取（当前以 KOReader 页数比例为统一基准）与百分比跳转。
- 基于官方章节 wordCount 的双向映射：本地全书比例→微信读书章节 UID/章节序号/章节内偏移，用于上传；微信读书章节坐标→全书比例，用于云端进度跳转；缺少章节坐标时回退到 Gateway 百分比。
- Web 协议签名与加密辅助代码。
- Web Cookie 独立存储与 Cookie jar 管理。
- Web Reader HTTP 请求层，显式重定向处理。
- 基于 KOReader ffi/util 子进程的后台 HTTP 请求，避免网络请求直接阻塞 UI 线程。
- Web Reader QR 登录流程：获取登录 UID、展示二维码、轮询登录状态、四位 OTP 输入；扫码过程使用独立临时 Cookie jar，认证成功后才替换旧账号凭据。
- Reader Context 初步实现：官方 Gateway 获取书籍元数据、章节目录和云端进度；Web Reader 页面只用于提取 psvts、pclts、token 等会话字段。
- 上传 payload 构造；阅读时长字段 rt 固定为 0。
- 异步进度上传编排器：先发送进入阅读状态请求，再发送进度上报；服务器明确接受后才报告成功。
- 上传失败时仅对 Reader 会话解析类错误尝试一次 Cookie 续期和上下文重试；Gateway 读取错误不会触发续期。
- 书架使用封面卡片分页展示书名、作者、分类和置顶状态；封面只按当前页在后台加载。打开书目详情后可查看官方简介、云端进度，或绑定到当前打开的本地书籍。
- 可选注册为 Bookshelf 的自定义书架来源，兼容其 Shelf Source API v1。两种书架共用本插件 `cache/weread_covers/` 中的一份封面原图；Bookshelf 只为当前可见书目临时渲染显示图，不额外保存一套封面缩略图。没有安装 Bookshelf 时，本插件继续提供独立封面书架。
- 主菜单只保留日常设置、扫码登录、书架浏览、手动/自动同步和解除绑定等功能；连接、Reader Context 和上传等独立测试入口已从菜单移除。
- 书架自动匹配只推荐唯一的本地书名匹配结果，并让用户确认；遇到同名或版本不确定时不静默绑定。
- 书架列表显示微信读书官方 `/shelf/sync` 返回的 `cover` 缩略图；只按当前页在后台加载，缓存在 KOReader 数据目录 `cache/weread_covers/`。封面缺失、网络失败或图片无效时，仍可通过书名和作者完成选择。
- 自动检查同步：KOReader 打开书籍时检查一次；阅读期间累计 8 次翻页并空闲 20 秒后再次检查，自动检查间隔至少 180 秒；发现差异仍弹出本地/云端/暂不处理选项，不会静默覆盖进度；默认关闭。
- 生命周期恢复：休眠时取消待执行检查但保留当前书籍状态；唤醒后延迟重新检查；若唤醒时离线则等待 NetworkConnected 事件后重试；网络断开事件会标记待恢复检查。关闭文档时递增请求代次，丢弃旧文档的异步检查回调，避免在新书或桌面显示过期冲突对话框。
- 关闭进度本地暂存：关闭已绑定书籍时，将最后可读取的本地百分比、页码、bookId 和文件快速指纹写入 KOReader 插件设置；下次打开同一路径时核验绑定和文件指纹。若 KOReader 恢复位置与关闭时记录不同，先显示“恢复关闭时进度 / 保留当前进度 / 稍后决定”，在用户选择前暂停该书的自动云端检查。恢复只执行本地跳转，不上传或覆盖云端；稍后决定会保留记录到下次打开。解除绑定会同时清除该书的暂存记录。
- 绑定时记录本地文件大小、完整 SHA-256、首尾采样 SHA-256 和可用的修改时间；同步前用轻量指纹检测文件替换，避免每次同步都重新哈希整本书。
- Reader 状态解析、双向章节坐标映射和手动同步协调器测试用例与 Lua Language Server 静态检查。

已知限制：
- 章节偏移单位、章节字数与阅读器进度比例并非所有书籍格式都完全一致；章节映射属于近似定位，不承诺段落级精度。
- 文件替换检测采用大小、修改时间（可用时）和首尾采样哈希快速校验；极端情况下，若文件中段被修改且大小、时间、采样均保持不变，仍可能漏检。
- 微信读书服务端接口可能变化；若接口行为变化，需要按新的官方文档和实测结果更新。

## 官方接口优先策略

优先使用腾讯官方 Skill Agent Gateway：
- `/shelf/sync`：读取书架。
- `/book/info`：读取书籍元数据。
- `/book/chapterinfo`：读取章节目录。
- `/book/getprogress`：读取云端阅读进度。

Gateway 使用 `POST https://i.weread.qq.com/api/agent/gateway`，通过 `Authorization: Bearer <API_KEY>` 鉴权。请求体中的 `api_name`、业务参数和 `skill_version` 平铺在顶层。当前 Skill 版本为 1.0.6。

目前官方 Gateway 文档没有提供阅读进度写入接口。因此，上传暂时必须使用 Web Reader 会话接口 `/web/book/read`；不能将其描述为官方 Skill Gateway 写入能力。

## 两种认证方式

Skill API Key 用于官方 Agent Gateway 的书架、书籍、章节和云端进度读取。Web Reader Cookie 用于 Web 阅读会话及进度上传。两者是不同凭证，分别保存在插件本地设置中。

不要把 API Key 或 Cookie 提交到 Git 仓库或聊天记录中。

## Bookshelf KOPlugin 集成

安装支持 Shelf Source API v1 的 Bookshelf KOPlugin 并重启 KOReader 后，本插件会自动注册“微信读书书架”来源。第一次使用时，在 Bookshelf 中新增书架，在“来源 / 分组”中选择“微信读书书架”；随后即可用 Bookshelf 的封面网格或列表浏览微信读书书目。封面原图只保存在本插件 `cache/weread_covers/` 一份；Bookshelf 通过自定义封面接口按可见页面临时渲染，避免再存一套缩略图。

未安装 Bookshelf 或其版本不支持 Source API v1 时，集成会自动跳过；微信读书同步插件原有的独立书架仍可使用。Bookshelf 里的微信读书条目只展示元数据并打开详情操作，不会打开或下载微信读书书籍正文。

### 在电脑上设置 API Key

插件读取 `DataStorage:getSettingsDir() .. "/weread_sync.lua"`。通常该文件位于 KOReader 安装/数据目录下的 `settings/weread_sync.lua`。Kindle 上的 KOReader 根目录会因安装方式不同而异；用 USB 连接电脑后，在 KOReader 的 `settings` 文件夹中创建或编辑 `weread_sync.lua`，保存后重启 KOReader。

如果文件尚不存在，内容格式为：

```lua
return {
    ["api_key"] = "粘贴你的 wrk- API Key",
}
```

如果文件已经存在，只修改其中的 `api_key` 值并保留其他设置，避免覆盖已保存的登录 Cookie 和书籍绑定。该文件包含本地凭证，不要放进项目仓库。

## 扫码登录

插件菜单中新增“扫码登录 Web Reader”。请求在 KOReader 子进程中执行，UI 线程只负责显示二维码、验证码输入和状态更新。登录会话保存在插件本地设置中。

扫码登录流程已完成 Kindle 实机验证。Cookie 续期和登录状态依赖微信读书服务端行为；若服务端调整登录协议，需要按实际响应更新。

## Reader Context

在书架中打开书籍详情，可通过官方 Gateway 查看该书的云端进度和章节目录，不要求 Web Reader 登录。手动同步会自动使用当前本地书籍的绑定；尚未绑定时，可从书架选择书籍并在详情页完成绑定，不需要输入 `bookId`。章节目录和云端进度不再通过旧版 Web 私有目录接口获取。

Reader Context 用官方书籍和进度数据配合 Web Reader 会话字段；缺少必要会话字段时会停止上传，不伪造会话值或覆盖云端进度。

## 上传约束

上传接口为 Web Reader 的 `/web/book/read`。上传参数中的 `rt` 固定为 0；本插件不主动累计或提交阅读时长。上传前必须获得有效 Reader Context，并使用真实章节 UID、章节偏移和进度。

## 项目结构

- `main.lua`：KOReader 插件入口和菜单。
- `weread_sync/settings.lua`：本机设置、凭证和书籍绑定存储。
- `weread_sync/api.lua`：官方 Skill Gateway API 与后台请求。
- `weread_sync/cover_cache.lua`：微信读书官方封面缩略图的后台下载与本地缓存。
- `weread_sync/shelf_menu.lua`：分页封面书架界面。
- `weread_sync/reader_context.lua`：组合官方云端数据与 Web Reader 会话上下文。
- `weread_sync/reader_state.lua`：解析 Web Reader 页面中的会话字段。
- `weread_sync/cookie.lua`：Web Cookie 管理。
- `weread_sync/web_client.lua`：Web Reader HTTP 请求和后台传输。
- `weread_sync/qr_login.lua`：Web Reader 扫码登录状态机。
- `weread_sync/report.lua`：进度上报 payload 构造。
- `weread_sync/protocol.lua`：微信读书 Web 协议与签名。
- `weread_sync/crypto.lua`：协议所需哈希实现。
- `weread_sync/position.lua`：本地文档进度。
- `weread_sync/identity.lua`：本地书籍完整 SHA-256 与轻量文件指纹。
- `weread_sync/position_mapper.lua`：全书比例与微信读书章节坐标的双向映射（近似定位）。
- `weread_sync/sync_manager.lua`：书籍绑定、进度差异比较和显式冲突处理。
- `weread_sync/auto_sync.lua`：KOReader 阅读生命周期触发、翻页阈值、空闲防抖和自动检查冷却。
- weread_sync/checkpoint.lua：关闭进度暂存记录的构建、文件身份核验和恢复判断。
- `spec/`：基础测试。

## 测试说明

Windows 测试机已安装可独立运行的 LuaJIT 2.1.1793275035（来自 MSYS2 UCRT64 官方包，SHA-256 已校验），并保留 Fengari 0.1.5 作为第二测试运行时。17 组单元测试已分别在 LuaJIT 和 Fengari 下全部通过，新增书架响应归一化和本地文件指纹测试。测试覆盖进度换算、章节映射、协议签名、MD5/SHA-256 校验向量、Cookie 解析、Reader State、Reader Context、payload 构造、上传编排器（拒绝、续期失败、异常恢复及并发场景）、Web Client 的 Cookie 续期提交/回滚，以及手动同步协调器的绑定、差异判断、云端跳转、本地上传和过期快照保护；自动同步调度器的开书检查、翻页计数、空闲防抖、冷却、休眠/唤醒、离线等待、网络恢复、关闭和重新启用；关闭进度暂存记录的构建、文件指纹校验、进度差异判断和本地设置的保存/清理。测试中的 KOReader FFI、LuaSocket 和 UI 依赖使用 mock，不代表真实子进程、UI 生命周期或网络请求已通过验证；本次新增书架界面尚未完成 Kindle 实机复测。可双击 `D:\weread\test-runtime\run-tests.cmd` 在 LuaJIT 下重跑；`run-tests-fengari.cmd` 用于第二运行时复核。

## 许可

项目包含从原微信读书 KOReader 插件适配的协议与加密代码。相关代码按 AGPL-3.0-only 使用，详见 LICENSE 和 THIRD_PARTY_NOTICES.md。
