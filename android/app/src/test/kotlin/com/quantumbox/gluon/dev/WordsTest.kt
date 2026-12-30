package com.quantumbox.gluon.dev

import java.io.File
import javax.xml.parsers.DocumentBuilderFactory
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** Every text of the app is there in both languages, English for whoever has another one. */
class WordsTest {
    private val japanese = Regex("[\\p{IsHan}\\p{IsHiragana}\\p{IsKatakana}]")
    private val place = Regex("%[^ ]*?[a-z]")

    private fun words(folder: String): Map<String, String> {
        val all = DocumentBuilderFactory.newInstance().newDocumentBuilder().parse(File("src/main/res/$folder/strings.xml")).getElementsByTagName("string")
        val pairs = (0 until all.length).map { all.item(it).run { attributes.getNamedItem("name").nodeValue to textContent } }
        assertEquals("a name twice in $folder", pairs.size, pairs.toMap().size)
        return pairs.toMap()
    }
    private val english = words("values")
    private val inJapanese = words("values-ja")
    private val code = File("src/main/kotlin").walk().filter { it.extension == "kt" }.associate { it.name to it.readText() }

    @Test fun `both languages have the same texts`() {
        assertEquals(english.keys, inJapanese.keys)
        for ((name, text) in english) {
            assertTrue(name, text.isNotBlank() && !japanese.containsMatchIn(text))
            assertTrue(name, japanese.containsMatchIn(inJapanese.getValue(name)))
            assertEquals(name, place.findAll(text).map { it.value }.toSet(), place.findAll(inJapanese.getValue(name)).map { it.value }.toSet())
        }
    }

    @Test fun `no text is left in the code, and none is left over`() {
        for ((file, text) in code) assertTrue(file, !japanese.containsMatchIn(text))
        val named = Regex("body_loc_key: \"(\\w+)\"").find(File("../../relay/worker.js").readText())!!.groupValues[1]
        assertEquals(english.keys, code.values.flatMap { t -> Regex("R\\.string\\.(\\w+)").findAll(t).map { it.groupValues[1] } }.toSet() + named)
    }
}
