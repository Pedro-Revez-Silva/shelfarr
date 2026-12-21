import { Controller } from "@hotwired/stimulus"

// Fallback for missed Action Cable broadcasts: only refresh the request page
// when its server-side version has changed. Turbo morphing preserves scroll.
export default class extends Controller {
  static values = { url: String, version: String }

  connect() {
    this.connected = true
    this.lastRefreshAttempt = 0
    this.onVisibilityChange = this.visibilityChanged.bind(this)
    document.addEventListener("visibilitychange", this.onVisibilityChange)
    this.schedule()
  }

  versionValueChanged() {
    // A successful morph updates this attribute without replacing the element.
    // Allow the next real change to refresh immediately.
    this.lastRefreshAttempt = 0
  }

  disconnect() {
    this.connected = false
    clearTimeout(this.timer)
    this.abortController?.abort()
    document.removeEventListener("visibilitychange", this.onVisibilityChange)
  }

  visibilityChanged() {
    clearTimeout(this.timer)
    if (document.hidden) {
      this.abortController?.abort()
    } else {
      this.schedule(0)
    }
  }

  schedule(delay = 5000) {
    clearTimeout(this.timer)
    if (this.connected && !document.hidden) {
      this.timer = setTimeout(() => this.poll(), delay)
    }
  }

  async poll() {
    if (!this.connected || document.hidden) return

    this.abortController = new AbortController()
    try {
      const response = await fetch(this.urlValue, {
        headers: { Accept: "application/json" },
        credentials: "same-origin",
        cache: "no-store",
        signal: this.abortController.signal
      })

      // A removed request or expired login shouldn't cause infinite retries.
      if (response.redirected || [401, 403, 404].includes(response.status)) {
        this.connected = false
        return
      }
      if (!response.ok || !response.headers.get("content-type")?.includes("application/json")) return

      const { version } = await response.json()
      if (version && version !== this.versionValue && Date.now() - this.lastRefreshAttempt >= 15000) {
        this.lastRefreshAttempt = Date.now()
        if (window.Turbo?.renderStreamMessage) {
          window.Turbo.renderStreamMessage('<turbo-stream action="refresh" method="morph" scroll="preserve"></turbo-stream>')
        } else {
          window.location.reload()
        }
      }
    } catch (error) {
      // Network failures are transient; an aborted fetch means the tab hid or navigated.
      if (error.name !== "AbortError") console.debug("Request live refresh retrying", error)
    } finally {
      this.abortController = null
      this.schedule()
    }
  }
}
