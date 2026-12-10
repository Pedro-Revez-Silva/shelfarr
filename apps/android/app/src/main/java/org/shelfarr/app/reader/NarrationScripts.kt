package org.shelfarr.app.reader

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonPrimitive

internal object NarrationScripts {
    fun isVisible(id: String): String = """
        (function(id){
          var e = document.getElementById(id); if (!e) return '0';
          var w = window.innerWidth, h = window.innerHeight, rs = e.getClientRects();
          for (var j = 0; j < rs.length; j++) {
            var r = rs[j];
            if ((r.width > 0 || r.height > 0) && r.right > 0 && r.left < w && r.bottom > 0 && r.top < h) return '1';
          }
          return '0';
        })(${JsonPrimitive(id)})
    """.trimIndent()

    fun pageCues(ids: List<String>): String = """
        (function(ids){
          var w = window.innerWidth, h = window.innerHeight, after = null;
          for (var i = 0; i < ids.length; i++) {
            var e = document.getElementById(ids[i]); if (!e) continue;
            var rs = e.getClientRects();
            for (var j = 0; j < rs.length; j++) {
              var r = rs[j];
              if (r.width <= 0 && r.height <= 0) continue;
              if (r.right > 0 && r.left < w && r.bottom > 0 && r.top < h) return 'v:' + ids[i];
              if (after === null && (r.left >= w || r.top >= h)) after = ids[i];
            }
          }
          return after === null ? '' : 'a:' + after;
        })(${JsonArray(ids.map(::JsonPrimitive))})
    """.trimIndent()

    fun decode(result: String?): String? {
        result ?: return null
        return runCatching { Json.parseToJsonElement(result).jsonPrimitive.contentOrNull }.getOrNull() ?: result
    }
}

interface NarrationActions {
    fun toggle()
    fun skip(back: Boolean)
    fun setSpeed(speed: Float)
    fun setFollow(follow: Boolean)
    fun backToNarration()
    fun useAudiobookPlace()
    fun dismissAudiobookPlace()

    companion object {
        val None = object : NarrationActions {
            override fun toggle() = Unit
            override fun skip(back: Boolean) = Unit
            override fun setSpeed(speed: Float) = Unit
            override fun setFollow(follow: Boolean) = Unit
            override fun backToNarration() = Unit
            override fun useAudiobookPlace() = Unit
            override fun dismissAudiobookPlace() = Unit
        }
    }
}
