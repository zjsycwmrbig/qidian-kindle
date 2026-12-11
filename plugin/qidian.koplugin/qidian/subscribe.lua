-- Two-phase guarded single-chapter VIP subscription workflow (Quote -> Confirm -> Reconcile).
local UIManager = require("ui/uimanager")
local ConfirmBox = require("ui/widget/confirmbox")
local InfoMessage = require("ui/widget/infomessage")
local Api = require("qidian.api")
local Cache = require("qidian.cache")
local _ = require("gettext")

local Subscribe = {}
local in_flight = false
local seq = 0
local seeded = false

local function nextIdempotencyKey(book_id, chapter_id)
    if not seeded then
        seeded = true
        math.randomseed(os.time() + math.floor((os.clock() or 0) * 1000))
    end
    seq = seq + 1
    return string.format("k_%s_%s_%d_%d_%06d",
        tostring(book_id), tostring(chapter_id), os.time(), seq, math.random(0, 999999))
end

local function showMsg(text, timeout)
    UIManager:show(InfoMessage:new{
        text = text,
        timeout = timeout,
    })
end

local function fmtLabel(opts, fallback_title)
    local b = (type(opts.book_title) == "string" and opts.book_title ~= "") and opts.book_title or ("书号 " .. tostring(opts.book_id))
    local c = (type(fallback_title) == "string" and fallback_title ~= "") and fallback_title
        or ((type(opts.chapter_title) == "string" and opts.chapter_title ~= "") and opts.chapter_title or ("章节 " .. tostring(opts.chapter_id)))
    return b, c
end

local function markUnlocked(opts, msg)
    Cache.markChapterSubscribed(opts.book_id, opts.chapter_id)
    if msg and msg ~= "" then
        showMsg(msg, 2)
    end
    if type(opts.on_unlocked) == "function" then
        opts.on_unlocked()
    end
end

local function promptReconcile(opts, title_text, tx_id)
    local next_opts = {
        book_id = opts.book_id,
        chapter_id = opts.chapter_id,
        book_title = opts.book_title,
        chapter_title = opts.chapter_title,
        tx_id = tx_id or opts.tx_id,
        on_unlocked = opts.on_unlocked,
    }
    UIManager:show(ConfirmBox:new{
        text = title_text,
        ok_text = _("核对订阅状态"),
        cancel_text = _("稍后处理"),
        ok_callback = function()
            Subscribe.reconcile(next_opts)
        end,
    })
end

local function promptRequote(opts, text)
    UIManager:show(ConfirmBox:new{
        text = text,
        ok_text = _("重新获取报价"),
        cancel_text = _("取消"),
        ok_callback = function()
            Subscribe.start(opts)
        end,
    })
end

