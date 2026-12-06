package org.shelfarr.app.reader

import android.app.Application
import androidx.test.core.app.ApplicationProvider
import java.io.ByteArrayInputStream
import java.io.FileNotFoundException
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith
import org.readium.r2.navigator.epub.EpubNavigatorFragment
import org.readium.r2.shared.ExperimentalReadiumApi
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@OptIn(ExperimentalReadiumApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = Application::class)
class ReaderTypefaceTest {
    @Test
    fun `the app ships every face of the reader typeface`() {
        val assets = ApplicationProvider.getApplicationContext<Application>().assets

        assertEquals(ReaderTypefaceFace.entries.toList(), bundledReaderFaces(assets::open))
    }

    @Test
    fun `a face missing from the app is left out of the typeface the reader serves`() {
        val present = setOf(ReaderTypefaceFace.REGULAR.path, ReaderTypefaceFace.SEMI_BOLD.path)
        val faces = bundledReaderFaces { path ->
            if (path in present) ByteArrayInputStream(byteArrayOf(0, 1, 0, 0)) else throw FileNotFoundException(path)
        }

        assertEquals(listOf(ReaderTypefaceFace.REGULAR, ReaderTypefaceFace.SEMI_BOLD), faces)
        assertEquals(
            listOf("fonts/Newsreader-Regular.ttf", "fonts/Newsreader-SemiBold.ttf"),
            EpubNavigatorFragment.Configuration { declareReaderTypeface(faces) }.servedAssets,
        )
    }

    @Test
    fun `without any face the reader serves no font files`() {
        val faces = bundledReaderFaces { path -> throw FileNotFoundException(path) }

        assertEquals(emptyList<ReaderTypefaceFace>(), faces)
        assertEquals(emptyList<String>(), EpubNavigatorFragment.Configuration { declareReaderTypeface(faces) }.servedAssets)
    }
}
