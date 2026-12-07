# 缓存机制、强制刷新与异步加载设计

## 1. 卡顿原因分析
1. **Kindle UI 线程阻塞**：`api.lua` 同步调用 `socket.http.request`，请求期间整个 KOReader 触摸与刷新完全冻结。
2. **本地缓存覆盖不全**：此前只有章节正文做了本地缓存，书架、目录、评论每次打开都要走网络。
3. **目录二次跳转**：获取目录时默认额外跳转 `book.qidian.com/subscribe/{id}`，增加一次 8~11s 节流等待与验证码触发概率。
4. **服务端无持久化缓存与穿透参数**：服务端重启即丢缓存，也不支持强制刷新穿透。

## 2. 异步非阻塞加载
- 新增 `qidian/async.lua`，基于 KOReader `ffi/util.runInSubProcess` + pipe + `UIManager:scheduleIn` 将网络请求放入子进程执行，UI 线程保持响应。
- 加载弹窗支持点击「取消」中止等待并关闭弹窗，避免界面假死。
- 若运行环境不支持 fork，自动降级为同步执行。

## 3. 双层缓存与软过期策略

### Kindle 本地缓存目录结构
根目录：`DataStorage:getDataDir() .. "/cache/qidian/"`
- `shelf.lua`：书架缓存（`updated_at`, `books`）
- `toc/<book_id>.lua`：目录缓存（`updated_at`, `title`, `volumes`）
- `chapters/<book_id>/<chapter_id>.html` + `.meta`：章节正文与元数据（含 prev/next、有评论段落列表）
- `comments/<book_id>_<chapter_id>_<segment>_p<page>.lua`：段评缓存（`updated_at`, `total`, `has_more`, `comments`）

### 缓存策略（Cache-First）
- **书架 / 目录 / 章节 / 评论**一律优先读本地缓存，命中即毫秒级渲染，离线可用。
- 仅在**本地无缓存**或用户主动触发**强制刷新**时发起网络请求。
- 服务端同时增加磁盘缓存（`server/.cache/`），并支持所有 GET 接口传 `?refresh=1` 强制穿透两层缓存重新从浏览器拉取。
- 服务端获取目录默认不再跳转 `/subscribe/`（前提：用户已提前订阅；未订阅章节打开时由 `402 locked` 兜底）。

## 4. 强制刷新入口
- **书架列表**：首项 `⟳ 强制刷新书架（更新于 HH:MM）`
- **目录列表**：首项 `⟳ 强制刷新目录（更新于 HH:MM）`
- **阅读菜单**：`起点 → 强制刷新本章`（重新拉取正文与最新段评数并重载文档）
- **评论弹窗**：`TextViewer` 底部提供 `刷新评论` 按钮，原地重新拉取当前段落评论

## 5. 本地缓存管理（起点 → 缓存管理）
- **缓存统计**：展示书架/目录/章节/评论缓存数量及总占用体积。
- **按书管理**：列出本地已缓存章节的书籍（显示章数与体积），点击可清理该书缓存。
- **按类型清理**：清理评论缓存 / 清理书架与目录缓存 / 清空全部缓存（二次确认）。
