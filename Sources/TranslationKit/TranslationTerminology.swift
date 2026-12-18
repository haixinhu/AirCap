import CoreFoundationKit
import Foundation

public enum TranslationDomain: String, Sendable, Hashable {
    case softwareUI
    case generalProse
}

public enum TranslationTerminology {
    /// Unambiguous software / macOS / UI labels safe to apply even in short isolated crops
    /// where few neighboring blocks are visible.
    private static let unambiguousEnToZh: [String: String] = [
        "overview": "概览",
        "files": "文件",
        "browser": "浏览器",
        "plugins": "插件",
        "plugin": "插件",
        "extensions": "扩展",
        "extension": "扩展",
        "subagents": "子代理",
        "subagent": "子代理",
        "side issues": "衍生问题",
        "background tasks": "后台任务",
        "background task": "后台任务",
        "background processes": "后台进程",
        "background process": "后台进程",
        "artifacts": "产物",
        "artifact": "产物",
        "walkthrough": "操作指南",
        "implementation plan": "实施计划",
        "learning proposal": "学习提案",
        "preferences": "偏好设置",
        "settings": "设置",
        "system settings": "系统设置",
        "keyboard shortcuts": "快捷键",
        "shortcuts": "快捷键",
        "workspace": "工作区",
        "workspaces": "工作区",
        "workspace settings": "工作区设置",
        "repository": "仓库",
        "repositories": "仓库",
        "pull request": "拉取请求",
        "pull requests": "拉取请求",
        "merge request": "合并请求",
        "merge requests": "合并请求",
        "code review": "代码审查",
        "breakpoints": "断点",
        "breakpoint": "断点",
        "call stack": "调用栈",
        "debug": "调试",
        "debugging": "调试",
        "debugger": "调试器",
        "profiler": "性能分析器",
        "refactor": "重构",
        "refactoring": "重构",
        "go to definition": "转到定义",
        "find references": "查找引用",
        "find all references": "查找所有引用",
        "quick fix": "快速修复",
        "staged changes": "已暂存更改",
        "unstaged changes": "未暂存更改",
        "unstage": "取消暂存",
        "cherry-pick": "拣选提交",
        "webhooks": "Webhook",
        "webhook": "Webhook",
        "dashboard": "仪表盘",
        "notifications": "通知",
        "accessibility": "辅助功能",
        "privacy & security": "隐私与安全性",
        "dark mode": "深色模式",
        "light mode": "浅色模式",
        "recent activity": "最近动态",
        "new file": "新建文件",
        "new folder": "新建文件夹",
        "new window": "新建窗口",
        "new tab": "新建标签页",
        "open in new window": "在新窗口中打开",
        "open in new tab": "在新标签页中打开",
        "save as": "存储为",
        "export pdf": "导出 PDF",
        "restore defaults": "恢复默认设置",
        "reset to default settings": "恢复默认设置",
        "sign in": "登录",
        "sign out": "退出登录",
        "log in": "登录",
        "log out": "退出登录",
        "read-only": "只读",
        "auto-save": "自动保存",
        "autosave": "自动保存",
        "troubleshooting": "故障排查",
        "changelog": "更新日志",
        "release notes": "发行说明",
        "command palette": "命令面板",
        "source control": "源代码管理",
        "version control": "版本控制",
        "environment variables": "环境变量",
        "build settings": "构建设置",
        "clean build": "清理构建",
        "rebuild": "重新构建",
        "hot reload": "热重载",
        "live reload": "实时重载",
        "dev tools": "开发者工具",
        "developer tools": "开发者工具",
        "network inspector": "网络检查器",
        "memory usage": "内存占用",
        "cpu usage": "CPU 占用",
        "disk usage": "磁盘占用",
        "context window": "上下文窗口",
        "system prompt": "系统提示词",
        "prompts": "提示词",
        "prompt": "提示词",
        "knowledge base": "知识库",
        "mcp servers": "MCP 服务器",
        "tool calls": "工具调用"
    ]

