package com.joinercode.android.store

import com.joinercode.android.protocol.Attention
import com.joinercode.android.protocol.Proposal
import java.time.Instant

/**
 * The one order for Needs you on every client (`NeedsYouOrder.swift`, `needs_you_order.rs`): questions and
 * permission requests, then proposals, then failures and other trouble (errors, limits, resources), then
 * idle prompts. Oldest first inside a group, then by id. The three languages share the same test cases.
 */
object NeedsYouOrder {
    /** Group of a card by its kind. Lower comes first. A kind this build doesn't know sits with the failures. */
    fun group(kind: String): Int = when (kind) {
        "permission", "question" -> 0
        "idle" -> 3
        else -> 2
    }

    /** Group of an open proposal: after the questions, before the failures. */
    const val PROPOSAL_GROUP = 1

    /** One entry in Needs you. */
    sealed interface Item {
        val id: String
        val group: Int
        val createdAt: Instant

        data class Card(val attention: Attention) : Item {
            override val id get() = "attention:" + attention.id
            override val group get() = group(attention.kind)
            override val createdAt: Instant get() = attention.createdAt
        }

        data class Pending(val proposal: Proposal) : Item {
            override val id get() = "proposal:" + proposal.id
            override val group get() = PROPOSAL_GROUP
            override val createdAt: Instant get() = proposal.createdAt
        }
    }

    private val attentionOrder: Comparator<Attention> =
        compareBy<Attention>({ group(it.kind) }, { it.createdAt }, { it.id })
    private val itemOrder: Comparator<Item> = compareBy<Item>({ it.group }, { it.createdAt }, { it.id })

    /** Cards in Needs you order. */
    fun sorted(attention: List<Attention>): List<Attention> = attention.sortedWith(attentionOrder)

    /** Cards and proposals together, in Needs you order. */
    fun sortedItems(items: List<Item>): List<Item> = items.sortedWith(itemOrder)

    /** Cards and open proposals merged into one list, in Needs you order. */
    fun merged(attention: List<Attention>, proposals: List<Proposal>): List<Item> =
        sortedItems(attention.map { Item.Card(it) } + proposals.map { Item.Pending(it) })
}
