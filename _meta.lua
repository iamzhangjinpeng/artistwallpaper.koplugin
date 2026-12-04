local _ = require("gettext")

return {
    fullname = _("乐队歌词壁纸"),
    description = _("管理喜欢的乐队与歌手，优先从 iTunes 国区获取热门单曲与高清专辑封面，抓取并筛选精选流行歌词，合成仿 OnePage 日历版式的墨水屏灰度壁纸并支持自动换图、预览与在线更新。"),
    author = "iamzhangjinpeng",
    version = "0.1.3",
    depends = {},
    device_support = { "Kindle" },
}
