local _ = require("gettext")

return {
    name = "artistwallpaper",
    fullname = _("歌手歌词壁纸"),
    description = _("管理喜欢的歌手，调用 iTunes Search API 获取热门单曲与高清专辑封面，抓取并筛选精选流行歌词，合成适配墨水屏的灰度壁纸并支持预览或设为屏保。"),
    author = "iamzhangjinpeng",
    version = "0.1.0",
    depends = {},
    device_support = { "Kindle" },
}