local function executeConfirm(opts, quote)
    if in_flight then
        showMsg(_("已有订阅操作进行中，请稍候"), 2)
        return
    end
    in_flight = true
    local bid = tostring(opts.book_id)
    local cid = tostring(opts.chapter_id)
    local quote_token = tostring(quote.quote_token or "")
    local idem_key = nextIdempotencyKey(bid, cid)
    local cur = tostring(quote.currency or "起点币")
    local price_str = quote.price and (tostring(quote.price) .. " " .. cur) or ""

    Api.async(function()
        return Api.subscribeConfirm(bid, cid, quote_token, idem_key)
    end, _("正在提交单章订阅") .. (price_str ~= "" and ("（" .. price_str .. "）") or "") .. _("，请勿重复操作…"),
    function(res, err, code, payload)
        in_flight = false
        if not res then
            if code == "quote_expired" then
                promptRequote(opts, tostring(err or "报价已过期，是否重新获取最新报价？"))
            elseif code == "reconcile_required" then
                local tx_id = type(payload) == "table" and payload.tx_id or nil
                promptReconcile(opts,
                    tostring(err or "本章存在待核对的订阅记录，请先核对订阅状态，切勿重复扣费。"),
                    tx_id)
            elseif code == "subscribe_disabled" or code == "subscribe_token_required" or code == "not_logged_in" or code == "agent_offline" or code == "cap_exceeded" then
                showMsg(tostring(err or "订阅未执行"))
            else
                -- Network drop or bridge timeout after dispatch: never suggest blind retry.
                promptReconcile(opts,
                    "订阅请求返回异常：" .. tostring(err or "超时或连接中断")
                    .. "\n\n无法确认是否已完成扣费，切勿直接重复提交。请点击“核对订阅状态”查询实际已购结果。",
                    type(payload) == "table" and payload.tx_id or nil)
            end
            return
        end

        local st = tostring(res.status or "unknown")
        local tx_id = res.tx_id
        if st == "confirmed" or st == "already_subscribed" or res.subscribed == true then
            local msg = res.message or (st == "already_subscribed" and "该章节已订阅，未重复扣费" or "订阅成功")
            markUnlocked(opts, msg)
        elseif st == "needs_browser_action" then
            promptReconcile(opts,
                "需要浏览器人工确认：\n" .. tostring(res.message or "请在 Mac 浏览器中完成安全验证或支付确认。")
                .. "\n\n完成后可点击“核对订阅状态”同步解锁。",
                tx_id)
        elseif st == "unknown" then
            promptReconcile(opts,
                "订阅结果待确认：\n" .. tostring(res.message or "已触发订阅，但尚未确认是否扣费成功。")
                .. "\n\n为避免重复扣费，请先点击“核对订阅状态”。",
                tx_id)
        elseif res.reason == "price_changed" then
            promptRequote(opts,
                tostring(res.message or "页面价格已发生变化，本次已中止扣费。") .. "\n\n是否重新获取报价？")
        else
            showMsg("订阅未完成：\n" .. tostring(res.message or "已中止，未发生扣费"))
        end
    end, {
        cancellable = false,
        timeout_s = 75,
        on_cancel = function() in_flight = false end,
    })
end

