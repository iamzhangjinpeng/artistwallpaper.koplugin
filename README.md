# artistwallpaper.koplugin · 乐队歌词壁纸

面向 KOReader（Kindle 墨水屏）的乐队歌词壁纸插件：添加你喜欢的乐队或歌手，优先从 iTunes 国区拉取热门 Top 10 单曲高清封面与精选流行歌词，在本地合成仿 `onepage.koplugin` 风格（上部专辑封面 + 专辑条 + 底部左栏歌词/歌手/歌名 + 底部右栏日历）的 16 级灰阶墨水屏壁纸，支持每天自动换图、即时预览、安全接管屏保、手势绑定与在线更新。

<!-- strip-for-release:begin
     本节连同标记一起在打包时删除：图片指向仓库 img/，安装 zip 里没有它。
     GitHub 上正常显示。 -->

## 效果预览

测试歌手：**赵雷** · 曲目：**梦中的哈德森 · 《吉姆餐厅》**（1072×1448 · 16 级灰阶抖动）

### 经典灰（`classic` · OnePage 同款灰阶观感）

| 白底圆角卡（`card`） | 满版圆角卡（`poster`） | 全屏（`fullscreen`） |
| --- | --- | --- |
| <img src="img/preview-classic-card.jpg" width="248"> | <img src="img/preview-classic-poster.jpg" width="248"> | <img src="img/preview-classic-fullscreen.jpg" width="248"> |

### 高对比白（`high` · 墨水屏高对比默认）

| 白底圆角卡（`card`） | 满版圆角卡（`poster`） | 全屏（`fullscreen`） |
| --- | --- | --- |
| <img src="img/preview-high-card.jpg" width="248"> | <img src="img/preview-high-poster.jpg" width="248"> | <img src="img/preview-high-fullscreen.jpg" width="248"> |

<!-- strip-for-release:end -->

## 功能特性

- **歌手管理与 iTunes 校验**：添加歌手时自动请求 Apple iTunes Search API（支持 `cn` / `us` / `hk` 自动回退及 `musicArtist` 跨区实体解析），过滤无关同名艺人与伴奏/致敬版，无有效单曲时禁止入库并给出友好提示；歌手数据原子化存于 KOReader 设置目录的 `artists.json`，升级插件不丢数据。
- **热门单曲与高清封面**：随机或按列表轮换抽取歌手，再从其 Top 10 热门单曲中随机抽取 1 首，自动拼接 `1200x1200bb` 高清专辑封面（下载失败自动回退 `600x600bb` / 原始图）。
- **双源歌词抓取与智能筛选**：
  - 默认按中英文自动选源（中文优先 **网易云音乐**，外文优先 **LRCLIB**，双向互为兜底；也可在设置中手动指定优先源）；
  - 网易云支持自动顺延最多 5 个同歌手候选 `song_id`，避开版权空词条目；
  - 自动过滤演职员表与语气词，按**重复度、歌曲位置（0.25~0.78 副歌区间）、句式长度、情绪意象词**打分，从 Top 3 高分候选中挑出 2～4 行最具代表性的歌词。
- **仿 OnePage 墨水屏灰阶拼图**：
  - 支持 **白底圆角卡（`card`）**、**满版圆角卡（`poster`）**、**全屏（`fullscreen`）** 三种样式，以及 **高对比白（`high`）** / **经典灰（`classic`）** 两套配色（切换样式或配色直接离线重绘）；
  - 上部方形专辑封面 + 中间专辑条 + 底部左栏歌词与 `—— 歌手 · 歌名` + 底部右栏日历（星期 / 大号日期 / 月年）；
  - 内置深色封面自适应亮度 LUT 与 16 级灰阶抖动输出，避免深色封面糊成死黑。
- **每天自动换一张 + 手动随时触发**：
  - 默认开启「每天自动换一张」：按北京时间（UTC+8）跨日静默后台自动抽取新壁纸并更新屏保，启动 8 秒后首次检查、每 5 分钟周期兜底（休眠唤醒跨日立即触发），Wi-Fi 重连期间自动指数退避重试，**不弹窗、不打断阅读**；
  - 随时可在菜单或绑定手势手动点击「生成一张乐队歌词壁纸」强制换新，并即时预览。
- **屏保安全接管、手势与在线更新**：
  - 接管屏保前自动备份原 `screensaver_*` 设置，关闭或停用插件时无损恢复；
  - 注册 `Dispatcher` 动作，支持手势一键生成或预览壁纸；
  - 内置手动「检查插件更新」（GitHub Releases 最新正式版、HTTPS 证书域名校验、SHA-256 校验、原子替换与 `.previous` 回滚备份）。

## 目录结构

```text
artistwallpaper.koplugin/
├── _meta.lua                 # 插件元信息
├── main.lua                  # KOReader 主入口、菜单、子进程调度、在线更新与 Dispatcher 注册
├── config.lua                # 默认配置、持久化读写与 artists.json 管理
├── update.lua                # GitHub Releases 在线自更新（SHA-256 校验 + 原子替换回滚）
├── api/
│   ├── http.lua              # HTTP/HTTPS 传输、重定向/体积控制与 JSON 编解码
│   ├── itunes.lua            # iTunes Search API：歌手校验、Top 10 热门曲、高清封面
│   └── lyrics.lua            # 网易云 + LRCLIB 双源歌词抓取与流行歌词打分器
├── composer/
│   ├── layout.lua            # 仿 OnePage 竖屏日历几何排版与墨水屏自适应 LUT
│   └── wallpaper.lua         # 墨水屏灰阶拼图、圆角裁切、抖动输出与 PNG 校验发布
├── data/
│   └── artists.json          # 初始歌手数据模板（运行时存于 KOReader settings 目录）
├── scripts/
│   └── package_release.sh    # 生成发布 ZIP 并输出 SHA-256 摘要
└── tests/
    └── run_tests.lua         # LuaJIT 离线单元测试
```

## 安装与使用

1. 从 Releases 下载 `artistwallpaper.koplugin-vX.Y.Z.zip` 并解压，或直接将 `artistwallpaper.koplugin/` 文件夹拷贝到设备的 KOReader 插件目录（Kindle 为 `/mnt/us/koreader/plugins/`）。
2. 重启 KOReader，在 **工具 → 乐队歌词壁纸** 中打开菜单：
   - **自动配置屏保**：顶层勾选开关，开启前自动备份原屏保设置，取消勾选即恢复；
   - **添加乐队 / 歌手**：输入乐队或歌手名并通过 iTunes 校验添加；
   - **生成一张乐队歌词壁纸**：抽取乐队/歌手与 Top 10 热门单曲，合成壁纸并预览/设为屏保；
   - **管理已添加乐队 / 歌手**：查看列表、为指定乐队/歌手生成壁纸或删除；
   - **检查插件更新 (vX.Y.Z)**：展示当前版本并手动检查安装 GitHub 最新正式版；
   - **设置**：每天自动换一张、输出路径、歌词行数偏好、歌词源策略、默认区服、壁纸样式与配色。
3. 可在 KOReader **手势管理器** 中绑定动作「生成乐队歌词壁纸」或「预览当前乐队歌词壁纸」。

## 开发与打包

```sh
luajit tests/run_tests.lua       # 运行全部离线单元测试
sh scripts/package_release.sh    # 生成 dist/artistwallpaper.koplugin-vX.Y.Z.zip 与 SHA-256
```

## 参考

- 渲染管线、圆角裁切、屏保接管与在线更新回滚机制参考：[onepage.koplugin](https://github.com/iamzhangjinpeng/onepage.koplugin)