    /// Software / IDE / macOS UI terms whose meaning is polysemous in general English
    /// (e.g. "Terminal" = airport terminal vs software terminal, "Build" = physique vs compile)
    /// and should resolve to idiomatic software Chinese when domain == .softwareUI.
    private static let softwareContextEnToZh: [String: String] = [
        "review": "审查",
        "terminal": "终端",
        "console": "控制台",
        "run": "运行",
        "running": "运行中",
        "build": "构建",
        "builds": "构建",
        "building": "构建中",
        "deploy": "部署",
        "deployment": "部署",
        "deployments": "部署",
        "release": "发布",
        "releases": "发行版",
        "commit": "提交",
        "commits": "提交",
        "branch": "分支",
        "branches": "分支",
        "push": "推送",
        "pull": "拉取",
        "fetch": "获取",
        "merge": "合并",
        "rebase": "变基",
        "stash": "暂存",
        "stage": "暂存",
        "staged": "已暂存",
        "diff": "差异",
        "blame": "追溯",
        "issue": "问题",
        "issues": "问题",
        "log": "日志",
        "logs": "日志",
        "output": "输出",
        "problems": "问题",
        "watch": "监视",
        "variables": "变量",
        "thread": "线程",
        "threads": "线程",
        "memory": "内存",
        "storage": "存储",
        "cache": "缓存",
        "network": "网络",
        "performance": "性能",
        "inspect": "检查",
        "inspector": "检查器",
        "elements": "元素",
        "sources": "源代码",
        "source": "源代码",
        "pipeline": "流水线",
        "pipelines": "流水线",
        "workflow": "工作流",
        "workflows": "工作流",
        "trigger": "触发器",
        "triggers": "触发器",
        "hook": "钩子",
        "hooks": "钩子",
        "tokens": "令牌",
        "token": "令牌",
        "context": "上下文",
        "playground": "演练场",
        "sandbox": "沙盒",
        "explorer": "资源管理器",
        "outline": "大纲",
        "timeline": "时间线",
        "format": "格式化",
        "general": "通用",
        "appearance": "外观",
        "analytics": "分析",
        "insights": "洞察",
        "activity": "动态",
        "history": "历史记录",
        "bookmarks": "书签",
        "favorites": "收藏",
        "downloads": "下载",
        "trash": "废纸篓",
        "archive": "归档",
        "drafts": "草稿",
        "inbox": "收件箱",
        "sent": "已发送",
        "account": "账户",
        "profile": "个人资料",
        "billing": "账单",
        "usage": "用量",
        "integrations": "集成",
        "permissions": "权限",
        "security": "安全性",
        "documentation": "文档",
        "docs": "文档",
        "support": "支持",
        "feedback": "反馈",
        "about": "关于",
        "quit": "退出",
        "close": "关闭",
        "cancel": "取消",
        "apply": "应用",
        "save": "保存",
        "export": "导出",
        "import": "导入",
        "share": "共享",
        "copy": "复制",
        "paste": "粘贴",
        "cut": "剪切",
        "undo": "撤销",
        "redo": "重做",
        "duplicate": "创建副本",
        "delete": "删除",
        "remove": "移除",
        "rename": "重命名",
        "refresh": "刷新",
        "reload": "重新加载",
        "retry": "重试",
        "dismiss": "忽略",
        "continue": "继续",
        "done": "完成",
        "confirm": "确认",
        "reset": "重置",
        "filter": "筛选",
        "sort": "排序",
        "group by": "分组方式",
        "view": "视图",
        "window": "窗口",
        "edit": "编辑",
        "help": "帮助",
        "search": "搜索",
        "replace": "替换",
        "open": "打开",
        "show all": "显示全部",
        "hide": "隐藏",
        "collapse": "折叠",
        "expand": "展开",
        "pin": "置顶",
        "unpin": "取消置顶",
        "mute": "静音",
        "unmute": "取消静音",
        "upgrade": "升级",
        "trial": "试用",
        "active": "活跃",
        "inactive": "未激活",
        "pending": "等待中",
        "completed": "已完成",
        "failed": "失败",
        "cancelled": "已取消",
        "canceled": "已取消",
        "paused": "已暂停",
        "queued": "排队中",
        "system": "跟随系统",
        "auto": "自动",
        "enabled": "已启用",
        "disabled": "已停用",
        "connected": "已连接",
        "disconnected": "已断开",
        "online": "在线",
        "offline": "离线",
        "public": "公开",
        "private": "私有",
        "agents": "智能体",
        "agent": "智能体",
        "tasks": "任务",
        "task": "任务",
        "projects": "项目",
        "project": "项目",
        "folders": "文件夹",
        "folder": "文件夹",
        "file": "文件",
        "packages": "包",
        "dependencies": "依赖项",
        "environment": "环境",
        "server": "服务器",
        "servers": "服务器",
        "client": "客户端",
        "database": "数据库",
        "schema": "模式",
        "query": "查询",
        "queries": "查询",
        "endpoints": "端点",
        "models": "模型",
        "model": "模型",
        "provider": "提供商",
        "providers": "提供商"
    ]

