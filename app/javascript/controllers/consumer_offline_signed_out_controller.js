import { Controller } from "@hotwired/stimulus"

export default class extends Controller {
  static values = { base: String }

  async connect() {
    const signedOutAt = Date.now()
    try {
      const offline = await import("consumer_offline")
      if (typeof offline.hasWorker === "function") await offline.hasWorker(this.baseValue)
      await offline.clearAccount(this.baseValue)
    } catch (_) {}
    try {
      window.localStorage.removeItem(`shelfarr.read.continuity|${window.location.origin}${this.baseValue}`)
    } catch (_) {}
    await import("web_preview_offline_release").then(preview => preview.releasePreviewAccount(this.baseValue, signedOutAt)).catch(() => false)
  }
}
