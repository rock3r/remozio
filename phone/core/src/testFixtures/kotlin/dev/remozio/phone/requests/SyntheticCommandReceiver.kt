package dev.remozio.phone.requests

import dev.remozio.protocol.ChannelScope

/** Runs the real receiver over memory. [nextFrame] returns the frames of the Mac, and null at the end. */
fun syntheticCommandReceiver(
    enrollment: CommandRequestEnrollment, peer: ChannelScope, clock: () -> ElapsedInstant,
    nextFrame: suspend () -> ByteArray?, onSend: suspend (ByteArray) -> Unit, onClose: () -> Unit,
): CommandRequestReceiver = CommandRequestReceiver.bind(enrollment, object : RequestMessageChannel {
    override val scope = peer
    override val commandSchemas = setOf(1uL)
    override val maximumPayloadBytes = 65_536
    override suspend fun receive() = nextFrame()
    override suspend fun send(bytes: ByteArray) = onSend(bytes)
    override fun close() = onClose()
}, peer.phoneID.copyBytes(), peer.enrollmentEpoch.copyBytes(), queryRetainedOnStart = true, clock = clock)
