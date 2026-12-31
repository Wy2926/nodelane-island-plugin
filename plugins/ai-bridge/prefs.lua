-- 偏好页：豆包凭据与桥接令牌都是凭据槽，设置里只留槽引用。
local f = require "island.forms"
local doubao = require "doubao"

local M = {}

M.mount = f.page { tabs = {
    { id = "doubao", title = "豆包", children = {
        f.form {
            key = "doubao", title = "豆包接入",
            fields = {
                f.secret("cookie", "豆包 Cookie", {
                    placeholder = "可整段粘贴 Cookie 请求头，需包含 sessionid=…",
                }),
            },
            test = function(values, secret, done) return doubao.test(values, secret, done) end,
        },
    } },
    { id = "bridge", title = "桥接", children = {
        island.prefs.settings_section { keys = { "port", "allow_lan", "keep_done" } },
        f.form {
            key = "bridge", title = "访问令牌",
            fields = {
                f.secret("token", "访问令牌", {
                    placeholder = "局域网访问必填，请求需带 X-Island-Token",
                }),
            },
        },
    } },
} }

return M