    private static let uiZhToEn: [String: String] = [
        "概览": "Overview",
        "偏好设置": "Preferences",
        "设置": "Settings",
        "后台任务": "Background Tasks",
        "子代理": "Subagents",
        "终端": "Terminal",
        "控制台": "Console",
        "快捷键": "Shortcuts",
        "工作区": "Workspace",
        "操作指南": "Walkthrough",
        "实施计划": "Implementation Plan",
        "产物": "Artifacts",
        "插件": "Plugins",
        "扩展": "Extensions",
        "资源管理器": "Explorer",
        "源代码管理": "Source Control",
        "调试": "Debug",
        "构建": "Build",
        "部署": "Deploy",
        "流水线": "Pipeline",
        "辅助功能": "Accessibility",
        "深色模式": "Dark Mode",
        "浅色模式": "Light Mode"
    ]

    private static let domainAnchorKeywords: Set<String> = [
        "overview", "review", "files", "terminal", "browser", "plugins", "extensions",
        "subagents", "background tasks", "artifacts", "walkthrough", "implementation plan",
        "settings", "preferences", "workspace", "repository", "console", "debug", "build",
        "deploy", "commit", "commits", "branch", "branches", "pull request", "pull requests",
        "issues", "logs", "breakpoints", "profiler", "inspector", "dashboard", "shortcuts",
        "notifications", "accessibility", "sidebar", "explorer", "outline", "timeline",
        "pipeline", "workflows", "sandbox", "playground", "refactor", "cache", "storage",
        "network", "memory", "threads", "variables", "call stack", "quick fix", "source control",
        "mcp", "api", "sdk", "cli", "json", "yaml", "swift", "xcode", "macos", "github", "git"
    ]

    private static let proseAnchorStopwords: Set<String> = [
        "airport", "flight", "flights", "boarding", "passengers", "luggage", "departure",
        "departures", "train", "station", "bus", "river", "tree", "trees", "forest",
        "garden", "weather", "restaurant", "hotel", "museum", "hospital", "theater", "theatre"
    ]

    public static func detectDomain(blocks: [String]) -> TranslationDomain {
        let nonEmpty = blocks
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !nonEmpty.isEmpty else {
            return .generalProse
        }

        var uiScore = 0
        var prosePenalty = 0
        var shortTitleCount = 0
        var longSentenceCount = 0

        for block in nonEmpty {
            let lowered = block.lowercased()
            let stripped = stripEdgeDecoration(block).core.lowercased()

            if unambiguousEnToZh[stripped] != nil || softwareContextEnToZh[stripped] != nil {
                uiScore += 2
            } else if domainAnchorKeywords.contains(where: { wordBoundaryContains(lowered, keyword: $0) }) {
                uiScore += 2
            }

            if hasStrongCodeSpan(in: block) {
                uiScore += 2
            }

            let words = lowered.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            for w in words where proseAnchorStopwords.contains(String(w)) {
                prosePenalty += 3
            }

            let hasTerminalPunct = block.unicodeScalars.last.map { "。.!?！？".unicodeScalars.contains($0) } ?? false
            if !hasTerminalPunct && words.count >= 1 && words.count <= 4 && block.count <= 32 {
                shortTitleCount += 1
            } else if hasTerminalPunct && words.count >= 7 {
                longSentenceCount += 1
            }
        }

        if prosePenalty >= 3 && uiScore < prosePenalty * 2 {
            return .generalProse
        }
        if uiScore >= 2 {
            return .softwareUI
        }
        if longSentenceCount == 0 && shortTitleCount >= 3 && shortTitleCount * 2 >= nonEmpty.count {
            return .softwareUI
        }
        return .generalProse
    }

    public static func resolveGlossary(
        text: String,
        targetIsChinese: Bool,
        domain: TranslationDomain
    ) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let parts = stripEdgeDecoration(trimmed)
        guard !parts.core.isEmpty else { return nil }

