package com.joinercode.android.feed

import com.joinercode.android.protocol.DeliveryState
import com.joinercode.android.protocol.MessageDelivery
import com.joinercode.android.protocol.MessageReceipt
import java.time.Instant
import java.util.UUID

enum class Delivery(val words: String) {
    SENDING("Sending…"),
    /** The agent took it (its UserPromptSubmit hook saw the text); the bubble waits for the transcript. */
    DELIVERED("Delivered"),
    /** The Mac took it, but doesn't report deliveries for this agent (fallback). */
    SENT("Sent"),
    QUEUED("Queued. Sends when the agent can take it."),
    CHECKING("Checking whether it arrived"),
    NOT_DELIVERED("Not delivered"),
}

/**
 * A message on its way. `deliveryID` is set when the Mac reports what happens to it (Claude agents with
 * live hooks); without one, the feed follows the transcript instead.
 */
data class PendingMessage(
    val id: UUID,
    val text: String,
    val at: Instant,
    val delivery: Delivery = Delivery.SENDING,
    val deliveryID: String? = null,
    val reason: String? = null,
    val requestID: String = UUID.randomUUID().toString().uppercase(),
    val canRetrySameRequest: Boolean = false,
) {
    val tracked: Boolean get() = deliveryID != null
    val failed: Boolean get() = delivery == Delivery.NOT_DELIVERED
}

/** The pending bubble's state machine: sending, then delivered or not delivered, from the Mac's delivery events. */
object DeliveryMachine {
    sealed interface Event {
        /** The Mac answered the `message` command. */
        data class Replied(val receipt: MessageReceipt) : Event
        /** No answer, or a refusal. An unanswered send may still have arrived. */
        data class Failed(val uncertain: Boolean, val why: String) : Event
        /** The gateway recognized the request ID after a restart and refused to resend it. */
        data class AmbiguousReceipt(val why: String) : Event
        /** A `messageDelivery` event (or the snapshot's copy) for this message's delivery id. */
        data class Update(val delivery: MessageDelivery) : Event
        /** The transcript fallback's verdict for an untracked message. */
        data class Followed(val arrival: FeedMerge.Arrival) : Event
        /** Retrying the exact same request ID after a lost reply. */
        data object RetrySameRequest : Event
        /** Deliberately sent again from the same bubble with a fresh request ID. */
        data class Resent(val at: Instant, val requestID: String = UUID.randomUUID().toString().uppercase()) : Event
    }

    fun reduce(p: PendingMessage, e: Event): PendingMessage = when (e) {
        is Event.Replied -> {
            val id = e.receipt.deliveryID
            when {
                id != null -> p.copy(deliveryID = id, delivery = if (e.receipt.queued) Delivery.QUEUED else Delivery.SENDING, reason = null, canRetrySameRequest = false)
                e.receipt.queued -> p.copy(delivery = Delivery.QUEUED, canRetrySameRequest = false)
                else -> p.copy(delivery = Delivery.SENT, canRetrySameRequest = false)
            }
        }
        is Event.Failed -> if (e.uncertain) p.copy(delivery = Delivery.CHECKING, canRetrySameRequest = true, reason = null)
            else p.copy(delivery = Delivery.NOT_DELIVERED, canRetrySameRequest = false, reason = e.why)
        is Event.AmbiguousReceipt -> p.copy(delivery = Delivery.CHECKING, canRetrySameRequest = false, reason = e.why)
        is Event.Update -> when {
            e.delivery.id != p.deliveryID -> p
            // Settled is final for a delivery id; a late "sending" doesn't move it back.
            p.delivery == Delivery.DELIVERED || p.delivery == Delivery.NOT_DELIVERED -> p
            else -> when (e.delivery.deliveryState) {
                DeliveryState.DELIVERED -> p.copy(delivery = Delivery.DELIVERED, reason = null, canRetrySameRequest = false)
                DeliveryState.NOT_DELIVERED -> p.copy(delivery = Delivery.NOT_DELIVERED, reason = e.delivery.reason, canRetrySameRequest = false)
                DeliveryState.SENDING -> if (p.delivery == Delivery.QUEUED) p else p.copy(delivery = Delivery.SENDING)
            }
        }
        is Event.Followed -> if (p.tracked) p else when (val a = e.arrival) {
            FeedMerge.Arrival.Arrived -> p.copy(delivery = Delivery.DELIVERED, canRetrySameRequest = false)
            is FeedMerge.Arrival.Refused -> p.copy(delivery = Delivery.NOT_DELIVERED, reason = a.why, canRetrySameRequest = false)
            FeedMerge.Arrival.Unconfirmed -> if (p.delivery == Delivery.QUEUED) p else p.copy(delivery = Delivery.CHECKING)
        }
        is Event.RetrySameRequest -> p.copy(delivery = Delivery.SENDING, reason = null)
        is Event.Resent -> p.copy(at = e.at, delivery = Delivery.SENDING, deliveryID = null, reason = null, requestID = e.requestID, canRetrySameRequest = false)
    }
}