function Subscribe.start(opts)
    if type(opts) ~= "table" or not opts.book_id or not opts.chapter_id then return end
    if in_flight then
        showMsg(_("已有订阅操作进行中，请稍候"), 2)
        return
    end
    in_flight = true
    local bid = tostring(opts.book_id)
    local cid = tostring(opts.chapter_id)
    Api.async(function()
        return Api.subscribeQuote(bid, cid)
    end, _("正在通过 Mac 浏览器获取本章订阅报价…"), function(q, err, code, payload)
        in_flight = false
        if not q then
            if code == "reconcile_required" then
                local tx_id = type(payload) == "table" and payload.tx_id or nil
                promptReconcile(opts,
                    tostring(err or "本章存在未核对的订阅记录，请先核对订阅状态再发起新报价。"),
                    tx_id)
            else
                showMsg("获取订阅报价失败：\n" .. tostring(err or "未知错误"))
            end
            return
        end

        if q.status == "already_subscribed" or q.subscribed == true then
            markUnlocked(opts, q.message or "该章节已订阅，可直接阅读")
            return
        end

        local book_name, ch_name = fmtLabel(opts, q.chapter_title)
        local cur = tostring(q.currency or "起点币")
        local lines = {
            "单章 VIP 订阅确认",
            "书名：" .. book_name,
            "章节：" .. ch_name,
        }
        if q.price ~= nil then
            lines[#lines + 1] = "应付价格：" .. tostring(q.price) .. " " .. cur
        else
            lines[#lines + 1] = "应付价格：未能读取"
        end
        if q.balance ~= nil then
            local bal = tostring(q.balance) .. " " .. cur
            if q.gift_balance ~= nil and tonumber(q.gift_balance) and tonumber(q.gift_balance) > 0 then
                bal = bal .. "（含/另赠币 " .. tostring(q.gift_balance) .. "）"
            end
            lines[#lines + 1] = "账户余额：" .. bal
        end
        if q.daily_max_coins ~= nil then
            local spent = tonumber(q.daily_spent) or 0
            local pending = tonumber(q.daily_pending) or 0
            local extra = pending > 0 and ("，待核对 " .. tostring(pending)) or ""
            lines[#lines + 1] = string.format("今日额度：已用 %d%s / 上限 %d %s（单章上限 %d）",
                spent, extra, tonumber(q.daily_max_coins) or 0, cur, tonumber(q.max_coins) or 0)
        end

        if not q.can_confirm or not q.quote_token or q.quote_token == "" then
            lines[#lines + 1] = ""
            lines[#lines + 1] = "不可订阅：" .. tostring(q.block_reason or "报价未通过安全校验")
            showMsg(table.concat(lines, "\n"))
            return
        end

        lines[#lines + 1] = ""
        if q.auto_subscribe_checked == true then
            lines[#lines + 1] = "提示：订阅页“自动订阅”当前为勾选状态，提交前将尝试保持关闭。"
        end
        lines[#lines + 1] = string.format("说明：仅订阅这一章，不会开启自动订阅；报价约 %d 秒内有效，扣费不可撤销。",
            tonumber(q.expires_in) or 90)

        UIManager:show(ConfirmBox:new{
            text = table.concat(lines, "\n"),
            ok_text = string.format("确认订阅（%s币）", tostring(q.price)),
            cancel_text = _("取消"),
            ok_callback = function()
                executeConfirm(opts, q)
            end,
        })
    end, {
        on_cancel = function() in_flight = false end,
    })
end

function Subscribe.reconcile(opts)
    if type(opts) ~= "table" or not opts.book_id or not opts.chapter_id then return end
    if in_flight then
        showMsg(_("已有订阅操作进行中，请稍候"), 2)
        return
    end
    in_flight = true
    local bid = tostring(opts.book_id)
    local cid = tostring(opts.chapter_id)
    local tx_id = opts.tx_id
    Api.async(function()
        return Api.subscribeReconcile(bid, cid, tx_id)
    end, _("正在核对本章实际订阅状态…"), function(res, err)
        in_flight = false
        if not res then
            showMsg("核对订阅状态失败：\n" .. tostring(err or "未知错误"))
            return
        end
        if res.subscribed == true or res.status == "confirmed" then
            markUnlocked(opts, res.message or "核对完成：该章节已订阅")
            return
        end
        promptRequote(opts,
            tostring(res.message or "核对完成：该章节仍未订阅。") .. "\n\n是否现在重新获取报价？")
    end, {
        on_cancel = function() in_flight = false end,
    })
end

function Subscribe.showStatus()
    if in_flight then
        showMsg(_("已有订阅操作进行中，请稍候"), 2)
        return
    end
    in_flight = true
    Api.async(function()
        return Api.getSettings()
    end, _("正在读取中转端订阅配置…"), function(res, err)
        in_flight = false
        if not res then
            showMsg("读取失败：\n" .. tostring(err or "未连接到中转服务"))
            return
        end
        local sub = type(res.subscribe) == "table" and res.subscribe or nil
        if not sub then
            showMsg("当前中转服务版本不支持 VIP 单章订阅状态查询，请更新中转端。")
            return
        end
        local state_text
        if sub.ready then
            state_text = "已启用（安全校验就绪）"
        elseif sub.disabled_reason == "token_required" then
            state_text = "未就绪（已开 QD_ENABLE_SUBSCRIBE=1，但未设置 QD_TOKEN）"
        else
            state_text = "未启用（默认关闭）"
        end
        local lines = {
            "VIP 单章订阅配置（仅中转端环境变量可控）",
            "状态：" .. state_text,
            string.format("单章上限：%d 起点币", tonumber(sub.max_coins) or 0),
            string.format("每日上限：%d 起点币", tonumber(sub.daily_max_coins) or 0),
            string.format("今日已用：%d 起点币（待核对 %d，剩余 %d）",
                tonumber(sub.daily_spent) or 0,
                tonumber(sub.daily_pending) or 0,
                tonumber(sub.daily_remaining) or 0),
            string.format("报价有效期：%d 秒", tonumber(sub.quote_ttl) or 90),
            string.format("待核对记录：%d 笔", tonumber(sub.unresolved_count) or 0),
        }
        if not sub.ready then
            lines[#lines + 1] = ""
            lines[#lines + 1] = "开启方式：在启动中转服务时同时设置环境变量 QD_ENABLE_SUBSCRIBE=1 与 QD_TOKEN，并在 Kindle 连接设置中填入相同 Token。"
        end
        showMsg(table.concat(lines, "\n"))
    end, {
        on_cancel = function() in_flight = false end,
    })
end

return Subscribe