        if targetIsChinese {
            let key = normalizeSpaces(parts.core).lowercased()
            let mapped: String?
            if let hit = unambiguousEnToZh[key] {
                mapped = hit
            } else if domain == .softwareUI, let hit = softwareContextEnToZh[key] {
                mapped = hit
            } else {
                mapped = nil
            }
            guard let mapped else { return nil }
            let suffix = localizedChineseSuffix(parts.suffix)
            return parts.prefix + mapped + suffix
        } else {
            let key = normalizeSpaces(parts.core)
            guard domain == .softwareUI, let mapped = uiZhToEn[key] else {
                return nil
            }
            return parts.prefix + mapped + parts.suffix
        }
    }

    public static func isEntirelyProtected(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let spans = protectedSpans(in: trimmed)
        guard !spans.isEmpty else { return false }
        var coveredScalars = 0
        for span in spans {
            coveredScalars += trimmed[span].unicodeScalars.filter { scalar in
                !scalar.properties.isWhitespace
                    && !CharacterSet.punctuationCharacters.contains(scalar)
            }.count
        }
        let significantScalars = trimmed.unicodeScalars.filter { scalar in
            !scalar.properties.isWhitespace
                && !CharacterSet.punctuationCharacters.contains(scalar)
        }.count
        return significantScalars > 0 && coveredScalars >= significantScalars
    }

    public static func protectedSpans(in text: String) -> [Range<String.Index>] {
        guard !text.isEmpty else { return [] }
        var candidates: [Range<String.Index>] = []

        var idx = text.startIndex
        while idx < text.endIndex {
            while idx < text.endIndex, text[idx].isWhitespace {
                idx = text.index(after: idx)
            }
            guard idx < text.endIndex else { break }
            let start = idx
            while idx < text.endIndex, !text[idx].isWhitespace {
                idx = text.index(after: idx)
            }
            let rawRange = trimBoundaryPunctuation(in: text, range: start..<idx)
            guard rawRange.lowerBound < rawRange.upperBound else { continue }
            let token = String(text[rawRange])
            if !token.unicodeScalars.contains(where: PixelColorSampler.isHanScalar) && shouldProtectToken(token) {
                candidates.append(rawRange)
                continue
            }
            // Also extract embedded non-Han tokens when CJK text directly touches code/shortcuts without spaces
            if token.unicodeScalars.contains(where: PixelColorSampler.isHanScalar) {
                var subCursor = rawRange.lowerBound
                while subCursor < rawRange.upperBound {
                    while subCursor < rawRange.upperBound,
                          isCJKOrCJKPunctuation(text[subCursor]) {
                        subCursor = text.index(after: subCursor)
                    }
                    guard subCursor < rawRange.upperBound else { break }
                    let subStart = subCursor
                    while subCursor < rawRange.upperBound,
                          !isCJKOrCJKPunctuation(text[subCursor]) {
                        subCursor = text.index(after: subCursor)
                    }
                    let subTrimmed = trimBoundaryPunctuation(in: text, range: subStart..<subCursor)
                    if subTrimmed.lowerBound < subTrimmed.upperBound,
                       shouldProtectToken(String(text[subTrimmed])) {
                        candidates.append(subTrimmed)
                    }
                }
            }
        }

        guard candidates.count > 1 else { return candidates }
        let sorted = candidates.sorted { $0.lowerBound < $1.lowerBound }
        var merged: [Range<String.Index>] = [sorted[0]]
        for span in sorted.dropFirst() {
            if span.lowerBound >= merged[merged.count - 1].upperBound {
                merged.append(span)
            }
        }
        return merged
    }

    private static func isCJKOrCJKPunctuation(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else {
            return ch.unicodeScalars.contains(where: PixelColorSampler.isHanScalar)
        }
        if PixelColorSampler.isHanScalar(scalar) {
            return true
        }
        return "，。！？；：、（）《》「」『』【】“”‘’`".unicodeScalars.contains(scalar)
    }

    private static func hasStrongCodeSpan(in text: String) -> Bool {
        for span in protectedSpans(in: text) {
            let token = String(text[span])
            let lower = token.lowercased()
            if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
                continue
            }
            if isConsumerBrandCamelCase(lower) {
                continue
            }
            return true
        }
        return false
    }

    private static func isConsumerBrandCamelCase(_ lower: String) -> Bool {
        let brands: Set<String> = [
            "youtube", "iphone", "ipad", "ipados", "imac", "airpods", "linkedin",
            "whatsapp", "tiktok", "paypal", "ebay", "mastercard", "wordle", "fedex"
        ]
        return brands.contains(lower)
    }

    public static func attributedSourceForTranslation(
        _ text: String,
        targetIsChinese: Bool
    ) -> AttributedString? {
        let spans = protectedSpans(in: text)
        guard !spans.isEmpty else { return nil }

        // Only use attributed skip-translation when there is actual translatable prose around the spans
        var coveredScalars = 0
        for span in spans {
            coveredScalars += text[span].unicodeScalars.count
        }
        let nonWhitespaceScalars = text.unicodeScalars.filter { !$0.properties.isWhitespace }.count
        guard nonWhitespaceScalars > coveredScalars else {
            return nil
        }

        // Verify the remaining unprotected text actually contains characters in the source script
        var hasTranslatableRemainder = false
        var cursor = text.startIndex
        for span in spans {
            if cursor < span.lowerBound,
               containsSourceScript(text[cursor..<span.lowerBound], targetIsChinese: targetIsChinese) {
                hasTranslatableRemainder = true
                break
            }
            cursor = span.upperBound
        }
        if !hasTranslatableRemainder && cursor < text.endIndex {
            hasTranslatableRemainder = containsSourceScript(text[cursor..<text.endIndex], targetIsChinese: targetIsChinese)
        }
        guard hasTranslatableRemainder else {
            return nil
        }

        var attributed = AttributedString(text)
        for span in spans {
            if let attrStart = AttributedString.Index(span.lowerBound, within: attributed),
               let attrEnd = AttributedString.Index(span.upperBound, within: attributed),
               attrStart < attrEnd {
                attributed[attrStart..<attrEnd].translation.skipsTranslation = true
            }
        }
        return attributed
    }

    public static func postProcess(
        translated: String,
        source: String,
        targetIsChinese: Bool,
        domain: TranslationDomain
    ) -> String {
        var result = translated.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !result.isEmpty else { return result }

        let trimmedSource = source.trimmingCharacters(in: .whitespacesAndNewlines)

        // If exact glossary matches the source in softwareUI domain, prefer it over NMT drift
        if let exact = resolveGlossary(text: trimmedSource, targetIsChinese: targetIsChinese, domain: domain) {
            return exact
        }

        if targetIsChinese {
            // Strip hallucinated trailing punctuation when source did not end with sentence/clause punctuation
            let sourceEndsWithPunct = trimmedSource.unicodeScalars.last.map {
                "。.!?！？;；:：,，".unicodeScalars.contains($0)
            } ?? false
            if !sourceEndsWithPunct {
                while let last = result.unicodeScalars.last,
                      "。.；;,".unicodeScalars.contains(last) {
                    result.unicodeScalars.removeLast()
                }
            }

            if domain == .softwareUI {
                result = repairSoftwareNMTLiteralisms(translated: result, sourceLower: trimmedSource.lowercased())
            }

            result = cleanChineseSpacing(result)
        } else {
            while result.contains("  ") {
                result = result.replacingOccurrences(of: "  ", with: " ")
            }
        }

        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func repairSoftwareNMTLiteralisms(translated: String, sourceLower: String) -> String {
        var out = translated
        let rules: [(sourceCue: String, bad: String, good: String)] = [
            ("background task", "背景任务", "后台任务"),
            ("background job", "背景作业", "后台任务"),
            ("background process", "背景进程", "后台进程"),
            ("background", "背景运行", "后台运行"),
            ("artifact", "人工制品", "产物"),
            ("terminal", "终点站", "终端"),
            ("terminal", "航站楼", "终端"),
            ("log", "原木", "日志"),
            ("branch", "树枝", "分支"),
            ("branch", "分枝", "分支"),
            ("explorer", "探险家", "资源管理器"),
            ("playground", "操场", "演练场"),
            ("subagent", "分代理", "子代理"),
            ("freeze", "对系统冻结进行故障诊断", "排查系统卡死故障")
        ]
        for rule in rules {
            if sourceLower.contains(rule.sourceCue) && out.contains(rule.bad) {
                out = out.replacingOccurrences(of: rule.bad, with: rule.good)
            }
        }
        return out
    }

    private static func cleanChineseSpacing(_ text: String) -> String {
        var out = text
        for punct in ["，", "。", "：", "；", "！", "？", "）", "》", "」", "、"] {
            out = out.replacingOccurrences(of: " \(punct)", with: punct)
        }
        for punct in ["（", "《", "「"] {
            out = out.replacingOccurrences(of: "\(punct) ", with: punct)
        }
        while out.contains("  ") {
            out = out.replacingOccurrences(of: "  ", with: " ")
        }
        return out
    }

    private static func containsSourceScript(_ slice: Substring, targetIsChinese: Bool) -> Bool {
        if targetIsChinese {
            return slice.unicodeScalars.contains(where: PixelColorSampler.isLatinScalar)
        }
        return slice.unicodeScalars.contains(where: PixelColorSampler.isHanScalar)
    }

    private static func shouldProtectToken(_ token: String) -> Bool {
        guard !token.isEmpty else { return false }
        let lower = token.lowercased()

        // URLs & schemes
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("file://") || lower.hasPrefix("ssh://") {
            return true
        }

        // Keyboard shortcuts containing macOS modifier glyphs (must not swallow surrounding CJK prose)
        if token.count <= 10,
           !token.unicodeScalars.contains(where: PixelColorSampler.isHanScalar),
           token.unicodeScalars.contains(where: { "⌘⌥⌃⇧⎋⏎⌫⇥".unicodeScalars.contains($0) }) {
            return true
        }

        // Hex color codes (#FFF, #3F3F47, #AABBCCDD)
        if token.hasPrefix("#") {
            let hex = token.dropFirst()
            if (hex.count == 3 || hex.count == 6 || hex.count == 8) && hex.allSatisfy(\.isHexDigit) {
                return true
            }
        }

        // CLI flags (--disable-sandbox, -rf, -O2)
        if token.hasPrefix("--") && token.count >= 4 {
            let rest = token.dropFirst(2)
            if rest.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "=") }) {
                return true
            }
        }

        // Semantic versions (v2.4, v27.3.1)
        if (token.hasPrefix("v") || token.hasPrefix("V")), token.count >= 4 {
            let rest = token.dropFirst()
            if rest.contains(".") && rest.first?.isNumber == true && rest.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == "." || $0 == "-" || $0.isLetter) }) {
                return true
            }
        }

        // Dotted leading member paths (.lightHighlighters, .swift, .env)
        if token.hasPrefix(".") && token.count >= 3 {
            let rest = token.dropFirst()
            if rest.first?.isLetter == true && rest.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }) {
                return true
            }
        }

        // File paths with slashes (Sources/AirCapCore/..., /usr/local/bin)
        if token.contains("/") && token.count >= 4 {
            let asciiSafe = token.allSatisfy { $0.isASCII }
            let hasPathChars = token.unicodeScalars.contains(where: PixelColorSampler.isLatinScalar)
            if (asciiSafe && hasPathChars && token.hasPrefix("/")) || (asciiSafe && token.filter({ $0 == "/" }).count >= 2) {
                return true
            }
            let comps = token.split(separator: "/")
            if asciiSafe && comps.count >= 2 && comps.contains(where: { $0.contains(".") }) {
                return true
            }
        }

        // Source filenames & dotted member access (AnnotationRenderer.swift, CaptureStore.shared, foo.bar())
        if token.contains(".") && !token.hasPrefix(".") && !token.hasSuffix(".") && token.allSatisfy({ $0.isASCII }) {
            let parts = token.split(separator: ".")
            if parts.count >= 2,
               let ext = parts.last?.lowercased() {
                let knownExtensions: Set<String> = [
                    "swift", "ts", "tsx", "js", "jsx", "py", "rs", "go", "rb", "java", "kt",
                    "c", "cc", "cpp", "h", "hpp", "m", "mm", "json", "yaml", "yml", "toml",
                    "xml", "html", "css", "scss", "md", "txt", "sh", "zsh", "bash", "sql",
                    "png", "jpg", "jpeg", "webp", "heic", "svg", "pdf", "app", "dmg", "pkg",
                    "framework", "xcworkspace", "xcodeproj", "plist", "env", "lock"
                ]
                if knownExtensions.contains(ext) {
                    return true
                }
                // Dotted code identifier (e.g. CaptureStore.shared, NSColor.white, a.b.c)
                // Reject single-letter abbreviations like U.S.A or e.g.
                let firstPart = String(parts[0])
                let isSingleLetterAbbreviation = parts.allSatisfy { $0.count == 1 }
                if !isSingleLetterAbbreviation
                    && (hasInternalCaseTransition(firstPart) || token.contains("()") || parts.count >= 3) {
                    return true
                }
            }
        }

        // snake_case identifiers (max_tokens, build_dir)
        if token.contains("_") && token.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "(" || $0 == ")") }) {
            if token.unicodeScalars.contains(where: PixelColorSampler.isLatinScalar) {
                return true
            }
        }

        // camelCase or PascalCase identifiers (RenderLayerMask, camelCase, iOS, iPad, tvOS, gRPC)
        if token.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "(" || $0 == ")" || $0 == ":") }) {
            let startsLower = token.unicodeScalars.first.map { (0x0061...0x007A).contains($0.value) } ?? false
            if hasInternalCaseTransition(token) && (token.count >= 5 || (startsLower && token.count >= 3)) {
                return true
            }
        }

        return false
    }

    private static func hasInternalCaseTransition(_ token: String) -> Bool {
        var sawLower = false
        var lowerToUpperCount = 0
        var prevWasLower = false
        for scalar in token.unicodeScalars {
            let isLower = (0x0061...0x007A).contains(scalar.value)
            let isUpper = (0x0041...0x005A).contains(scalar.value)
            if prevWasLower && isUpper {
                lowerToUpperCount += 1
            }
            if isLower {
                sawLower = true
            }
            prevWasLower = isLower
        }
        return sawLower && lowerToUpperCount >= 1
    }

    private static func trimBoundaryPunctuation(
        in text: String,
        range: Range<String.Index>
    ) -> Range<String.Index> {
        var lower = range.lowerBound
        var upper = range.upperBound

        let leadingTrim: Set<Character> = ["(", "[", "{", "\"", "'", "`", "“", "‘", "（", "「", "『", "《", "【", ","]
        let trailingTrim: Set<Character> = [",", ";", ":", "!", "?", "\"", "'", "`", "”", "’", "，", "。", "！", "？", "；", "：", "）", "」", "』", "》", "】", "]", "}"]

        while lower < upper, leadingTrim.contains(text[lower]) {
            lower = text.index(after: lower)
        }
        while upper > lower {
            let prev = text.index(before: upper)
            let ch = text[prev]
            if ch == "." {
                // Keep trailing dot only if nothing left; strip sentence-ending period
                upper = prev
            } else if ch == ")" && !text[lower..<prev].contains("(") {
                upper = prev
            } else if trailingTrim.contains(ch) {
                upper = prev
            } else {
                break
            }
        }
        return lower..<upper
    }

    private static func stripEdgeDecoration(_ text: String) -> (prefix: String, core: String, suffix: String) {
        var prefix = ""
        var core = text
        var suffix = ""

        for bullet in ["• ", "· ", "● ", "◦ ", "▪ ", "- ", "* "] {
            if core.hasPrefix(bullet) {
                prefix = bullet
                core = String(core.dropFirst(bullet.count)).trimmingCharacters(in: .whitespaces)
                break
            }
        }

        if core.hasSuffix("...") {
            suffix = "..."
            core = String(core.dropLast(3)).trimmingCharacters(in: .whitespaces)
        } else if core.hasSuffix("…") {
            suffix = "…"
            core = String(core.dropLast(1)).trimmingCharacters(in: .whitespaces)
        } else if core.hasSuffix(":") || core.hasSuffix("：") {
            suffix = String(core.suffix(1))
            core = String(core.dropLast(1)).trimmingCharacters(in: .whitespaces)
        }

        return (prefix, core, suffix)
    }

    private static func localizedChineseSuffix(_ suffix: String) -> String {
        switch suffix {
        case "...": "…"
        case ":": "："
        default: suffix
        }
    }

    private static func normalizeSpaces(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private static func wordBoundaryContains(_ haystack: String, keyword: String) -> Bool {
        var searchStart = haystack.startIndex
        while searchStart < haystack.endIndex,
              let range = haystack.range(of: keyword, range: searchStart..<haystack.endIndex) {
            let beforeOK = range.lowerBound == haystack.startIndex
                || !haystack[haystack.index(before: range.lowerBound)].isLetter
            let afterOK = range.upperBound == haystack.endIndex
                || !haystack[range.upperBound].isLetter
            if beforeOK && afterOK {
                return true
            }
            searchStart = haystack.index(after: range.lowerBound)
        }
        return false
    }
}
