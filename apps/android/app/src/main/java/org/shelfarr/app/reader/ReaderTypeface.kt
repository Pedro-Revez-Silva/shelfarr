package org.shelfarr.app.reader

import java.io.IOException
import java.io.InputStream
import org.readium.r2.navigator.epub.EpubNavigatorFragment
import org.readium.r2.navigator.epub.css.FontStyle
import org.readium.r2.navigator.epub.css.FontWeight
import org.readium.r2.navigator.preferences.FontFamily
import org.readium.r2.shared.ExperimentalReadiumApi

@OptIn(ExperimentalReadiumApi::class)
internal enum class ReaderTypefaceFace(val path: String, val style: FontStyle, val weight: FontWeight) {
    REGULAR("fonts/Newsreader-Regular.ttf", FontStyle.NORMAL, FontWeight.NORMAL),
    ITALIC("fonts/Newsreader-Italic.ttf", FontStyle.ITALIC, FontWeight.NORMAL),
    SEMI_BOLD("fonts/Newsreader-SemiBold.ttf", FontStyle.NORMAL, FontWeight.BOLD),
}

internal fun bundledReaderFaces(open: (String) -> InputStream): List<ReaderTypefaceFace> =
    ReaderTypefaceFace.entries.filter { face ->
        try {
            open(face.path).close()
            true
        } catch (missing: IOException) {
            false
        }
    }

@OptIn(ExperimentalReadiumApi::class)
internal fun EpubNavigatorFragment.Configuration.declareReaderTypeface(faces: List<ReaderTypefaceFace>) {
    servedAssets = faces.map { it.path }
    if (faces.isEmpty()) return
    addFontFamilyDeclaration(FontFamily("Newsreader")) {
        faces.forEach { face ->
            addFontFace {
                addSource(face.path)
                setFontStyle(face.style)
                setFontWeight(face.weight)
            }
        }
    }
}
