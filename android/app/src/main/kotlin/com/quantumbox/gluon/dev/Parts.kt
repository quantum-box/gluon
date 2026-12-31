package com.quantumbox.gluon.dev

import androidx.annotation.StringRes
import androidx.compose.ui.text.input.KeyboardType

/**
 * A field that a card or an address has a place for, as in apple/Core/ItemText.swift. The vault knows it by [name], which is
 * that of HTML's autocomplete. [offered]: the editor has a place for it before there is one.
 */
class KnownPart(val name: String, @param:StringRes val label: Int, val hidden: Boolean = false, val offered: Boolean = true, val keyboard: KeyboardType = KeyboardType.Text) {
    companion object {
        private val card = listOf(KnownPart("cc-exp", R.string.part_expiry), KnownPart("cc-csc", R.string.part_security_code, hidden = true))
        private val address = listOf(
            KnownPart("name-kana", R.string.part_kana),
            KnownPart("family-name", R.string.part_family_name, offered = false),
            KnownPart("given-name", R.string.part_given_name, offered = false),
            KnownPart("organization", R.string.part_company),
            KnownPart("postal-code", R.string.part_postal_code),
            KnownPart("address-level1", R.string.part_region),
            KnownPart("address-level2", R.string.part_city),
            KnownPart("address-line1", R.string.part_street),
            KnownPart("address-line2", R.string.part_building),
            KnownPart("country", R.string.part_country),
            KnownPart("tel", R.string.part_telephone, keyboard = KeyboardType.Phone),
            KnownPart("email", R.string.part_email, keyboard = KeyboardType.Email),
        )
        /** In the order of the editor. */
        fun of(kind: Int) = when (kind) { Item.CARD -> card; Item.ADDRESS -> address; else -> emptyList() }
        fun of(kind: Int, name: String) = of(kind).firstOrNull { it.name == name }

        /** What the vault calls the user name of every item. */
        @StringRes fun user(kind: Int) = when (kind) { Item.CARD -> R.string.part_card_name; Item.ADDRESS -> R.string.part_full_name; else -> R.string.user }
        @StringRes fun secret(kind: Int) = when (kind) { Item.LOGIN -> R.string.password; Item.CARD -> R.string.part_number; else -> R.string.edit_secret }
    }
}
