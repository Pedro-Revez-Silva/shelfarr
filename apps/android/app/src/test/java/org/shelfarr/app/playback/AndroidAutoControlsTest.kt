package org.shelfarr.app.playback

import android.app.Application
import android.content.Intent
import android.content.pm.PackageManager
import android.service.media.MediaBrowserService
import androidx.test.core.app.ApplicationProvider
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.xmlpull.v1.XmlPullParser

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = Application::class)
class AndroidAutoControlsTest {
    @Test
    fun `the car host discovers Shelfarr and resolves its playback service`() {
        val app = ApplicationProvider.getApplicationContext<Application>()
        val browserIntent = Intent(MediaBrowserService.SERVICE_INTERFACE).setPackage(app.packageName)
        val discovered = app.packageManager.queryIntentServices(browserIntent, 0).filter { it.serviceInfo.exported }
        assertEquals(listOf(PlaybackService::class.java.name), discovered.map { it.serviceInfo.name })

        val appInfo = app.packageManager.getApplicationInfo(app.packageName, PackageManager.GET_META_DATA)
        val descriptor = appInfo.metaData?.getInt("com.google.android.gms.car.application") ?: 0
        assertTrue("Shelfarr declares its Android Auto capability", descriptor != 0)
        app.resources.getXml(descriptor).use { xml ->
            val tags = mutableListOf<Pair<String, String?>>()
            while (xml.next() != XmlPullParser.END_DOCUMENT) {
                if (xml.eventType == XmlPullParser.START_TAG) {
                    tags += xml.name to xml.getAttributeValue(null, "name")
                }
            }
            assertEquals(listOf("automotiveApp" to null, "uses" to "media"), tags)
        }
    }
}
