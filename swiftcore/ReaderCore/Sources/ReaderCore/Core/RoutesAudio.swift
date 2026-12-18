import Foundation
#if canImport(Darwin)
import Darwin
#endif

// 音频设置与音频库这一组的接口（tts_server.py 的 r_audio_library、r_audio_archive、r_audio_settings_preview、r_audio_settings、r_production）。
// 逻辑在 AudioCore.swift：AudioSettings（全域语气提示词：影响预告、应用）、CacheIndex.library／_unused／archive（音频库、封存未使用的音频）。
// 没搬：合成调度本身。Python 叫 scheduler.poke 的地方走 CoreDocs.poke；scheduler.clear_runaway_backoff 走 CoreAudio.onClearRunawayBackoff。
public extension CoreRoutes {
    // send_json：JSON 回应一律带 Cache-Control: no-store 和 X-Content-Type-Options: nosniff
    private static func audioJSON(_ status: Int, _ object: Any) -> BackendResponse {
        var r = BackendResponse.json(status, object)
        r.headers["cache-control"] = "no-store"; r.headers["x-content-type-options"] = "nosniff"
        r.headers["content-length"] = String(r.body.count)
        return r
    }

    static func registerAudio(_ b: LocalBackend, _ app: CoreApp) {
        let core = CoreDocs.shared(app)
        let audio = CoreAudio.shared(app)             // 这里就建好：读进整份配置文件（和服务启动时的 load_cfg 一样）

        // 设置 › 音频：音频文件夹与总量、目前设置的音频、未使用的音频（封存 dry-run 的段数与大小）、普通话一行、全域语气提示词
        b.register("GET", "audio-library") { _, _ in
            try core.sync { audioJSON(200, try audio.view()) }
        }

        // 封存未使用的音频：{dry_run（默认 true）}。只有 dry_run 是 false 才真的移动
        b.register("POST", "audio-library/archive") { req, _ in
            let body = try req.docsJSON()
            return try core.sync { audioJSON(200, try audio.archive(body)) }
        }

        // 改全域语气提示词之前的影响预告（不改任何东西）
        b.register("POST", "audio-settings/preview") { req, _ in
            let body = try req.docsJSON()
            return try core.sync { audioJSON(200, try audio.preview(body)) }
        }

        // 应用全域语气提示词：{qwen3_instruct?, cloud_instruction?, expect?}
        b.register("POST", "audio-settings") { req, _ in
            let body = try req.docsJSON()
            return try core.sync { audioJSON(200, try audio.apply(body)) }
        }

        // [暂停预先合成]／[继续]：只改偏好 production_paused、记一笔事件、叫醒调度器。请求内容不读（不是 JSON 也照做）
        for (action, paused) in [("pause", true), ("resume", false)] {
            b.register("POST", "production/" + action) { _, _ in
                try core.sync {
                    let now = try core.prefStored("production_paused") ?? .bool(false)
                    if !SpeechPy.eq(now, .bool(paused)) {
                        _ = try SettingsPrefs(app: app).setMany(["production_paused": NSNumber(value: paused)], order: ["production_paused"], raw: [:])
                        try core.event("production", paused ? "预先合成已暂停" : "继续预先合成")
                    }
                    core.poke("production", replanRog: true)
                    return audioJSON(200, ["production_paused": paused])
                }
            }
        }
    }
}
